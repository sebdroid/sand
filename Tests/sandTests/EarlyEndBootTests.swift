import Foundation
import Synchronization
import Testing
@testable import sand

private let refusal = "Error: Invalid disk image. The disk image format is not recognized."
private let tartWords = "tart exited with code 1: \(refusal)"
private let leftoverAddress = "192.168.64.7"

/// Where a boot is when its `tart run` ends, or when sand stops it.
enum EarlyEndPoint: String, CaseIterable, Sendable {
    /// `tart ip` is still waiting when the run ends, and waits on until it is cancelled.
    case duringTheLookup
    /// The run ends, and then `tart ip` answers with an address a lease of an earlier VM left.
    case beforeTheAddress
    /// `tart ip` answers at once with that address, and the run ends at the status call that follows.
    case rightAfterTheAddress
    case duringTheGuestAgentStep
    case duringTheSSHWait

    static let afterTheAddress: [EarlyEndPoint] = [.rightAfterTheAddress, .duringTheGuestAgentStep, .duringTheSSHWait]
    static let stops: [EarlyEndPoint] = [.duringTheLookup, .rightAfterTheAddress, .duringTheGuestAgentStep, .duringTheSSHWait]
}

enum EarlyEndDisk: String, CaseIterable, Sendable {
    case toolCache
    case builder
    case none
}

/// A `tart run` that runs until the host ends it.
private final class RunStandIn: Sendable {
    private struct State {
        var result: Result<ProcessResult, Error>?
        var unheard = false
        var waiters: [UUID: CheckedContinuation<ProcessResult, Error>] = [:]
    }

    let arguments: [String]
    private let state = Mutex(State())

    init(arguments: [String] = []) {
        self.arguments = arguments
    }

    var hasEnded: Bool {
        state.withLock { $0.result != nil }
    }

    func end(_ result: Result<ProcessResult, Error>) {
        let (ended, waiters) = state.withLock { state -> (Result<ProcessResult, Error>, [CheckedContinuation<ProcessResult, Error>]) in
            let ended = state.result ?? result
            state.result = ended
            state.unheard = false
            defer { state.waiters = [:] }
            return (ended, Array(state.waiters.values))
        }
        for waiter in waiters {
            waiter.resume(with: ended)
        }
    }

    /// Ends the run, while every wait on it stays held until one of them is cancelled, as when a step sees the end
    /// before the watch on the run hears of it.
    func endUnheard() {
        state.withLock { state in
            guard state.result == nil else {
                return
            }
            state.result = .failure(refusalError)
            state.unheard = true
        }
    }

    func endRefused() {
        end(.failure(refusalError))
    }

    private var refusalError: ProcessRunnerError {
        .failed(exitCode: 1, stdout: "", stderr: refusal, command: ["tart"] + arguments)
    }

    func wait() async throws -> ProcessResult {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let known = state.withLock { state -> Result<ProcessResult, Error>? in
                    if let result = state.result, !state.unheard {
                        return result
                    }
                    if Task.isCancelled {
                        state.unheard = false
                        return .failure(CancellationError())
                    }
                    state.waiters[id] = continuation
                    return nil
                }
                if let known {
                    continuation.resume(with: known)
                }
            }
        } onCancel: {
            state.withLock { state in
                state.unheard = false
                return state.waiters.removeValue(forKey: id)
            }?.resume(throwing: CancellationError())
        }
    }

    var handle: ProcessHandle {
        ProcessHandle(waitAsync: { [self] in try await wait() }, terminate: {}, hasEnded: { [self] in hasEnded })
    }
}

/// Answers the tart and ssh calls of one boot. Each `tart run` keeps running unless the test planned an end for it at a
/// point of the boot, where it ends with Tart's refusal of a disk image. `tart ip` answers at once with an address an
/// earlier VM of the same image left in the Mac's leases. At a stop point the call waits until the boot is cancelled,
/// and the run then ends as `tart stop` ends it.
private final class EarlyEndHost: ProcessRunning, Sendable {
    let vm = "slot"

    private struct State {
        var runs: [RunStandIn] = []
        var ends: [Int: EarlyEndPoint] = [:]
        var stop: EarlyEndPoint?
        var unheardEnds: Set<Int> = []
        var arrived: Set<String> = []
        var reached: Set<EarlyEndPoint> = []
        var addressGiven: Set<Int> = []
        var calls: [String] = []
    }

    private let state = Mutex(State())

    func end(run: Int, at point: EarlyEndPoint) {
        state.withLock { $0.ends[run] = point }
    }

    func stop(at point: EarlyEndPoint) {
        state.withLock { $0.stop = point }
    }

    /// The run ends when its host key script starts, and the watch on the run does not hear of it.
    func endUnheard(run: Int) {
        state.withLock { _ = $0.unheardEnds.insert(run) }
    }

    var runCount: Int {
        state.withLock { $0.runs.count }
    }

    func runArguments(_ run: Int) -> [String] {
        state.withLock { $0.runs.count >= run ? $0.runs[run - 1].arguments : [] }
    }

    var calls: [String] {
        state.withLock { $0.calls }
    }

    func reached(_ point: EarlyEndPoint) -> Bool {
        state.withLock { $0.reached.contains(point) }
    }

    func endAll() {
        for run in state.withLock({ $0.runs }) {
            run.end(.success(succeeded()))
        }
    }

    private var latest: (number: Int, run: RunStandIn?) {
        state.withLock { ($0.runs.count, $0.runs.last) }
    }

    private var running: Bool {
        latest.run.map { !$0.hasEnded } ?? false
    }

    private func record(_ call: String) {
        state.withLock { $0.calls.append(call) }
    }

    private func planned(_ number: Int) -> EarlyEndPoint? {
        state.withLock { $0.ends[number] }
    }

    // Acts once per run and point.
    private func arrive(_ point: EarlyEndPoint) async throws {
        let (number, run) = latest
        let (first, ends, stops) = state.withLock { state in
            state.reached.insert(point)
            let first = state.arrived.insert("\(number) \(point)").inserted
            return (first, state.ends[number] == point, state.stop == point)
        }
        guard first, let run else {
            return
        }
        if stops {
            do {
                _ = try await RunStandIn().wait()
            } catch {
                run.end(.success(succeeded()))
                throw error
            }
        }
        if ends {
            run.endRefused()
        }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        if executable == "ssh" {
            let remote = arguments.last ?? ""
            guard remote == "/bin/bash -lc 'true'" else {
                record("ssh \(remote.dropFirst("/bin/bash -lc '".count).prefix(while: { !$0.isWhitespace }))")
                return succeeded()
            }
            record("ssh true")
            try await arrive(.duringTheSSHWait)
            guard running else {
                throw sshFailure(exitCode: 255)
            }
            return succeeded()
        }
        let subcommand = arguments.first ?? ""
        switch subcommand {
        case "ip":
            record("tart ip")
            let number = latest.number
            if planned(number) == .beforeTheAddress {
                try await arrive(.beforeTheAddress)
            } else {
                try await arrive(.duringTheLookup)
                if !running {
                    _ = try await RunStandIn().wait()
                }
            }
            state.withLock { _ = $0.addressGiven.insert(number) }
            return succeeded(leftoverAddress + "\n")
        case "list":
            record("tart list")
            if state.withLock({ $0.addressGiven.contains($0.runs.count) }) {
                try await arrive(.rightAfterTheAddress)
            }
            return succeeded(#"[{"Name":"\#(vm)","Running":\#(running)}]"#)
        case "exec":
            let command = Array(arguments.drop { $0 == "exec" || $0 == "-i" }.dropFirst())
            record("tart exec \(command.first ?? "")")
            if command == ["true"] {
                try await arrive(.duringTheGuestAgentStep)
            } else {
                let (number, run) = latest
                if state.withLock({ $0.unheardEnds.remove(number) != nil }) {
                    run?.endUnheard()
                }
            }
            guard running else {
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "Error: the VM is not running", command: ["tart"] + arguments)
            }
            if command == ["true"] {
                return succeeded()
            }
            throw ProcessRunnerError.failed(exitCode: GuestScripts.noSudoExit, stdout: "", stderr: "sand: sudo -n is not available", command: ["tart"] + arguments)
        case "stop":
            record("tart stop")
            latest.run?.end(.success(succeeded()))
            return succeeded()
        default:
            record("tart \(subcommand)")
            return succeeded()
        }
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        let run = RunStandIn(arguments: arguments)
        state.withLock {
            $0.runs.append(run)
            $0.calls.append("tart run")
        }
        return run.handle
    }
}

private final class Outcome: Sendable {
    private let stored = Mutex<Result<BootOutcome, Error>?>(nil)

    var result: Result<BootOutcome, Error>? {
        stored.withLock { $0 }
    }

    func set(_ result: Result<BootOutcome, Error>) {
        stored.withLock { $0 = result }
    }
}

private func label(_ outcome: BootOutcome) -> String {
    switch outcome {
    case .ready:
        "ready"
    case .ipNotReady:
        "ipNotReady"
    case .sshNotReady:
        "sshNotReady"
    case .untrusted:
        "untrusted"
    case .refusedBesideSuspendedBuilder:
        "refusedBesideSuspendedBuilder"
    }
}

private struct Rig {
    let host = EarlyEndHost()
    let refusals = ToolCacheRefusals()
    let lines: LogLines
    let folder: URL
    let clone: String
    let image: String
    let builderDisk: String
    let stamp = ToolCacheDisk.Stamp(size: 17, modifiedSeconds: 1, modifiedNanoseconds: 0)

    init() throws {
        lines = try LogLines()
        folder = try TemporaryFolders.make("early-end")
        clone = folder.appendingPathComponent("vms/slot/sand-tool-cache.img").path
        image = folder.appendingPathComponent("tools.img").path
        builderDisk = folder.appendingPathComponent("tools.new-build.img").path
        try FileManager.default.createDirectory(atPath: (clone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("not a disk image".utf8).write(to: URL(fileURLWithPath: clone))
    }

    var disk: ToolCacheDisk.Attached {
        ToolCacheDisk.Attached(path: clone, image: image, stamp: stamp)
    }

    var refused: Bool {
        refusals.contains(image, stamp: stamp)
    }

    func attachments(_ kind: EarlyEndDisk) -> BootAttachments {
        switch kind {
        case .toolCache:
            BootAttachments(toolCaches: [disk])
        case .builder:
            BootAttachments(builderDisk: builderDisk)
        case .none:
            BootAttachments()
        }
    }

    func lifecycle() -> VMLifecycle {
        let logger = Logger(label: "test", minimumLevel: .info, sink: lines.sink)
        let tart = Tart(processRunner: host, logger: logger)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil,
            mounts: [],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: .auto, agentTimeout: "2s"),
            guest: "macos"
        )
        let config = Config.RunnerConfig(
            name: host.vm,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run.sh"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: nil
        )
        let detector = GuestOSDetector(tartHome: folder)
        return VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: nil,
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            guestDetector: detector,
            coordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(),
            toolCache: ToolCacheDisk(detector: detector, refusals: refusals),
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 1,
            logger: logger,
            vmLogger: logger,
            sshFiles: SSHFileStore(root: folder.appendingPathComponent("state/ssh"), owner: getpid()),
            runningVMs: RunningVMs()
        )
    }

    func boot(_ kind: EarlyEndDisk) async throws -> String {
        label(try await lifecycle().boot(name: host.vm, attachments: attachments(kind)))
    }

    var said: [String] {
        lines.lines.map { String($0.drop { $0 != " " }.dropFirst()) }
    }

    func count(_ text: String) -> Int {
        lines.count(text)
    }

    // The runs still going end, so nothing waits on them once the test is over.
    func remove() {
        host.endAll()
        lines.remove()
    }
}

private let fallback = "[warning] test VM slot boots without the tool cache tools: tart run ended before the VM was ready with "
private let recorded = "Tart refused it as a disk, so macOS VMs boot without the tool cache tools for an hour"

private func cutShort(_ point: EarlyEndPoint) -> String? {
    switch point {
    case .duringTheLookup, .beforeTheAddress:
        nil
    case .rightAfterTheAddress:
        "[warning] test VM slot: tart run ended right after the VM had an address: \(tartWords)"
    case .duringTheGuestAgentStep:
        "[warning] test VM slot: tart run ended, so sand stops the guest's SSH setup: \(tartWords)"
    case .duringTheSSHWait:
        "[warning] test VM slot: tart run ended, so sand stops waiting for SSH: \(tartWords)"
    }
}

@Suite(.removesTemporaryFolders)
struct EarlyEndBootTests {
    // What testing showed: the address was there at once, left over from an earlier VM of the image, and the run
    // with the refused disk ended a moment later, while sand waited for the Tart guest agent.
    @Test func aRefusedDiskWhoseVMHasALeftOverAddressBootsAgainWithoutTheDisk() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.end(run: 1, at: .duringTheGuestAgentStep)

        let outcome = try await rig.boot(.toolCache)

        #expect(outcome == "ready")
        #expect(rig.host.runCount == 2)
        #expect(rig.host.runArguments(1).contains("--disk"))
        #expect(!rig.host.runArguments(2).contains("--disk"))
        #expect(rig.count("[info] test VM IP \(leftoverAddress)") == 2)
        #expect(rig.count("[warning] test VM slot: tart run ended, so sand stops the guest's SSH setup: \(tartWords)") == 1)
        #expect(rig.count("\(fallback)\(rig.clone) attached (\(tartWords)); starting slot again without it") == 1)
        #expect(rig.count("[warning] test tool cache image \(rig.image): \(recorded), or until the file changes or sand starts again") == 1)
        #expect(rig.refused)
        #expect(!FileManager.default.fileExists(atPath: rig.clone))
    }

    @Test(arguments: EarlyEndPoint.allCases, EarlyEndDisk.allCases)
    func aRunThatEndsBeforeSSHIsReadyIsAnEarlyEnd(point: EarlyEndPoint, disk: EarlyEndDisk) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.end(run: 1, at: point)

        let outcome = try await rig.boot(disk)

        if let line = cutShort(point) {
            #expect(rig.count(line) == 1)
        }
        #expect(rig.count("tart run ended") == (cutShort(point) == nil ? 0 : 1) + (disk == .none ? 0 : 1))
        #expect(rig.count("SSH ready") == (disk == .toolCache ? 1 : 0))
        switch disk {
        case .toolCache:
            #expect(outcome == "ready")
            #expect(rig.host.runCount == 2)
            #expect(!rig.host.runArguments(2).contains("--disk"))
            #expect(rig.count("\(fallback)\(rig.clone) attached (\(tartWords)); starting slot again without it") == 1)
            #expect(rig.count(recorded) == 1)
            #expect(rig.refused)
        case .builder:
            #expect(outcome == "ipNotReady")
            #expect(rig.host.runCount == 1)
            #expect(rig.count("[warning] test tool cache build: tart run ended before the builder was ready with \(rig.builderDisk) attached (\(tartWords))") == 1)
        case .none:
            #expect(outcome == "ipNotReady")
            #expect(rig.host.runCount == 1)
            #expect(rig.count("[warning] test resolve VM IP failed; scheduling restart: vmExitedBeforeIP") == 1)
            try await waitUntil("the end of tart run to be logged") { rig.count("[warning] test tart run for slot exited: \(tartWords)") == 1 }
        }
    }

    @Test(arguments: [EarlyEndPoint.beforeTheAddress] + EarlyEndPoint.afterTheAddress)
    func aStartWithoutTheDiskThatAlsoEndsEarlyLeavesTheImageOn(point: EarlyEndPoint) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.end(run: 1, at: .duringTheLookup)
        rig.host.end(run: 2, at: point)

        let outcome = try await rig.boot(.toolCache)

        #expect(outcome == "ipNotReady")
        #expect(rig.host.runCount == 2)
        #expect(rig.count("\(fallback)\(rig.clone) attached (\(tartWords)); starting slot again without it") == 1)
        #expect(rig.count(recorded) == 0)
        #expect(!rig.refused)
        #expect(rig.count("[warning] test resolve VM IP failed; scheduling restart: vmExitedBeforeIP") == 1)
    }

    @Test(arguments: EarlyEndPoint.afterTheAddress)
    func aRefusedDiskWhoseRunEndsAfterTheAddressIsStartedAgainOnlyOnce(point: EarlyEndPoint) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.end(run: 1, at: point)
        rig.host.end(run: 2, at: point)

        let outcome = try await rig.boot(.toolCache)

        #expect(outcome == "ipNotReady")
        #expect(rig.host.runCount == 2)
        #expect(rig.count(fallback) == 1)
        #expect(!rig.refused)
    }

    // The host key script's `tart exec` fails at once on the VM that has just ended, before the watch on the run hears
    // of the end, so only the look at the run after the step shows it.
    @Test func aStepThatFailsAtOnceBecauseTheRunEndedIsAnEarlyEnd() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.endUnheard(run: 1)

        let outcome = try await rig.boot(.toolCache)

        #expect(outcome == "ready")
        #expect(rig.host.runCount == 2)
        #expect(!rig.host.runArguments(2).contains("--disk"))
        #expect(rig.count("[warning] test VM slot: tart run ended, so sand stops the guest's SSH setup: \(tartWords)") == 1)
        #expect(rig.count("\(fallback)\(rig.clone) attached (\(tartWords)); starting slot again without it") == 1)
        #expect(rig.count(recorded) == 1)
        #expect(rig.refused)
    }

    // A stop cancels the boot before `tart stop` ends the run, as a shutdown, a drain that ends in one, and the
    // on-demand scheduler all do.
    @Test(arguments: EarlyEndPoint.stops, EarlyEndDisk.allCases)
    func aStopDuringTheBootIsNoEarlyEnd(point: EarlyEndPoint, disk: EarlyEndDisk) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        rig.host.stop(at: point)
        let lifecycle = rig.lifecycle()
        let outcome = Outcome()
        let boot = Task { [host = rig.host, attachments = rig.attachments(disk)] in
            do {
                outcome.set(.success(try await lifecycle.boot(name: host.vm, attachments: attachments)))
            } catch {
                outcome.set(.failure(error))
            }
        }
        try await waitUntil("the boot to reach the stop") { rig.host.reached(point) }

        boot.cancel()
        await boot.value

        switch outcome.result {
        case .failure(let error):
            #expect(error is CancellationError)
        case .success(let ended):
            #expect(point == .duringTheSSHWait && label(ended) == "sshNotReady")
        case nil:
            Issue.record("the boot did not end")
        }
        #expect(rig.host.runCount == 1)
        #expect(rig.count("tart run ended") == 0)
        #expect(rig.count(fallback) == 0)
        #expect(rig.count(recorded) == 0)
        #expect(!rig.refused)
    }

    @Test func aNormalBootSaysAndCallsWhatItDidBefore() async throws {
        let rig = try Rig()
        defer { rig.remove() }

        let outcome = try await rig.boot(.toolCache)

        #expect(outcome == "ready")
        #expect(rig.host.calls == [
            "tart run",
            "tart ip",
            "tart list",
            "tart exec true",
            "tart exec /bin/sh",
            "tart list",
            "ssh true",
            "ssh set",
            "ssh set",
        ])
        let disk = "\(rig.clone):sync=none"
        #expect(rig.said == [
            "[info] test VM slot run options: noGraphics=true noAudio=false noClipboard=false nested=false rootDiskOpts=default",
            "[info] test VM slot mounts: none",
            "[info] test boot VM slot",
            "[info] test wait up to 90s for the VM's IP address",
            "[info] test VM IP \(leftoverAddress)",
            "[info] test VM slot status after tart run: running",
            "[info] test VM slot: waiting up to 2s for the Tart guest agent (vm.ssh.verify: auto)",
            "[warning] test VM slot: host key pinning and the login key skipped because the guest agent's user cannot run sudo without a password; using password login without a host key check",
            "[info] test SSH ready after 1 attempt(s)",
            "[warning] test VM slot tool cache is not available for this job: the guest step printed no summary; setup actions download as before",
        ])
        #expect(rig.host.runArguments(1).suffix(2) == ["--disk", disk])
    }
}
