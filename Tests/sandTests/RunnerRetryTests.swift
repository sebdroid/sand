import Foundation
import Testing
@testable import sand

private final class FailingCloneRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _clones = 0
    private var _deletes = 0
    var clones: Int { lock.withLock { _clones } }
    var deletes: Int { lock.withLock { _deletes } }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        switch arguments.first {
        case "list":
            return ProcessResult(stdout: "[]", stderr: "", exitCode: 0)
        case "delete":
            lock.withLock { _deletes += 1 }
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "does not exist", command: ["tart"] + arguments)
        case "clone":
            lock.withLock { _clones += 1 }
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "boom", command: ["tart"] + arguments)
        default:
            return ProcessResult(stdout: "", stderr: "", exitCode: 0)
        }
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunnerRetryTests {
    @Test func endlessSlotRetriesThenStopsOnCancel() async throws {
        let fake = FailingCloneRunner()
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: fake, logger: logger)
        let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
        let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        let runner = Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(), config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil,
            restartBackoff: RestartBackoffPolicy(baseDelay: 0.01, maxDelay: 300, multiplier: 30_000),
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
        let task = Task { try await runner.run() }
        try await waitUntil("a second clone") { fake.clones >= 2 }
        let clones = fake.clones
        #expect(fake.deletes >= clones, "every clone is preceded by a leftover-VM delete")
        task.cancel()
        let started = ContinuousClock.now
        do {
            try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
        }
        #expect(ContinuousClock.now - started < .seconds(150), "the pending backoff of five minutes was cut short")
        #expect(fake.clones == clones, "no further clone after cancel")
    }

    // In testing, tart refused a disk smaller than the image's, and the boot was retried with backoff.
    @Test(arguments: [nil, 1] as [Int?])
    func aSizeTartRefusesIsOneConfigErrorAndTheWarmSlotWaitsWithoutRetrying(stopAfter: Int?) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let host = FakeVMHost(vmName: "slot", tracksClones: true)
        let sentence = "new disk size of 10 GB should be larger than the current disk size of 20 GB"
        host.failTart("set", times: 100, stderr: sentence)
        let runner = makeRunner(host: host, provisionerRun: "run-job", stopAfter: stopAfter, logLevel: .info, logSink: lines.sink, diskSizeGb: 10)

        let task = Task { try await runner.run() }
        try await waitUntil("the error") { lines.count("[error]") > 0 }

        #expect(lines.count("[error]") == 1)
        #expect(lines.count("[error] host.slot tart refuses vm.diskSizeGb: \"\(sentence)\"; slot boots no VM until the config is reloaded or sand restarts") == 1)
        #expect(lines.count("restart scheduled") == 0)
        #expect(host.callCount("tart clone") == 1)
        #expect(host.callCount("tart set") == 1)
        #expect(!host.isListed("slot"))
        task.cancel()
        let error = await #expect(throws: (any Error).self) { try await task.value }
        #expect(stopAfter == nil ? error is CancellationError : error is BoundedRunParked)
        #expect(host.callCount("tart clone") == 1)
    }

    @Test func aWarmCloneWhoseConfigFailsIsDeletedWithoutAStop() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "slot", tracksClones: true, log: log)
        host.failTart("set", times: 1)
        let runner = makeRunner(host: host, provisionerRun: "run-job", stopAfter: 1, diskSizeGb: 30)

        #expect(await firstFailure(runner) == "clone: exit 1: tart set failed")
        #expect(log.entries.filter { $0 != "tart list" } == ["tart delete slot", "tart clone slot", "tart set slot", "tart delete slot"])
    }

    @Test func aWarmVMThatBootedIsStoppedBeforeItIsDeleted() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "slot", tracksClones: true, log: log)
        let runner = makeRunner(host: host, provisionerRun: "run-job", stopAfter: 1, diskSizeGb: 30)

        try await runner.run()

        let teardown = log.entries.drop { $0 != "tart run slot" }.filter { $0.hasPrefix("tart stop") || $0.hasPrefix("tart delete") }
        #expect(teardown == ["tart stop slot", "tart delete slot"])
    }
}
