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
    let cloneGate: Gate?
    private let lock = NSLock()
    private var _clones = 0
    private var _boots = 0
    private var _deleted: [String] = []
    var clones: Int { lock.withLock { _clones } }
    var boots: Int { lock.withLock { _boots } }
    var deleted: [String] { lock.withLock { _deleted } }

    init(deleteGate: Gate? = nil, stopGate: Gate? = nil, cloneGate: Gate? = nil) {
        self.deleteGate = deleteGate
        self.stopGate = stopGate
        self.cloneGate = cloneGate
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
            await cloneGate?.pass()
            lock.withLock { _clones += 1 }
        default:
            break
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        lock.withLock { _boots += 1 }
        return ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

/// Models `tart run` taking its lock between sand's `tart stop` and `tart delete`: tart only sees the VM as running once the lock is held.
private final class BootRaceTart: ProcessRunning, @unchecked Sendable {
    private enum State { case starting, running, stopped, deleted }

    private let stopTakesEffect: Bool
    private let lock = NSLock()
    private var state = State.starting
    private var _stops = 0
    private var _deleted: [String] = []
    var stops: Int { lock.withLock { _stops } }
    var deleted: [String] { lock.withLock { _deleted } }

    init(stopTakesEffect: Bool = true) {
        self.stopTakesEffect = stopTakesEffect
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        let command = ["tart"] + arguments
        switch arguments.first {
        case "list":
            let output: String = lock.withLock {
                switch state {
                case .deleted: "[]"
                case .running: #"[{"Name":"vm","Running":true}]"#
                case .starting, .stopped: #"[{"Name":"vm","Running":false}]"#
                }
            }
            return ProcessResult(stdout: output, stderr: "", exitCode: 0)
        case "stop":
            let wasRunning: Bool = lock.withLock {
                _stops += 1
                let wasRunning = state == .running
                if state == .starting {
                    state = .running
                } else if wasRunning, stopTakesEffect {
                    state = .stopped
                }
                return wasRunning
            }
            if !wasRunning {
                throw ProcessRunnerError.failed(exitCode: 2, stdout: "", stderr: #"VM "vm" is not running"#, command: command)
            }
        case "delete":
            let deleted: Bool = lock.withLock {
                guard state != .running else {
                    return false
                }
                state = .deleted
                _deleted.append(arguments[1])
                return true
            }
            if !deleted {
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: #"VM "vm" is running"#, command: command)
            }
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

private func makeCoordinator(_ fake: some ProcessRunning) -> VMShutdownCoordinator {
    let tart = Tart(processRunner: fake, logger: quietLogger)
    return VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger)
}

private func makeSlot(_ fake: FakeTart) -> Runner {
    let tart = Tart(processRunner: fake, logger: quietLogger)
    let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard)
    let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
    return Runner(
        tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(), config: config, shutdownCoordinator: makeCoordinator(fake),
        control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil
    )
}

@Suite struct ShutdownTests {
    @Test func noCloneAfterCancellation() async {
        let gate = Gate()
        let fake = FakeTart(deleteGate: gate)
        let runner = makeSlot(fake)
        let task = Task { try await runner.run() }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(fake.clones == 0)
    }

    @Test func noBootAfterCancellation() async {
        let gate = Gate()
        let fake = FakeTart(cloneGate: gate)
        let runner = makeSlot(fake)
        let task = Task { try await runner.run() }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(fake.boots == 0)
        // The leftover delete before cloning, then the cleanup of the clone that never booted.
        #expect(fake.deleted == ["slot", "slot"])
    }

    @Test(.timeLimit(.minutes(1)))
    func signalShutdownDeletesVMThatStartsDuringDestroy() async {
        let fake = BootRaceTart()
        let coordinator = makeCoordinator(fake)
        await coordinator.activate(name: "vm")
        await Run.stopRunners(Task {}, controls: [], coordinators: [coordinator])
        #expect(fake.deleted == ["vm"])
    }

    @Test(.timeLimit(.minutes(1)))
    func cleanupRetriesARunningVMOnlyOnce() async {
        let fake = BootRaceTart(stopTakesEffect: false)
        let coordinator = makeCoordinator(fake)
        await coordinator.activate(name: "vm")
        await coordinator.cleanup(reason: "signal shutdown")
        #expect(fake.stops == 2)
        #expect(fake.deleted.isEmpty)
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
