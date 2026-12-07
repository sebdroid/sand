import Foundation
import Synchronization
import Testing
@testable import sand

/// The guest as one ssh client sees it: run.sh starts as the given handle, and every exec is answered by the tell
/// handler and kept with its arguments.
private final class TellHost: ProcessRunning, @unchecked Sendable {
    typealias Answer = @Sendable () async throws -> ProcessResult

    private let lock = NSLock()
    private let answer: Answer
    private let session: @Sendable (OutputLines?) -> ProcessHandle
    private var execs: [[String]] = []
    private var starts: [[String]] = []

    init(session: @escaping @Sendable (OutputLines?) -> ProcessHandle, answer: @escaping Answer) {
        self.session = session
        self.answer = answer
    }

    var execArguments: [[String]] {
        lock.withLock { execs }
    }

    var startArguments: [[String]] {
        lock.withLock { starts }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        lock.withLock { execs.append([executable] + arguments) }
        return try await answer()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        lock.withLock { starts.append([executable] + arguments) }
        return session(lines)
    }
}

private final class Ended: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}

private let jobEndedLine = "2026-01-01 10:00:00Z: Job build completed with result: Canceled"

private func started(_ control: RunnerControl, host: TellHost, jobSeen: Bool = true) async throws -> (RunnerSession, ProcessHandle) {
    let session = RunnerSession(ssh: SSHClient(processRunner: host, host: "10.0.0.7", config: Config.SSH(user: "runner", password: "secret", port: 2222)))
    let handle = try session.ssh.start(command: "~/actions-runner/run.sh --jitconfig 'x'", lines: session.lines(forwardingTo: nil))
    await control.startSession(session, handle: handle)
    if jobSeen {
        session.sawJob()
    }
    return (session, handle)
}

private func elapsed(since start: ContinuousClock.Instant) -> Duration {
    ContinuousClock.now - start
}

// A window no machine runs out of while the step it bounds takes its expected path, so a test that ends sooner than
// half of it ended by that path, however busy the machine is.
private let longWindow = Duration.seconds(3_600)

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunnerControlTests {
    @Test func aRunnerWithoutAJobIsNotTold() async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: { succeeded() })
        let control = RunnerControl()
        _ = try await started(control, host: host, jobSeen: false)

        #expect(await !control.holdForStop())
        #expect(await control.endJob(by: .now + .seconds(5)) == .noJob)
        #expect(host.execArguments.isEmpty)
        await control.terminateProvisioning()
        #expect(listener.terminated)
    }

    @Test func runShPrintingRunningJobOrABusyAnswerMarksTheJob() async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: { succeeded() })
        let control = RunnerControl()
        _ = try await started(control, host: host, jobSeen: false)
        listener.print("2026-01-01 09:59:00Z: Running job: build")
        #expect(await control.holdForStop())

        let other = RunnerControl()
        _ = try await started(other, host: host, jobSeen: false)
        await other.sawJob()
        #expect(await other.holdForStop())
    }

    @Test func aBusyRunnerIsToldOverItsOwnClientAndReportsItsJob() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: {
            listener.print(jobEndedLine)
            listener.end(exitCode: 0)
            return succeeded()
        })
        let control = RunnerControl(vm: "slot", logger: Logger(label: "host.slot", minimumLevel: .info, sink: lines.sink))
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        #expect(await control.endJob(by: .now + longWindow) == .reported)
        #expect(!listener.terminated)
        let tell = try #require(host.execArguments.first)
        let start = try #require(host.startArguments.first)
        #expect(tell.last == "/bin/bash -lc 'pkill -INT -x Runner.Listener'")
        #expect(Array(tell.dropLast()) == Array(start.dropLast()))
        #expect(tell.contains("runner@10.0.0.7") && tell.contains("2222"))
        #expect(lines.count("told the runner on slot to stop its job; waiting up to ") == 1)
        #expect(lines.count("the runner on slot finished cancelling its job and exited after ") == 1)
    }

    // A failed health check, or the slot's own cut, cannot end the session while its runner reports its job.
    @Test func aRunnerThatDoesNotReportIsLeftAtTheDeadlineAndNothingCutsItBefore() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let listener = FakeListener(log: EventLog())
        let control = RunnerControl(vm: "slot", logger: Logger(label: "host.slot", minimumLevel: .info, sink: lines.sink))
        let host = TellHost(session: { listener.handle($0) }, answer: {
            await control.terminateProvisioning()
            return succeeded()
        })
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        #expect(await control.endJob(by: .now + .milliseconds(300)) == .notReported)
        #expect(!listener.terminated)
        #expect(lines.count("s; stopping the VM anyway, and GitHub fails the job once it loses the runner") == 1 && lines.count("the runner on slot did not exit within ") == 1)
        await control.terminateProvisioning()
        #expect(listener.terminated)
    }

    @Test(arguments: [(Int32(255), "ssh exited with code 255"), (127, "pkill is not in the guest")])
    func aTellThatFailsGoesOnAtOnce(exitCode: Int32, reason: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: { throw sshFailure(exitCode: exitCode) })
        let control = RunnerControl(vm: "slot", logger: Logger(label: "host.slot", minimumLevel: .info, sink: lines.sink))
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        let start = ContinuousClock.now
        #expect(await control.endJob(by: .now + longWindow) == .notTold)
        #expect(elapsed(since: start) < longWindow / 2)
        #expect(lines.count("cannot tell the runner on slot to stop: \(reason); stopping the VM anyway") == 1)
    }

    // An exec that never answers is cut at its own bound, or at the deadline when that comes first.
    @Test(arguments: [(0.2, longWindow), (longWindow / .seconds(1), .milliseconds(200))])
    func aTellThatHangsIsBounded(tellLimit: TimeInterval, window: Duration) async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: {
            try await Task.sleep(for: .seconds(3_600))
            return succeeded()
        })
        let control = RunnerControl(tellLimit: tellLimit)
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        let start = ContinuousClock.now
        #expect(await control.endJob(by: .now + window) == .notTold)
        #expect(elapsed(since: start) < longWindow / 2)
    }

    // pkill exits 1 when nothing matched: a listener that has just exited ends its session at once, and otherwise
    // the stop does not wait out the whole window for it.
    @Test func noListenerToSignalWaitsOnlyAShortGrace() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: { throw sshFailure(exitCode: 1) })
        let control = RunnerControl(vm: "slot", logger: Logger(label: "host.slot", minimumLevel: .info, sink: lines.sink))
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        let start = ContinuousClock.now
        #expect(await control.endJob(by: .now + longWindow) == .notTold)
        #expect(elapsed(since: start) < longWindow / 2)
        #expect(lines.count("no Runner.Listener process found on slot; stopping the VM anyway") == 1)

        let ending = FakeListener(log: EventLog())
        let exited = TellHost(session: { ending.handle($0) }, answer: { throw sshFailure(exitCode: 1) })
        let other = RunnerControl()
        _ = try await started(other, host: exited)
        ending.print(jobEndedLine)
        ending.end(exitCode: 0)
        #expect(await other.holdForStop())
        #expect(await other.endJob(by: .now + longWindow) == .reported)
    }

    // run-helper.sh exits 0 for most of the listener's codes, so only the listener's own line counts.
    @Test(arguments: [(Int32(0), false), (255, true)])
    func aSessionThatEndsWithoutTheRunnersReportIsNotReported(exitCode: Int32, printsLine: Bool) async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: {
            if printsLine {
                listener.print(jobEndedLine)
            }
            listener.end(exitCode: exitCode)
            return succeeded()
        })
        let control = RunnerControl()
        _ = try await started(control, host: host)
        #expect(await control.holdForStop())

        #expect(await control.endJob(by: .now + longWindow) == .notReported)
    }

    @Test func aHeldSessionThatTheLoopLetGoOfIsStillTold() async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: {
            listener.print(jobEndedLine)
            listener.end(exitCode: 0)
            return succeeded()
        })
        let control = RunnerControl()
        let (_, handle) = try await started(control, host: host)
        #expect(await control.holdForStop())
        await control.clearProvisioningHandle(handle)

        #expect(await control.endJob(by: .now + longWindow) == .reported)
        #expect(host.execArguments.count == 1)
    }

    // The loop lets go of a session after a failed health check, which cannot end it while held: the stop ends it.
    @Test func aHeldSessionThatTheLoopLetGoOfIsEndedAfterTheWait() async throws {
        let listener = FakeListener(log: EventLog())
        let host = TellHost(session: { listener.handle($0) }, answer: { succeeded() })
        let control = RunnerControl()
        let (_, handle) = try await started(control, host: host)
        #expect(await control.holdForStop())
        await control.terminateProvisioning()
        await control.clearProvisioningHandle(handle)
        #expect(!listener.terminated)

        #expect(await control.endJob(by: .now + .milliseconds(300)) == .notReported)
        try await waitUntil("the session to be ended") { listener.terminated }
    }

    // A real child process, so the cancel has the effect a cancelled wait has on ssh. It outlasts any test, however
    // busy the machine, so only an end sand makes counts.
    @Test(arguments: [true, false])
    func aCancelledWaitEndsTheSessionUnlessAStopHoldsIt(held: Bool) async throws {
        let child = try SystemProcessRunner().start(executable: "sleep", arguments: ["3600"])
        defer { Task { await child.terminate() } }
        let waiting = Latch()
        let watched = ProcessHandle(
            waitAsync: {
                waiting.open()
                return try await child.waitAsync(terminateOnCancel: false)
            },
            terminate: { Task { await child.terminate() } }
        )
        let host = TellHost(session: { _ in watched }, answer: { succeeded() })
        let control = RunnerControl()
        let (session, handle) = try await started(control, host: host)
        let ended = Ended()
        let wait = Task {
            _ = try? await control.waitForSession(handle)
            ended.set()
        }
        // A cancel that reaches the wait only after endJob let the session go would end it while the test says held.
        try await waitUntil("the wait for the session") { waiting.isOpen }
        if held {
            session.sawJob()
            #expect(await control.holdForStop())
        }
        wait.cancel()
        guard held else {
            try await waitUntil("the session to end") { ended.isSet }
            return
        }
        #expect(await control.endJob(by: .now + .milliseconds(300)) == .notReported)
        #expect(!ended.isSet)
        await control.terminateProvisioning()
        try await waitUntil("the session to end") { ended.isSet }
    }
}
