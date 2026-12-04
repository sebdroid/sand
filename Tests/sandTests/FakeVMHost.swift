import Foundation
import Testing
@testable import sand

/// Answers the tart and sshpass calls of `Runner.runOnce` so a Runner can run without a VM.
/// SSH handlers are picked by a substring of the remote command and get the 1-based call number for it.
final class FakeVMHost: ProcessRunning, @unchecked Sendable {
    typealias ExecHandler = @Sendable (_ call: Int) async throws -> ProcessResult
    typealias StartHandler = @Sendable (_ call: Int) -> ProcessHandle
    typealias LinesStartHandler = @Sendable (_ call: Int, _ lines: OutputLines?) -> ProcessHandle
    typealias TartHook = @Sendable (_ arguments: [String]) async -> Void

    let vmName: String
    private let lock = NSLock()
    private var execHandlers: [(match: String, handler: ExecHandler)] = []
    private var startHandlers: [(match: String, handler: LinesStartHandler)] = []
    private var ipHandlers: [Int: ExecHandler] = [:]
    private var tartHooks: [String: TartHook] = [:]
    private var calls: [String: Int] = [:]
    private var vmRunning = false

    init(vmName: String) {
        self.vmName = vmName
    }

    func onExec(_ match: String, _ handler: @escaping ExecHandler) {
        lock.withLock { execHandlers.append((match, handler)) }
    }

    func onStart(_ match: String, _ handler: @escaping StartHandler) {
        onStart(match, withLines: { call, _ in handler(call) })
    }

    /// The handler gets the command's line callback, so a fake run.sh can print lines.
    func onStart(_ match: String, withLines handler: @escaping LinesStartHandler) {
        lock.withLock { startHandlers.append((match, handler)) }
    }

    /// Runs before the fake answers a tart subcommand, such as "pull" or "clone".
    func onTart(_ subcommand: String, _ hook: @escaping TartHook) {
        lock.withLock { tartHooks[subcommand] = hook }
    }

    func onIP(wait: Int, _ handler: @escaping ExecHandler) {
        lock.withLock { ipHandlers[wait] = handler }
    }

    func callCount(_ match: String) -> Int {
        lock.withLock { calls[match, default: 0] }
    }

    func ipCallCount(wait: Int) -> Int {
        callCount(ipKey(wait))
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        if executable == "tart" {
            return try await tart(arguments)
        }
        let remote = arguments.last ?? ""
        let (handler, call) = lock.withLock { () -> (ExecHandler?, Int) in
            guard let entry = execHandlers.first(where: { remote.contains($0.match) }) else {
                return (nil, 0)
            }
            calls[entry.match, default: 0] += 1
            return (entry.handler, calls[entry.match, default: 0])
        }
        guard let handler else {
            return succeeded()
        }
        return try await handler(call)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        if executable == "tart" {
            lock.withLock { vmRunning = true }
            return ProcessHandle(
                waitAsync: { [self] in
                    while lock.withLock({ vmRunning }) {
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                    return succeeded()
                },
                terminate: {}
            )
        }
        let remote = arguments.last ?? ""
        let (handler, call) = lock.withLock { () -> (LinesStartHandler?, Int) in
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
        switch arguments.first {
        case "list":
            let running = lock.withLock { vmRunning }
            return succeeded(#"[{"Name":"\#(vmName)","Running":\#(running)}]"#)
        case "ip":
            let wait = Int(arguments.last ?? "") ?? 0
            let (handler, call) = lock.withLock { () -> (ExecHandler?, Int) in
                calls[ipKey(wait), default: 0] += 1
                return (ipHandlers[wait], calls[ipKey(wait), default: 0])
            }
            guard let handler else {
                return succeeded("10.0.0.2\n")
            }
            return try await handler(call)
        case "stop":
            lock.withLock { vmRunning = false }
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

func earlyEndReason(_ runner: Runner) async -> RestartReason? {
    do {
        try await runner.run()
        Issue.record("expected the run to end early")
    } catch Runner.RunnerError.iterationFailed(let reason) {
        return reason
    } catch {
        Issue.record("expected Runner.RunnerError.iterationFailed, got \(error)")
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
    healthCheckProbeTimeout: TimeInterval = Runner.defaultHealthCheckProbeTimeout
) -> Runner {
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: host, logger: logger)
    let vm = Config.VM(
        source: .init(type: .local, image: nil, name: "golden"),
        hardware: nil,
        mounts: [],
        cache: nil,
        run: .default,
        diskSizeGb: nil,
        ssh: ssh
    )
    let config = Config.RunnerConfig(
        name: host.vmName,
        vm: vm,
        provisioner: provisioner ?? .init(type: .script, script: .init(run: provisionerRun), github: nil),
        preRun: preRun,
        postRun: postRun,
        stopAfter: 1,
        healthCheck: healthCheck
    )
    return Runner(
        tart: tart,
        github: github,
        provisioner: GitHubProvisioner(),
        runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(),
        config: config,
        shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: RunnerControl(),
        vmName: host.vmName,
        logLabel: host.vmName,
        logLevel: .critical,
        logSink: nil,
        sshRetryDelays: Runner.defaultSSHRetryDelays.map { _ in 0.01 },
        sshWaitInterval: 0.001,
        healthCheckProbeTimeout: healthCheckProbeTimeout
    )
}
