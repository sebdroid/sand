import Foundation
import Synchronization
import Testing
@testable import sand

func makeLifecycle(
    host: FakeVMHost,
    control: RunnerControl,
    healthCheck: Config.HealthCheck? = nil,
    run: Config.RunOptions = .default,
    guest: String? = nil,
    toolCache: Config.ToolCache? = nil,
    // Several caches, and whether the VM's list names them or they are the default it takes.
    toolCaches: [Config.ToolCache]? = nil,
    listed: Bool = true,
    preRun: String? = nil,
    clone: @escaping ToolCacheDisk.Clone = ToolCacheDisk.systemClone,
    disk: ToolCacheDisk? = nil,
    runnerCache: RunnerCache = RunnerCache(),
    logger: Logger = Logger(label: "test", minimumLevel: .critical),
    runningVMs: RunningVMs = RunningVMs(),
    addressWait: AddressWait = AddressWait()
) -> VMLifecycle {
    let tart = Tart(processRunner: host, logger: logger)
    let caches = toolCaches ?? toolCache.map { [$0] } ?? []
    let vm = Config.VM(
        source: .init(type: .local, image: nil, name: "golden"),
        hardware: nil,
        mounts: [],
        run: run,
        diskSizeGb: nil,
        ssh: .standard,
        guest: guest,
        toolCaches: listed ? (toolCaches == nil && toolCache == nil ? nil : caches.map(\.name)) : nil,
        resolvedToolCaches: caches
    )
    let config = Config.RunnerConfig(
        name: host.vmName,
        vm: vm,
        provisioner: .init(type: .script, script: .init(run: "run.sh"), github: nil),
        preRun: preRun,
        postRun: nil,
        stopAfter: 1,
        healthCheck: healthCheck
    )
    return VMLifecycle(
        tart: tart,
        config: config,
        imageRefresh: nil,
        runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: runnerCache,
        guestDetector: GuestOSDetector(tartHome: host.tartHome ?? TemporaryFolders.path("tart")),
        coordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: control,
        toolCache: disk ?? ToolCacheDisk(detector: GuestOSDetector(tartHome: host.tartHome ?? TemporaryFolders.path("tart")), clone: clone),
        sshRetryDelays: [],
        sshWaitInterval: 0.001,
        healthCheckProbeTimeout: 1,
        logger: logger,
        vmLogger: logger,
        runningVMs: runningVMs,
        addressWait: addressWait
    )
}

/// A command that ends with exit 0 after a few polls unless it is terminated first.
private final class ShortCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var terminatedStorage = false

    var terminated: Bool { lock.withLock { terminatedStorage } }

    func handle() -> ProcessHandle {
        ProcessHandle(
            waitAsync: { [self] in
                for _ in 0..<5 {
                    if terminated {
                        throw sshFailure(exitCode: 255)
                    }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                return succeeded("done")
            },
            terminate: { [self] in lock.withLock { terminatedStorage = true } }
        )
    }
}

@Suite(.removesTemporaryFolders)
struct VMLifecycleTests {
    // The line sand logs when SIGQUIT ends it names these, so a VM counts from its tart run until that tart run exits.
    @Test func aBootedVMIsRunningUntilItsTartRunExits() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let running = RunningVMs()
        let lifecycle = makeLifecycle(host: host, control: RunnerControl(), runningVMs: running)
        #expect(running.names.isEmpty)
        _ = try await lifecycle.boot(name: host.vmName, attachments: BootAttachments())
        #expect(running.names == ["lifecycle"])

        try await lifecycle.tart.stop(name: host.vmName)
        try await waitUntil("the tart run to exit") { running.names.isEmpty }
    }

    @Test func aNameStartedTwiceStaysUntilBothHaveStopped() {
        let running = RunningVMs()
        running.started("b")
        running.started("a")
        running.started("b")
        running.stopped("b")
        #expect(running.names == ["a", "b"])
        running.stopped("b")
        running.stopped("a")
        #expect(running.names.isEmpty)
    }

    private func addressLookups(run: Config.RunOptions) async throws -> [[String]] {
        let host = FakeVMHost(vmName: "lifecycle")
        let lookups = Mutex<[[String]]>([])
        host.onTart("ip") { arguments in lookups.withLock { $0.append(arguments) } }
        let lifecycle = makeLifecycle(host: host, control: RunnerControl(), run: run)
        _ = try await lifecycle.boot(name: host.vmName, attachments: BootAttachments())
        return lookups.withLock { $0 }
    }

    @Test func aSoftnetVMsAddressIsAskedOfTheGuestAgent() async throws {
        let softnet = Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true)
        #expect(try await addressLookups(run: softnet).first == ["ip", "lifecycle", "--resolver", "agent", "--wait", "120"])
    }

    @Test func aVMOnTartsOwnNetworkIsLookedUpInTheLeasesAsBefore() async throws {
        #expect(try await addressLookups(run: .default).first == ["ip", "lifecycle", "--wait", "90"])
    }

    // The lookup stops the VM, so the next tick finds it stopped and the health check ends.
    @Test func theHealthCheckAsksTheGuestAgentForASoftnetVMsAddressToo() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let lookups = Mutex<[[String]]>([])
        host.onTart("ip") { arguments in
            lookups.withLock { $0.append(arguments) }
            _ = try? await host.run(executable: "tart", arguments: ["stop", host.vmName], wait: true)
        }
        _ = try host.start(executable: "tart", arguments: ["run", host.vmName])
        let softnet = Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true)
        let lifecycle = makeLifecycle(
            host: host,
            control: RunnerControl(),
            healthCheck: Config.HealthCheck(command: "true", interval: 0.01, delay: 0),
            run: softnet
        )

        await lifecycle.startHealthCheck(name: host.vmName, state: HealthCheckState(), identity: nil) { _ in }.value

        #expect(lookups.withLock { $0 } == [["ip", "lifecycle", "--resolver", "agent", "--wait", "5"]])
    }

    @Test func aSoftnetVMBootsWithTheHostBlockAndLogsTheListsAsPassed() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let host = FakeVMHost(vmName: "lifecycle")
        let run = Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: ["10.20.0.0/16"], softnetBlockHost: true
        )
        let logger = Logger(label: "test", minimumLevel: .debug, sink: lines.sink)
        _ = try await makeLifecycle(host: host, control: RunnerControl(), run: run, logger: logger).boot(name: host.vmName, attachments: BootAttachments())

        let allow = "out proto udp @host port 53,out proto tcp @host port 53,out 10.20.0.0/16"
        let block = "out @host,out proto tcp @host port 1:65535,out proto udp @host port 1:65535,out 224.0.0.0/4"
        #expect(lines.count("VM lifecycle softnet: allow=\(allow) block=\(block)") == 1)
        #expect(lines.count("tart run lifecycle --no-graphics --net-softnet --net-softnet-allow=\(allow) --net-softnet-block=\(block)") == 1)
    }

    @Test func aSoftnetVMWithoutTheKeyBootsWithTheHostBlock() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let host = FakeVMHost(vmName: "lifecycle")
        let run = Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true)
        let logger = Logger(label: "test", minimumLevel: .debug, sink: lines.sink)
        _ = try await makeLifecycle(host: host, control: RunnerControl(), run: run, logger: logger).boot(name: host.vmName, attachments: BootAttachments())

        let allow = SoftnetHostBlock.allow.joined(separator: ",")
        let block = SoftnetHostBlock.block.joined(separator: ",")
        #expect(lines.count("tart run lifecycle --no-graphics --net-softnet --net-softnet-allow=\(allow) --net-softnet-block=\(block)") == 1)
    }

    // In testing, sand logged a warning after every normal job.
    // A session that sand's own stop of the VM ends exits 255 and gets no line, so an idle stop does not warn.
    @Test(arguments: [(Int32(0), "[info] host.lifecycle github runner exited with code 0"), (1, "[warning] host.lifecycle github runner exited with code 1"), (255, nil)])
    func aRunnerThatExitsZeroIsAnInfoLineAndAnyOtherExitAWarning(exitCode: Int32, line: String?) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let host = FakeVMHost(vmName: "lifecycle")
        host.onStart("actions-runner/run.sh") { _ in
            ProcessHandle(
                waitAsync: {
                    if exitCode == 255 {
                        throw sshFailure(exitCode: exitCode)
                    }
                    return ProcessResult(stdout: "", stderr: "", exitCode: exitCode)
                },
                terminate: {}
            )
        }
        let logger = Logger(label: "host.lifecycle", minimumLevel: .info, sink: lines.sink)
        let lifecycle = makeLifecycle(host: host, control: RunnerControl(), logger: logger)
        let client = SSHClient(processRunner: host, host: "10.0.0.2", config: .standard, askpassPath: "/usr/bin/true")

        _ = await lifecycle.runCommands(
            [GitHubProvisioner.runCommand], ssh: client, healthCheckState: HealthCheckState(), input: GitHubProvisioner.jitConfigInput("secret"), healthCheckWait: .ignored
        )

        if let line {
            #expect(lines.count(line) == 1)
        }
        #expect(lines.count("github runner exited") == (line == nil ? 0 : 1))
    }

    @Test func failedHealthCheckEndsTheCommandWhenItEndsCommands() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let command = LongRunningCommand()
        host.onStart("run.sh") { _ in command.handle() }
        let lifecycle = makeLifecycle(host: host, control: RunnerControl())
        let client = SSHClient(processRunner: host, host: "10.0.0.2", config: .standard, askpassPath: "/usr/bin/true")
        let state = HealthCheckState()
        await state.markFailed(message: "vm stopped")

        let outcome = await lifecycle.runCommands(["run.sh"], ssh: client, healthCheckState: state, healthCheckWait: .endsCommand)

        guard case let .healthCheckFailed(message) = outcome else {
            Issue.record("expected healthCheckFailed, got \(outcome)")
            return
        }
        #expect(message == "vm stopped")
        #expect(command.terminated)
    }

    @Test func failedHealthCheckNeitherEndsNorKillsTheCommandWhenIgnored() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let command = ShortCommand()
        host.onStart("run.sh") { _ in command.handle() }
        let lifecycle = makeLifecycle(host: host, control: RunnerControl())
        let client = SSHClient(processRunner: host, host: "10.0.0.2", config: .standard, askpassPath: "/usr/bin/true")
        let state = HealthCheckState()
        await state.markFailed(message: "vm stopped")

        let outcome = await lifecycle.runCommands(["run.sh"], ssh: client, healthCheckState: state, healthCheckWait: .ignored)

        guard case .completed = outcome else {
            Issue.record("expected the command to complete, got \(outcome)")
            return
        }
        #expect(!command.terminated)
    }

    @Test func healthCheckFailureCallsOnFailureInsteadOfTerminating() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let control = RunnerControl()
        let command = LongRunningCommand()
        await control.setProvisioningHandle(command.handle())
        let lifecycle = makeLifecycle(
            host: host,
            control: control,
            healthCheck: Config.HealthCheck(command: "true", interval: 0.01, delay: 0)
        )
        let state = HealthCheckState()
        let reported = Mutex<[String]>([])

        let task = lifecycle.startHealthCheck(name: host.vmName, state: state, identity: nil) { message in
            reported.withLock { $0.append(message) }
        }
        await task.value

        #expect(reported.withLock { $0 } == ["vm stopped"])
        #expect(await state.failureMessage() == "vm stopped")
        #expect(!command.terminated)
    }
}
