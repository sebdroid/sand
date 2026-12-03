import Foundation
import Testing
@testable import sand

private actor Gate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters = []
        if released {
            return
        }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered {
            return
        }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters = []
    }
}

private final class FakeTart: ProcessRunning, @unchecked Sendable {
    let deleteGate: Gate?
    let stopGate: Gate?
    private let lock = NSLock()
    private var _clones = 0
    private var _deleted: [String] = []
    var clones: Int { lock.withLock { _clones } }
    var deleted: [String] { lock.withLock { _deleted } }

    init(deleteGate: Gate? = nil, stopGate: Gate? = nil) {
        self.deleteGate = deleteGate
        self.stopGate = stopGate
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        switch arguments.first {
        case "list":
            return ProcessResult(stdout: "[]", stderr: "", exitCode: 0)
        case "stop":
            await stopGate?.pass()
        case "delete":
            if let deleteGate {
                await deleteGate.pass()
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "does not exist", command: ["tart"] + arguments)
            }
            lock.withLock { _deleted.append(arguments[1]) }
        case "clone":
            lock.withLock { _clones += 1 }
        default:
            break
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

private let quietLogger = Logger(label: "shutdown.test", minimumLevel: .critical)

private func makeCoordinator(_ fake: FakeTart) -> VMShutdownCoordinator {
    let tart = Tart(processRunner: fake, logger: quietLogger)
    return VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger)
}

@Suite struct ShutdownTests {
    @Test func noCloneAfterCancellation() async {
        let gate = Gate()
        let fake = FakeTart(deleteGate: gate)
        let tart = Tart(processRunner: fake, logger: quietLogger)
        let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard)
        let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        let runner = Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(), config: config, shutdownCoordinator: makeCoordinator(fake),
            control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil
        )
        let task = Task { try await runner.run() }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(fake.clones == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func signalShutdownCancelsSlotsAndSweepsLateVM() async {
        let fake = FakeTart()
        let coordinator = makeCoordinator(fake)
        let work = Task<Void, Error> {
            try? await Task.sleep(for: .seconds(600))
            await coordinator.activate(name: "late")
            throw CancellationError()
        }
        await Run.stopRunners(work, controls: [RunnerControl()], coordinators: [coordinator])
        #expect(work.isCancelled)
        #expect(fake.deleted == ["late"])
    }
}
