import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct StopAfterTests {
    private enum Scenario {
        case sshNeverReady
        case vmExitsBeforeIP
        case healthCheckFails
        case succeeds
    }

    private final class VMFake: ProcessRunning, @unchecked Sendable {
        private let lock = NSLock()
        private let scenario: Scenario
        private var _clones = 0
        private var _deletes = 0
        private var _sshCalls = 0
        var clones: Int { lock.withLock { _clones } }
        var deletes: Int { lock.withLock { _deletes } }
        var sshCalls: Int { lock.withLock { _sshCalls } }

        init(_ scenario: Scenario) {
            self.scenario = scenario
        }

        func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
            if executable == "ssh" || executable == "scp" {
                lock.withLock { _sshCalls += 1 }
                if case .sshNeverReady = scenario {
                    throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "ssh: connect to host 10.0.0.2 port 22: Connection refused\n", command: [executable] + arguments)
                }
                let probe = arguments.last?.contains("__SAND_HEALTHCHECK_EXIT_CODE__") == true
                return ProcessResult(stdout: probe ? "__SAND_HEALTHCHECK_EXIT_CODE__:0\n" : "", stderr: "", exitCode: 0)
            }
            switch arguments.first {
            case "list":
                // The VM goes once SSH has answered, so the check's first look finds it gone and the run fails on the
                // health check.
                let gone = isHealthCheckScenario && sshCalls > 0
                return ProcessResult(stdout: gone ? "[]" : #"[{"Name":"slot","Running":true}]"#, stderr: "", exitCode: 0)
            case "ip":
                if case .vmExitsBeforeIP = scenario {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                }
                return ProcessResult(stdout: "10.0.0.2\n", stderr: "", exitCode: 0)
            case "clone":
                lock.withLock { _clones += 1 }
            case "delete":
                lock.withLock { _deletes += 1 }
            default:
                break
            }
            return ProcessResult(stdout: "", stderr: "", exitCode: 0)
        }

        func start(executable: String, arguments: [String]) throws -> ProcessHandle {
            let finishesNow: Bool
            if executable == "ssh" {
                if case .succeeds = scenario {
                    finishesNow = true
                } else {
                    finishesNow = false
                }
            } else if case .vmExitsBeforeIP = scenario {
                finishesNow = true
            } else {
                finishesNow = false
            }
            return ProcessHandle(
                waitAsync: {
                    if !finishesNow {
                        try await Task.sleep(nanoseconds: 60_000_000_000)
                    }
                    return ProcessResult(stdout: "", stderr: "", exitCode: 0)
                },
                terminate: {}
            )
        }

        private var isHealthCheckScenario: Bool {
            if case .healthCheckFails = scenario { return true }
            return false
        }
    }

    private func makeRunner(_ fake: VMFake, stopAfter: Int?, connectMaxRetries: Int? = 1) -> Runner {
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: fake, logger: logger)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil, mounts: [], run: .default, diskSizeGb: nil,
            ssh: .init(user: "admin", password: "admin", port: 22, connectMaxRetries: connectMaxRetries)
        )
        let config = Config.RunnerConfig(
            name: "slot", vm: vm,
            provisioner: .init(type: .script, script: .init(run: "true"), github: nil),
            preRun: nil, postRun: nil, stopAfter: stopAfter,
            healthCheck: .init(command: "true", interval: 1, delay: 0)
        )
        let ending = firstFailureParking("slot", stopAfter: stopAfter)
        return Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(), config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil,
            budget: config.stopAfter.map { RunBudget(limit: $0) },
            parking: ending.parking, parkEndsRun: ending.parkEndsRun
        )
    }

    @Test func sshNeverReadyFailsTheRunAndCleansUp() async {
        let fake = VMFake(.sshNeverReady)
        #expect(await firstFailure(makeRunner(fake, stopAfter: 1)) == "boot: \(OnDemandRunnerError.sshNotReady)")
        #expect(fake.deletes >= 2, "leftover delete plus cleanup")
    }

    @Test func vmExitingBeforeItHasAnIPFailsTheRunAndCleansUp() async {
        let fake = VMFake(.vmExitsBeforeIP)
        #expect(await firstFailure(makeRunner(fake, stopAfter: 1)) == "boot: \(OnDemandRunnerError.ipNotReady)")
        #expect(fake.deletes >= 2)
    }

    @Test func failedHealthCheckFailsTheRunAndCleansUp() async {
        let fake = VMFake(.healthCheckFails)
        #expect(await firstFailure(makeRunner(fake, stopAfter: 1))?.hasPrefix("health check: ") == true)
        #expect(fake.deletes >= 2)
    }

    @Test func completedRunsStillExitNormally() async throws {
        let fake = VMFake(.succeeds)
        try await makeRunner(fake, stopAfter: 2).run()
        #expect(fake.clones == 2)
    }

    @Test func cancellingAnEarlyEndingRunnerReportsCancellationNotAFailedRun() async throws {
        let fake = VMFake(.sshNeverReady)
        let task = Task { try await makeRunner(fake, stopAfter: 3, connectMaxRetries: 1_000_000).run() }
        try await waitUntil("an ssh attempt") { fake.sshCalls >= 1 }
        task.cancel()
        do {
            try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }

    @Test func endlessRunnerKeepsRetryingAfterAnEarlyEnd() async throws {
        let fake = VMFake(.vmExitsBeforeIP)
        let task = Task { try await makeRunner(fake, stopAfter: nil).run() }
        try await waitUntil("a second clone", every: .milliseconds(10)) { fake.clones >= 2 }
        task.cancel()
        do {
            try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
        }
    }
}
