import Foundation
import Synchronization

// One run.sh session: the ssh client that started it, its handle, and what its output showed. The output is read
// as it comes, so a job is seen even where nothing else reads the markers.
final class RunnerSession: Sendable {
    // The listener prints this when the worker has ended a job, also one it cancelled at shutdown.
    static let jobEndedText = "completed with result:"

    let ssh: SSHClient
    private let state = Mutex((jobSeen: false, jobEnded: false))

    init(ssh: SSHClient) {
        self.ssh = ssh
    }

    var jobSeen: Bool {
        state.withLock { $0.jobSeen }
    }

    var jobEnded: Bool {
        state.withLock { $0.jobEnded }
    }

    func sawJob() {
        state.withLock { $0.jobSeen = true }
    }

    func lines(forwardingTo lines: OutputLines?) -> OutputLines {
        OutputLines { [self] line in
            if RunnerMarker(line: line) == .runningJob {
                sawJob()
            } else if line.contains(Self.jobEndedText) {
                state.withLock { $0.jobEnded = true }
            }
            lines?.onLine(line)
        }
    }
}

enum JobEnd: Sendable, Equatable {
    case noJob
    case reported
    case notReported
    case notTold
}

// The provisioning command and health check of one VM, and how a stop ends the job its runner holds: SIGINT to
// Runner.Listener makes the runner cancel the job, fail it with its shutdown message, report it and exit. Held for a
// stop, the session outlives the cancelled work and any other cut until `endJob` returns.
actor RunnerControl {
    static let reportLimit: Duration = .seconds(25)
    // How long after the report deadline a VM may take to stop: with the deadline, it leaves room for the delete and
    // the deregistration inside the signal's 45 second cleanup limit.
    static let vmStopWindow: Duration = .seconds(10)
    static let tellLimit: TimeInterval = 10
    // pkill exits 1 when nothing matched: the listener may just have exited, or it runs under another name.
    static let noListenerGrace: Duration = .seconds(3)
    static let tellCommand = "pkill -INT -x Runner.Listener"

    nonisolated let vm: String
    private let tellLimit: TimeInterval
    private let logger: Logger?
    private var provisioningHandle: ProcessHandle?
    private var healthCheckTask: Task<Void, Never>?
    private var session: (runner: RunnerSession, handle: ProcessHandle)?
    // Read by a cancel handler, which cannot wait for the actor.
    private let held = Mutex<(runner: RunnerSession, handle: ProcessHandle)?>(nil)

    init(vm: String = "", tellLimit: TimeInterval = RunnerControl.tellLimit, logger: Logger? = nil) {
        self.vm = vm
        self.tellLimit = tellLimit
        self.logger = logger
    }

    func setProvisioningHandle(_ handle: ProcessHandle) {
        provisioningHandle = handle
    }

    func startSession(_ runner: RunnerSession, handle: ProcessHandle) {
        provisioningHandle = handle
        session = (runner, handle)
    }

    // A held session stays held, so that `endJob` still finds it.
    func clearProvisioningHandle(_ handle: ProcessHandle) {
        if provisioningHandle === handle {
            provisioningHandle = nil
        }
        if session?.handle === handle {
            session = nil
        }
    }

    var sessionHoldsJob: Bool {
        session?.runner.jobSeen ?? false
    }

    var sessionJobEnded: Bool {
        session?.runner.jobEnded ?? false
    }

    // A provisioner command that is not a runner session, such as a script's, may run a job sand cannot see.
    var runsOtherCommand: Bool {
        session == nil && provisioningHandle != nil
    }

    // A busy answer from GitHub is a job sign too, for a runner that took one before it printed Running job.
    func sawJob() {
        session?.runner.sawJob()
    }

    // True when the runner holds a job: its session then outlives the cancelled work until `endJob`.
    func holdForStop() -> Bool {
        guard let session, session.runner.jobSeen else {
            return false
        }
        held.withLock { $0 = session }
        return true
    }

    // Ignored while the session is held for a stop, such as for a health check that fails during it.
    func terminateProvisioning() async {
        guard held.withLock({ $0 == nil }) else {
            logger?.debug("not ending the session to \(vm) while its runner reports its job")
            return
        }
        let handle = provisioningHandle
        provisioningHandle = nil
        session = nil
        if let handle {
            await handle.terminate()
        }
    }

    // Waits for run.sh to end. A cancel ends the session as it always has, unless a stop holds it.
    nonisolated func waitForSession(_ handle: ProcessHandle) async throws -> ProcessResult {
        let wait = Task { try await handle.waitAsync(terminateOnCancel: false) }
        return try await withTaskCancellationHandler {
            try await wait.value
        } onCancel: {
            if held.withLock({ $0?.handle !== handle }) {
                Task { await handle.terminate() }
            }
        }
    }

    func setHealthCheckTask(_ task: Task<Void, Never>) {
        healthCheckTask = task
    }

    func clearHealthCheckTask() {
        healthCheckTask = nil
    }

    func cancelHealthCheck() {
        let task = healthCheckTask
        healthCheckTask = nil
        task?.cancel()
    }

    // Tells a held runner to stop and waits until its session ends or the deadline passes, then lets the session go,
    // for the caller to end. The job counts as reported only when run.sh exited 0 after the listener's own line.
    func endJob(by deadline: ContinuousClock.Instant) async -> JobEnd {
        guard let held = held.withLock({ $0 }) else {
            return .noJob
        }
        defer { self.held.withLock { $0 = nil } }
        let end = await tell(held, by: deadline)
        // The loop let go of a session it could not end while held, such as after a failed health check.
        if end != .reported, provisioningHandle !== held.handle {
            await held.handle.terminate()
        }
        return end
    }

    private func tell(_ held: (runner: RunnerSession, handle: ProcessHandle), by deadline: ContinuousClock.Instant) async -> JobEnd {
        let clock = ContinuousClock()
        let start = clock.now
        let bound = min(tellLimit, Self.seconds(deadline - start))
        var waitUntil = deadline
        var noListener = false
        do {
            _ = try await runWithTimeout(bound) { try await held.runner.ssh.exec(command: Self.tellCommand) }
            logger?.info("told the runner on \(vm) to stop its job; waiting up to \(Self.describe(deadline - clock.now)) for it to report the job")
        } catch ProcessRunnerError.failed(1, _, _, _) {
            noListener = true
            waitUntil = min(deadline, clock.now + Self.noListenerGrace)
        } catch {
            let reason: String
            if case ProcessRunnerError.failed(127, _, _, _) = error {
                reason = "pkill is not in the guest"
            } else {
                reason = String(describing: error)
            }
            logger?.warning("cannot tell the runner on \(vm) to stop: \(reason); stopping the VM anyway")
            return .notTold
        }
        let ended = await Self.exitCode(of: held.handle, until: waitUntil)
        let took = Self.describe(clock.now - start)
        switch ended {
        case nil where noListener:
            logger?.warning("no Runner.Listener process found on \(vm); stopping the VM anyway")
            return .notTold
        case nil:
            logger?.warning("the runner on \(vm) did not exit within \(Self.describe(deadline - start)); stopping the VM anyway, and GitHub fails the job once it loses the runner")
            return .notReported
        case 0? where held.runner.jobEnded:
            logger?.info("the runner on \(vm) finished cancelling its job and exited after \(took)")
            return .reported
        case let code?:
            logger?.warning("the session to the runner on \(vm) ended with exit code \(code) after \(took) without the runner reporting its job; stopping the VM anyway")
            return .notReported
        }
    }

    // Nil when the deadline came first.
    private static func exitCode(of handle: ProcessHandle, until deadline: ContinuousClock.Instant) async -> Int32? {
        await withTaskGroup(of: Int32?.self) { group in
            group.addTask {
                do {
                    return try await handle.waitAsync(terminateOnCancel: false).exitCode
                } catch ProcessRunnerError.failed(let code, _, _, _) {
                    return code
                } catch {
                    return Task.isCancelled ? nil : -1
                }
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    static func stopNowLine(_ vms: [String]) -> String {
        "stop now: telling the runners of \(vms.joined(separator: ", ")) to stop their jobs first; one more signal exits at once and leaves the VMs running"
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        max(0, Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    private static func describe(_ duration: Duration) -> String {
        "\(Int(seconds(duration).rounded()))s"
    }
}
