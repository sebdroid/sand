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

@Suite struct SignalHandlerExitTests {
    @Test func exitsWith128PlusSignalAfterShutdown() async {
        let result = await #expect(processExitsWith: .exitCode(130), observing: [\.standardOutputContent]) {
            let handler = SignalHandler(signals: [SIGINT], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {
                print("shutdown finished")
            }
            kill(getpid(), SIGINT)
            try await Task.sleep(for: .seconds(10))
            withExtendedLifetime(handler) {}
        }
        let output = result.map { String(decoding: $0.standardOutputContent, as: UTF8.self) } ?? ""
        #expect(output.contains("shutdown finished"))
    }

    @Test func watchdogBoundsHungShutdown() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 0.5) {
                try? await Task.sleep(for: .seconds(60))
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    @Test func secondSignalExitsImmediately() async {
        await #expect(processExitsWith: .exitCode(130)) {
            let handler = SignalHandler(signals: [SIGTERM, SIGINT], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {
                try? await Task.sleep(for: .seconds(60))
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .milliseconds(200))
            kill(getpid(), SIGINT)
            try await Task.sleep(for: .seconds(30))
            withExtendedLifetime(handler) {}
        }
    }

    // Guards the SIG_IGN disposition: tart and ssh children must still die on the SIGTERM a cancelled wait sends.
    @Test func childrenDoNotInheritIgnoredSignals() async {
        await #expect(processExitsWith: .success) {
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {}
            let result = try? await SystemProcessRunner().run(executable: "sh", arguments: ["-c", "kill -TERM $$; exit 0"], wait: true)
            withExtendedLifetime(handler) {}
            exit(result == nil ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }
}

private actor DeregistrationProbe {
    private(set) var deletedAtAttempt: [Bool] = []
    private(set) var maxInFlight = 0
    private var inFlight = 0

    func begin() {
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
    }

    func end(deleted: Bool) {
        inFlight -= 1
        deletedAtAttempt.append(deleted)
    }
}

@Suite struct EarlyDeregistrationTests {
    @Test func deregisterDoesNotWaitForVMDestroy() async {
        let gate = Gate()
        let fake = FakeTart(stopGate: gate)
        let coordinator = makeCoordinator(fake)
        let probe = DeregistrationProbe()
        await coordinator.activate(name: "vm")
        await coordinator.setDeregistration {
            await probe.begin()
            await probe.end(deleted: fake.deleted.contains("vm"))
        }
        let cleanup = Task { await coordinator.cleanup(reason: "signal shutdown") }
        await gate.waitUntilEntered()
        await coordinator.deregister()
        #expect(await probe.deletedAtAttempt == [false])
        await gate.release()
        await cleanup.value
        #expect(await probe.deletedAtAttempt == [false, true])
    }

    @Test func deregisterAttemptsDoNotOverlap() async {
        let coordinator = makeCoordinator(FakeTart())
        let probe = DeregistrationProbe()
        await coordinator.activate(name: "vm")
        await coordinator.setDeregistration {
            await probe.begin()
            try? await Task.sleep(for: .milliseconds(20))
            await probe.end(deleted: false)
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask { await coordinator.deregister() }
            }
        }
        #expect(await probe.deletedAtAttempt.count == 3)
        #expect(await probe.maxInFlight == 1)
    }

    @Test func cleanupDoesNotForgetVMActivatedWhileItWaited() async {
        let gate = Gate()
        let fake = FakeTart(stopGate: gate)
        let coordinator = makeCoordinator(fake)
        await coordinator.activate(name: "vm")
        let first = Task { await coordinator.cleanup(reason: "signal shutdown") }
        await gate.waitUntilEntered()
        await coordinator.activate(name: "vm")
        await gate.release()
        await first.value
        await coordinator.cleanup(reason: "signal shutdown")
        #expect(fake.deleted == ["vm", "vm"])
    }

    @Test(.timeLimit(.minutes(1)))
    func signalShutdownDeregistersBeforeVMIsDestroyed() async throws {
        let gate = Gate()
        let fake = FakeTart(stopGate: gate)
        let coordinator = makeCoordinator(fake)
        let probe = DeregistrationProbe()
        await coordinator.activate(name: "vm")
        await coordinator.setDeregistration {
            await probe.begin()
            await probe.end(deleted: fake.deleted.contains("vm"))
        }
        let work = Task<Void, Error> {}
        let shutdown = Task { await Run.stopRunners(work, controls: [], coordinators: [coordinator]) }
        await gate.waitUntilEntered()
        for _ in 0..<200 where await probe.deletedAtAttempt.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        await gate.release()
        await shutdown.value
        #expect(await probe.deletedAtAttempt == [false, true])
    }
}
