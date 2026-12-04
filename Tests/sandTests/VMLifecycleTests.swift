import Foundation
import Synchronization
import Testing
@testable import sand

private func makeLifecycle(host: FakeVMHost, control: RunnerControl, healthCheck: Config.HealthCheck? = nil) -> VMLifecycle {
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: host, logger: logger)
    let vm = Config.VM(
        source: .init(type: .local, image: nil, name: "golden"),
        hardware: nil,
        mounts: [],
        cache: nil,
        run: .default,
        diskSizeGb: nil,
        ssh: .standard
    )
    let config = Config.RunnerConfig(
        name: host.vmName,
        vm: vm,
        provisioner: .init(type: .script, script: .init(run: "run.sh"), github: nil),
        preRun: nil,
        postRun: nil,
        stopAfter: 1,
        healthCheck: healthCheck
    )
    return VMLifecycle(
        tart: tart,
        config: config,
        imageRefresh: nil,
        runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(),
        coordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: control,
        sshRetryDelays: [],
        sshWaitInterval: 0.001,
        healthCheckProbeTimeout: 1,
        logger: logger,
        vmLogger: logger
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

struct VMLifecycleTests {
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

        let task = lifecycle.startHealthCheck(name: host.vmName, state: state) { message in
            reported.withLock { $0.append(message) }
        }
        await task.value

        #expect(reported.withLock { $0 } == ["vm stopped"])
        #expect(await state.failureMessage() == "vm stopped")
        #expect(!command.terminated)
    }
}
