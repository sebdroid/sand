import Foundation
import Synchronization
import Testing
@testable import sand

/// What `tart list` says about the VM once sand has asked its guest agent.
enum TartSays: String, CaseIterable, Sendable {
    case running
    case stopped
    case notListed
    case listFails

    static let notRunning: [TartSays] = [.stopped, .notListed, .listFails]

    var detail: String {
        switch self {
        case .running:
            "running"
        case .stopped:
            "stopped"
        case .notListed:
            "not listed"
        case .listFails:
            "tart list failed: tart exited with code 1: \(listError)"
        }
    }
}

private let listError = "Error: the list of VMs could not be read"
private let address = "192.168.64.7"

/// A `tart run` that keeps going until the test ends it.
private final class HeldRun: Sendable {
    private let waiters = Mutex<(ended: Bool, list: [UUID: CheckedContinuation<ProcessResult, Error>])>((false, [:]))

    func end() {
        let list = waiters.withLock { state in
            state.ended = true
            defer { state.list = [:] }
            return Array(state.list.values)
        }
        for waiter in list {
            waiter.resume(returning: succeeded())
        }
    }

    func wait() async throws -> ProcessResult {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let known: Result<ProcessResult, Error>? = waiters.withLock { state in
                    if state.ended {
                        return .success(succeeded())
                    }
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    state.list[id] = continuation
                    return nil
                }
                if let known {
                    continuation.resume(with: known)
                }
            }
        } onCancel: {
            waiters.withLock { $0.list.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

/// One VM whose `tart run` keeps going and whose address answers SSH. Tart reports the VM running until sand first asks
/// its guest agent, and from then on as the test says. A silent agent fails each `tart exec` with Tart's words for that
/// state; an agent that answers has a user without passwordless `sudo`.
private final class SilentAgentHost: ProcessRunning, Sendable {
    let vm = "slot"
    let agentAnswers: Bool
    let tartSays: TartSays
    private let run = HeldRun()

    private struct State {
        var askedAgent = false
        var calls: [String] = []
        var sshEnvironments: [[String: String]] = []
    }

    private let state = Mutex(State())

    init(agentAnswers: Bool = false, tartSays: TartSays = .running) {
        self.agentAnswers = agentAnswers
        self.tartSays = tartSays
    }

    var calls: [String] {
        state.withLock { $0.calls }
    }

    var callsAfterTheAgentWait: [String] {
        let calls = calls
        guard let last = calls.lastIndex(of: "tart exec true") else {
            return []
        }
        return Array(calls[(last + 1)...])
    }

    var sshEnvironments: [[String: String]] {
        state.withLock { $0.sshEnvironments }
    }

    var agentWords: String {
        tartSays == .running
            ? "Error: Failed to connect to the VM using its control socket: unavailable. Is the Tart Guest Agent running?"
            : "VM \"\(vm)\" is not running"
    }

    func endRun() {
        run.end()
    }

    private func record(_ call: String) {
        state.withLock { $0.calls.append(call) }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        if executable == "ssh" || executable == "scp" {
            state.withLock {
                $0.calls.append(executable)
                $0.sshEnvironments.append(environment)
            }
            return succeeded()
        }
        let subcommand = arguments.first ?? ""
        switch subcommand {
        case "ip":
            record("tart ip")
            return succeeded(address + "\n")
        case "list":
            record("tart list")
            let says = state.withLock { $0.askedAgent } ? tartSays : .running
            switch says {
            case .running, .stopped:
                return succeeded(#"[{"Name":"\#(vm)","Running":\#(says == .running)}]"#)
            case .notListed:
                return succeeded("[]")
            case .listFails:
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: listError, command: ["tart"] + arguments)
            }
        case "exec":
            let command = Array(arguments.drop { $0 == "exec" || $0 == "-i" }.dropFirst())
            record("tart exec \(command.first ?? "")")
            guard command == ["true"] else {
                throw ProcessRunnerError.failed(exitCode: GuestScripts.noSudoExit, stdout: "", stderr: "sand: sudo -n is not available", command: ["tart"] + arguments)
            }
            state.withLock { $0.askedAgent = true }
            if agentAnswers {
                return succeeded()
            }
            throw ProcessRunnerError.failed(exitCode: tartSays == .running ? 1 : 2, stdout: "", stderr: agentWords, command: ["tart"] + arguments)
        default:
            record("tart \(subcommand)")
            return succeeded()
        }
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        guard executable == "tart" else {
            record(executable)
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        record("tart run")
        return ProcessHandle(waitAsync: { [run] in try await run.wait() }, terminate: {})
    }
}

private struct Boot {
    let host: SilentAgentHost
    let lines: LogLines
    let folder: URL

    init(_ host: SilentAgentHost) throws {
        self.host = host
        lines = try LogLines()
        folder = try TemporaryFolders.make("silent-agent")
    }

    func run(_ verify: Config.SSH.Verify) async throws -> BootOutcome {
        let logger = Logger(label: "test", minimumLevel: .info, sink: lines.sink)
        let tart = Tart(processRunner: host, logger: logger)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil,
            mounts: [],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: verify, agentTimeout: "1s"),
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
        let lifecycle = VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: nil,
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            guestDetector: detector,
            coordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(),
            toolCache: ToolCacheDisk(detector: detector, refusals: ToolCacheRefusals()),
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 1,
            logger: logger,
            vmLogger: logger,
            sshFiles: SSHFileStore(root: folder.appendingPathComponent("state/ssh"), owner: getpid()),
            runningVMs: RunningVMs()
        )
        return try await lifecycle.boot(name: host.vm, attachments: BootAttachments())
    }

    func count(_ text: String) -> Int {
        lines.count(text)
    }

    func remove() {
        host.endRun()
        lines.remove()
    }
}

private func notRunningLine(_ says: TartSays) -> String {
    "[error] test VM slot: Tart does not report the VM as running (\(says.detail)) after the Tart guest agent stayed silent for 1s, so sand does not fall back to password login without a host key check; not using this VM"
}

private func silentReason(_ host: SilentAgentHost) -> String {
    let code = host.tartSays == .running ? 1 : 2
    return "the Tart guest agent did not answer within 1s (tart exited with code \(code): \(host.agentWords)); the image golden may not include it"
}

@Suite(.removesTemporaryFolders)
struct SilentAgentStatusTests {
    // In testing, the silent-agent fallback came out for a VM whose `tart run` had ended, at an address left over from
    // an earlier VM of the image.
    @Test(arguments: TartSays.notRunning, [Config.SSH.Verify.auto, .required])
    func aVMThatTartDoesNotReportRunningIsNeverUsedWithoutAHostKeyCheck(says: TartSays, verify: Config.SSH.Verify) async throws {
        let boot = try Boot(SilentAgentHost(tartSays: says))
        defer { boot.remove() }

        let outcome = try await boot.run(verify)

        if case let .untrusted(reason) = outcome {
            #expect(reason == "Tart does not report the VM as running (\(says.detail)) after the Tart guest agent stayed silent for 1s")
        } else {
            Issue.record("expected untrusted, got \(outcome)")
        }
        #expect(boot.count(notRunningLine(says)) == 1)
        #expect(boot.lines.lines.filter { $0.contains("[error]") }.count == 1)
        #expect(boot.count("skipped") == 0)
        #expect(boot.count("vm.ssh.verify is required") == 0)
        #expect(!boot.host.calls.contains("ssh"))
        #expect(!boot.host.calls.contains("scp"))
        #expect(boot.host.callsAfterTheAgentWait == ["tart list"])
    }

    @Test func aRunningVMWithASilentAgentFallsBackUnderAutoAsBefore() async throws {
        let boot = try Boot(SilentAgentHost(tartSays: .running))
        defer { boot.remove() }

        let outcome = try await boot.run(.auto)

        guard case .ready = outcome else {
            Issue.record("expected ready, got \(outcome)")
            return
        }
        #expect(boot.count("[warning] test VM slot: host key pinning and the login key skipped because \(silentReason(boot.host)); using password login without a host key check") == 1)
        #expect(boot.count("[error]") == 0)
        #expect(boot.count("Tart does not report the VM as running") == 0)
        #expect(boot.host.callsAfterTheAgentWait == ["tart list", "tart list", "ssh"])
        let environments = boot.host.sshEnvironments
        #expect(!environments.isEmpty)
        #expect(environments.allSatisfy { $0[SSHAskpass.passwordVariable] == "admin" })
    }

    @Test func aRunningVMWithASilentAgentFailsUnderRequiredAsBefore() async throws {
        let boot = try Boot(SilentAgentHost(tartSays: .running))
        defer { boot.remove() }

        let outcome = try await boot.run(.required)

        guard case let .untrusted(reason) = outcome else {
            Issue.record("expected untrusted, got \(outcome)")
            return
        }
        #expect(reason == silentReason(boot.host))
        #expect(boot.count("[error] test VM slot: vm.ssh.verify is required, but \(silentReason(boot.host)); not using this VM") == 1)
        #expect(boot.count("Tart does not report the VM as running") == 0)
        #expect(boot.host.callsAfterTheAgentWait == ["tart list"])
        #expect(!boot.host.calls.contains("ssh"))
    }

    @Test func anAgentThatAnswersAddsNoStatusCall() async throws {
        let boot = try Boot(SilentAgentHost(agentAnswers: true))
        defer { boot.remove() }

        let outcome = try await boot.run(.auto)

        guard case .ready = outcome else {
            Issue.record("expected ready, got \(outcome)")
            return
        }
        #expect(boot.host.calls == ["tart run", "tart ip", "tart list", "tart exec true", "tart exec /bin/sh", "tart list", "ssh"])
        #expect(boot.count("Tart does not report the VM as running") == 0)
        #expect(boot.count("skipped because the guest agent's user cannot run sudo without a password") == 1)
    }

    @Test func verifyOffAsksNeitherTheAgentNorTheStatus() async throws {
        let boot = try Boot(SilentAgentHost())
        defer { boot.remove() }

        let outcome = try await boot.run(.off)

        guard case .ready = outcome else {
            Issue.record("expected ready, got \(outcome)")
            return
        }
        #expect(boot.host.calls == ["tart run", "tart ip", "tart list", "tart list", "ssh"])
        #expect(boot.count("Tart does not report the VM as running") == 0)
        #expect(boot.count("guest agent") == 0)
    }
}
