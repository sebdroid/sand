import Foundation
import Testing
@testable import sand

/// Answers the tart and ssh calls of `Runner.runOnce` so a Runner can run without a VM.
/// SSH handlers are picked by a substring of the remote command and get the 1-based call number for it.
/// With `tracksClones`, `tart list` shows only the VMs cloned and not deleted, each with its own running state;
/// otherwise it always shows `vmName`, running while any VM runs.
/// With `tartHome`, `tart clone` makes `<tartHome>/vms/<name>` and `tart delete` removes that folder with everything
/// in it, as Tart's VMDirectory.delete does, so a tool cache clone inside it goes with the VM.
/// With `endTartRun`, a `tart run` the rule picks ends at once with tart's words on stderr, and `tart ip` for that VM
/// waits until it is cancelled, as Tart does when it refuses an attached disk.
/// `tart suspend` saves a tracked VM: its `tart run` ends and `tart list` shows it suspended until it runs again. A
/// `tart run --suspendable` reports its own end, as a real process does.
final class FakeVMHost: ProcessRunning, @unchecked Sendable {
    typealias ExecHandler = @Sendable (_ call: Int) async throws -> ProcessResult
    typealias CommandHandler = @Sendable (_ remote: String, _ call: Int) async throws -> ProcessResult
    typealias StartHandler = @Sendable (_ call: Int) -> ProcessHandle
    typealias LinesStartHandler = @Sendable (_ call: Int, _ lines: OutputLines?) -> ProcessHandle
    typealias TartHook = @Sendable (_ arguments: [String]) async -> Void

    let vmName: String
    let tracksClones: Bool
    let tartHome: URL?
    let log: EventLog?
    private let lock = NSLock()
    private var execHandlers: [(match: String, handler: CommandHandler)] = []
    private var startHandlers: [(match: String, handler: LinesStartHandler)] = []
    private var ipHandlers: [Int: ExecHandler] = [:]
    private var tartHooks: [String: TartHook] = [:]
    private var tartAnswers: [String: @Sendable ([String]) async throws -> ProcessResult] = [:]
    private var calls: [String: Int] = [:]
    private var vmRunning = false
    private var vms: [String: Bool] = [:]
    private var suspendedVMs: Set<String> = []
    private var tartFailures: [String: (times: Int, stderr: String)] = [:]
    private var ociImages: Set<String>?
    private var tartRuns: [[String]] = []
    private var remotes: [String] = []
    private var runArguments: [String: [String]] = [:]
    private var runCounts: [String: Int] = [:]
    private var earlyEnd: (stderr: String, when: @Sendable ([String]) -> Bool)?
    private var endedEarly: Set<String> = []
    private var earlyEndSeen: Set<String> = []
    private var runWaitsCancelled: Set<String> = []
    private var execRemotes: [String] = []
    private var inputs: [(remote: String, data: Data)] = []
    private var sshArgumentLists: [[String]] = []

    init(vmName: String, tracksClones: Bool = false, tartHome: URL? = nil, log: EventLog? = nil) {
        self.vmName = vmName
        self.tracksClones = tracksClones
        self.tartHome = tartHome
        self.log = log
    }

    func vmDirectory(_ name: String) -> URL? {
        tartHome?.appendingPathComponent("vms").appendingPathComponent(name)
    }

    /// Every command run over ssh and waited for, as ssh got it.
    var execCommands: [String] {
        lock.withLock { execRemotes }
    }

    /// The arguments of the last `tart run` of a VM.
    func runArguments(_ name: String) -> [String]? {
        lock.withLock { runArguments[name] }
    }

    /// How many times `tart run` started a VM.
    func runCount(_ name: String) -> Int {
        lock.withLock { runCounts[name, default: 0] }
    }

    /// From now on every `tart run` whose arguments `when` picks ends at once with `stderr`.
    func endTartRun(stderr: String, when: @escaping @Sendable ([String]) -> Bool) {
        lock.withLock { earlyEnd = (stderr, when) }
    }

    /// The next `times` calls of a tart subcommand, such as "delete", fail without doing anything, with tart's
    /// words on stderr when given.
    func failTart(_ subcommand: String, times: Int, stderr: String? = nil) {
        lock.withLock { tartFailures[subcommand] = (times, stderr ?? "tart \(subcommand) failed") }
    }

    /// From now on `tart list --source oci` shows these images and every image pulled since.
    func cacheOCI(_ images: [String]) {
        lock.withLock { ociImages = Set(images) }
    }

    func isListed(_ name: String) -> Bool {
        lock.withLock { vms[name] != nil }
    }

    func isRunning(_ name: String) -> Bool {
        lock.withLock { tracksClones ? vms[name] == true : vmRunning }
    }

    /// Lists a VM, or changes whether it runs, without a tart call in the log, as one an earlier sand left.
    func place(_ name: String, running: Bool) {
        lock.withLock { vms[name] = running }
    }

    /// Lists a VM that `tart suspend` saved and that does not run.
    func placeSuspended(_ name: String) {
        lock.withLock {
            vms[name] = false
            suspendedVMs.insert(name)
        }
    }

    func onExec(_ match: String, _ handler: @escaping ExecHandler) {
        onExecCommand(match) { _, call in try await handler(call) }
    }

    /// The handler also gets the remote command, as ssh got it.
    func onExecCommand(_ match: String, _ handler: @escaping CommandHandler) {
        lock.withLock { execHandlers.append((match, handler)) }
    }

    func onStart(_ match: String, _ handler: @escaping StartHandler) {
        onStart(match, withLines: { call, _ in handler(call) })
    }

    /// The handler gets the command's line callback, so a fake run.sh can print lines.
    func onStart(_ match: String, withLines handler: @escaping LinesStartHandler) {
        lock.withLock { startHandlers.append((match, handler)) }
    }

    /// Answers every call of a tart subcommand, such as "ip" or "exec", in place of the fake, with its arguments.
    func answerTart(_ subcommand: String, _ handler: @escaping @Sendable ([String]) async throws -> ProcessResult) {
        lock.withLock { tartAnswers[subcommand] = handler }
    }

    func isSuspended(_ name: String) -> Bool {
        lock.withLock { suspendedVMs.contains(name) }
    }

    /// Runs before the fake answers a tart subcommand, such as "pull" or "clone".
    func onTart(_ subcommand: String, _ hook: @escaping TartHook) {
        lock.withLock { tartHooks[subcommand] = hook }
    }

    func onIP(wait: Int, _ handler: @escaping ExecHandler) {
        lock.withLock { ipHandlers[wait] = handler }
    }

    /// The arguments of every `tart run`, in order.
    var tartRunArguments: [[String]] {
        lock.withLock { tartRuns }
    }

    /// What every ssh and scp call sent to the guest, in order: ssh's remote command and scp's destination.
    var remoteCommands: [String] {
        lock.withLock { remotes }
    }

    func callCount(_ match: String) -> Int {
        lock.withLock { calls[match, default: 0] }
    }

    func ipCallCount(wait: Int) -> Int {
        callCount(ipKey(wait))
    }

    /// Whether a wait on the VM's latest `tart run` has ended because its task was cancelled.
    func runWaitCancelled(_ name: String) -> Bool {
        lock.withLock { runWaitsCancelled.contains(name) }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        if executable == "tart" {
            return try await tart(arguments)
        }
        let remote = arguments.last ?? ""
        let (handler, call) = lock.withLock { () -> (CommandHandler?, Int) in
            remotes.append(remote)
            execRemotes.append(remote)
            guard let entry = execHandlers.first(where: { remote.contains($0.match) }) else {
                return (nil, 0)
            }
            calls[entry.match, default: 0] += 1
            return (entry.handler, calls[entry.match, default: 0])
        }
        guard let handler else {
            // A guest without pkill, so that a stop cuts the session at once unless a test answers the tell.
            if remote.contains(RunnerControl.tellCommand) {
                throw sshFailure(exitCode: 127)
            }
            return succeeded()
        }
        return try await handler(remote, call)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    /// A command run to its end with standard input records the input, as a started one does.
    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        if executable == "ssh", case .data(let data)? = standardInput {
            lock.withLock { inputs.append((arguments.last ?? "", data)) }
        }
        return try await run(executable: executable, arguments: arguments, wait: wait)
    }

    /// The standard input of every ssh command started with one, with its remote command.
    var standardInputs: [(remote: String, data: Data)] {
        lock.withLock { inputs }
    }

    /// The arguments of every ssh command started, in order.
    var startedSSHArguments: [[String]] {
        lock.withLock { sshArgumentLists }
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle {
        if executable == "ssh", case .data(let data)? = standardInput {
            lock.withLock { inputs.append((arguments.last ?? "", data)) }
        }
        return try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        if executable == "ssh" {
            lock.withLock { sshArgumentLists.append(arguments) }
        }
        if executable == "tart" {
            let name = arguments.dropFirst().first ?? vmName
            log?.append("tart run \(name)")
            let refusal = lock.withLock { () -> String? in
                tartRuns.append(arguments)
                runArguments[name] = arguments
                runCounts[name, default: 0] += 1
                earlyEndSeen.remove(name)
                runWaitsCancelled.remove(name)
                if let earlyEnd, earlyEnd.when(arguments) {
                    endedEarly.insert(name)
                    return earlyEnd.stderr
                }
                endedEarly.remove(name)
                vmRunning = true
                suspendedVMs.remove(name)
                if tracksClones {
                    vms[name] = true
                }
                return nil
            }
            let reportsEnd = arguments.contains("--suspendable")
            let ended: @Sendable () -> Bool = { [self] in !isRunning(name) }
            if let refusal {
                let refusedEnded: @Sendable () -> Bool = { true }
                return ProcessHandle(
                    waitAsync: { [self] in
                        lock.withLock { _ = earlyEndSeen.insert(name) }
                        throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: refusal, command: ["tart"] + arguments)
                    },
                    terminate: {},
                    hasEnded: reportsEnd ? refusedEnded : nil
                )
            }
            return ProcessHandle(
                waitAsync: { [self] in
                    do {
                        while isRunning(name) {
                            try await Task.sleep(nanoseconds: 10_000_000)
                        }
                    } catch {
                        lock.withLock { _ = runWaitsCancelled.insert(name) }
                        throw error
                    }
                    return succeeded()
                },
                terminate: {},
                hasEnded: reportsEnd ? ended : nil
            )
        }
        let remote = arguments.last ?? ""
        let (handler, call) = lock.withLock { () -> (LinesStartHandler?, Int) in
            remotes.append(remote)
            guard let entry = startHandlers.first(where: { remote.contains($0.match) }) else {
                return (nil, 0)
            }
            calls[entry.match, default: 0] += 1
            return (entry.handler, calls[entry.match, default: 0])
        }
        guard let handler else {
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        return handler(call, lines)
    }

    private func ipKey(_ wait: Int) -> String {
        "tart ip --wait \(wait)"
    }

    private func tart(_ arguments: [String]) async throws -> ProcessResult {
        if let hook = lock.withLock({ arguments.first.flatMap { tartHooks[$0] } }) {
            await hook(arguments)
        }
        let subcommand = arguments.first ?? ""
        lock.withLock { calls["tart \(subcommand)", default: 0] += 1 }
        let name = subcommand == "clone" ? arguments.dropFirst(2).first : arguments.dropFirst().first
        log?.append((["tart", subcommand] + (subcommand == "list" ? [] : [name].compactMap { $0 })).joined(separator: " "))
        let failure = lock.withLock { () -> String? in
            guard let failure = tartFailures[subcommand], failure.times > 0 else {
                return nil
            }
            tartFailures[subcommand] = (failure.times - 1, failure.stderr)
            return failure.stderr
        }
        if let failure {
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: failure, command: ["tart"] + arguments)
        }
        if let answer = lock.withLock({ tartAnswers[subcommand] }) {
            return try await answer(arguments)
        }
        switch subcommand {
        case "suspend":
            if tracksClones, let name {
                lock.withLock {
                    vms[name] = false
                    suspendedVMs.insert(name)
                }
            }
            return succeeded()
        case "pull":
            if let name {
                lock.withLock { _ = ociImages?.insert(name) }
            }
            return succeeded()
        case "list" where arguments.contains("oci"):
            if let images = lock.withLock({ ociImages }) {
                return succeeded(images.sorted().joined(separator: "\n"))
            }
            fallthrough
        case "list":
            if tracksClones {
                let (listed, suspended) = lock.withLock { (vms.sorted { $0.key < $1.key }, suspendedVMs) }
                return succeeded("[" + listed.map { vm in
                    let state = vm.value ? "running" : suspended.contains(vm.key) ? "suspended" : "stopped"
                    return #"{"Name":"\#(vm.key)","Running":\#(vm.value),"State":"\#(state)"}"#
                }.joined(separator: ",") + "]")
            }
            let running = lock.withLock { vmRunning }
            return succeeded(#"[{"Name":"\#(vmName)","Running":\#(running)}]"#)
        case "clone":
            if tracksClones, let name {
                lock.withLock { vms[name] = false }
            }
            if let name, let directory = vmDirectory(name) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            return succeeded()
        case "delete":
            if tracksClones, let name {
                lock.withLock {
                    vms[name] = nil
                    suspendedVMs.remove(name)
                }
            }
            if let name, let directory = vmDirectory(name), FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            return succeeded()
        case "ip":
            let wait = Int(arguments.last ?? "") ?? 0
            let (handler, call) = lock.withLock { () -> (ExecHandler?, Int) in
                calls[ipKey(wait), default: 0] += 1
                return (ipHandlers[wait], calls[ipKey(wait), default: 0])
            }
            if let name, lock.withLock({ endedEarly.contains(name) }) {
                // A boot cancelled during the refused run still sees the run's end before this cancel, so the
                // early end is what resolveIP reports.
                while !(Task.isCancelled && lock.withLock({ earlyEndSeen.contains(name) })) {
                    if Task.isCancelled {
                        await Task.yield()
                    } else {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
                throw CancellationError()
            }
            guard let handler else {
                return succeeded("10.0.0.2\n")
            }
            return try await handler(call)
        case "stop":
            lock.withLock {
                vmRunning = false
                if tracksClones, let name, vms[name] != nil {
                    vms[name] = false
                }
            }
            return succeeded()
        default:
            return succeeded()
        }
    }
}

/// A provisioner command that runs until it is terminated, like a runner waiting for jobs.
final class LongRunningCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var terminatedStorage = false

    var terminated: Bool { lock.withLock { terminatedStorage } }

    func handle() -> ProcessHandle {
        ProcessHandle(
            waitAsync: { [self] in
                while !terminated {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                throw sshFailure(exitCode: 255)
            },
            terminate: { [self] in lock.withLock { terminatedStorage = true } }
        )
    }
}

func sshFailure(exitCode: Int32) -> ProcessRunnerError {
    .failed(exitCode: exitCode, stdout: "", stderr: "", command: ["ssh"])
}

// For a loop with a stopAfter that a test runs for one VM: its first failed VM parks it until a reload, which ends it
// as when every loop sand serves is bounded.
func firstFailureParking(_ vm: String, stopAfter: Int?) -> (parking: WarmParking?, parkEndsRun: Bool) {
    guard stopAfter != nil else {
        return (nil, false)
    }
    let unit = ParkUnit.script(vm)
    let parks = TypeParks(rules: [unit: ParkRule(after: 1, duration: nil)], file: nil, logger: Logger(label: "test", minimumLevel: .critical))
    return (WarmParking(parks: parks, unit: unit), true)
}

// What the VM that ended a loop of firstFailureParking failed with, as its park records it.
func firstFailure(_ runner: Runner, sourceLocation: SourceLocation = #_sourceLocation) async -> String? {
    do {
        try await runner.run()
        Issue.record("expected the run to end at its first failed VM", sourceLocation: sourceLocation)
    } catch is BoundedRunParked {
        return await runner.parking?.parks.all().values.first?.lastError
    } catch {
        Issue.record("expected BoundedRunParked, got \(error)", sourceLocation: sourceLocation)
    }
    return nil
}

func succeeded(_ stdout: String = "") -> ProcessResult {
    ProcessResult(stdout: stdout, stderr: "", exitCode: 0)
}

func makeRunner(
    host: FakeVMHost,
    provisionerRun: String,
    preRun: String? = nil,
    postRun: String? = nil,
    healthCheck: Config.HealthCheck? = nil,
    ssh: Config.SSH = .standard,
    provisioner: Config.Provisioner? = nil,
    github: GitHubService? = nil,
    healthCheckProbeTimeout: TimeInterval = Runner.defaultHealthCheckProbeTimeout,
    stopAfter: Int? = 1,
    shutdownCoordinator: VMShutdownCoordinator? = nil,
    control: RunnerControl = RunnerControl(),
    logLevel: LogLevel = .critical,
    logSink: LogFileSink? = nil,
    diskSizeGb: Int? = nil,
    guest: String? = nil,
    toolCache: Config.ToolCache? = nil
) -> Runner {
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: host, logger: logger)
    let vm = Config.VM(
        source: .init(type: .local, image: nil, name: "golden"),
        hardware: nil,
        mounts: [],
        run: .default,
        diskSizeGb: diskSizeGb,
        ssh: ssh,
        guest: guest,
        toolCache: toolCache
    )
    let config = Config.RunnerConfig(
        name: host.vmName,
        vm: vm,
        provisioner: provisioner ?? .init(type: .script, script: .init(run: provisionerRun), github: nil),
        preRun: preRun,
        postRun: postRun,
        stopAfter: stopAfter,
        healthCheck: healthCheck
    )
    let ending = firstFailureParking(host.vmName, stopAfter: stopAfter)
    return Runner(
        tart: tart,
        github: github,
        provisioner: GitHubProvisioner(),
        runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(),
        config: config,
        shutdownCoordinator: shutdownCoordinator ?? VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: control,
        vmName: host.vmName,
        logLabel: host.vmName,
        logLevel: logLevel,
        logSink: logSink,
        sshRetryDelays: Runner.defaultSSHRetryDelays.map { _ in 0.01 },
        sshWaitInterval: 0.001,
        healthCheckProbeTimeout: healthCheckProbeTimeout,
        guestDetector: GuestOSDetector(tartHome: host.tartHome ?? TemporaryFolders.path("tart")),
        budget: stopAfter.map { RunBudget(limit: $0) },
        parking: ending.parking,
        parkEndsRun: ending.parkEndsRun
    )
}
