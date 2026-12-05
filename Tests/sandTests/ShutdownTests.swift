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

@Suite(.removesTemporaryFolders) struct ShutdownTests {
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

@Suite(.removesTemporaryFolders) struct SignalHandlerExitTests {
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
            let (shutdownStarted, started) = AsyncStream.makeStream(of: Void.self)
            let handler = SignalHandler(signals: [SIGTERM, SIGINT], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {
                started.yield()
                try? await Task.sleep(for: .seconds(60))
            }
            kill(getpid(), SIGTERM)
            for await _ in shutdownStarted {
                break
            }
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

@Suite(.removesTemporaryFolders) struct EarlyDeregistrationTests {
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
        try await waitUntil("the first deregistration") { await !probe.deletedAtAttempt.isEmpty }
        await gate.release()
        await shutdown.value
        #expect(await probe.deletedAtAttempt == [false, true])
    }
}

/// GitHub's runner list by name keeps showing the runner after its DELETE, as a lookup soon after can.
private final class StaleRunnerList: URLSessionProtocol, @unchecked Sendable {
    let base = FakeGitHubSession()

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, request.httpMethod == "GET", url.path == "/orgs/org/actions/runners",
              let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value else {
            return try await base.data(for: request)
        }
        let body = #"{"total_count":1,"runners":[{"id":42,"name":"\#(name)"}]}"#
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1))) struct ShutdownDeregistrationTests {
    // In testing, sand logged `deregistered runner` twice at shutdown for one runner.
    @Test func aRegisteredWarmRunnerIsDeregisteredOnceAtShutdown() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let directory = TemporaryFolders.path("shutdown")
        let cache = try verifiedRunnerCache(in: directory)
        let session = StaleRunnerList()
        session.base.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.base.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.base.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.base.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        session.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 204)
        let host = FakeVMHost(vmName: "slot", tracksClones: true)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        let listener = LongRunningCommand()
        host.onStart("--jitconfig") { _ in listener.handle() }
        let tart = Tart(processRunner: host, logger: quietLogger)
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger)
        let control = RunnerControl()
        let config = Config.RunnerConfig(
            name: "slot",
            vm: Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], cache: Config.Cache(hostPath: cache.path, name: nil), run: .default, diskSizeGb: nil, ssh: .standard),
            provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil)),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        let runner = Runner(
            tart: tart,
            github: GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom),
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: coordinator,
            control: control,
            vmName: "slot",
            logLabel: "slot",
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001
        )
        let work = Task<Void, Error> { try await runner.run() }
        try await waitUntil("run.sh") { host.callCount("--jitconfig") > 0 }
        #expect(host.callCount("--jitconfig") == 1)

        await Run.stopRunners(work, controls: [control], coordinators: [coordinator])

        #expect(lines.count("deregistered runner slot-") == 1)
        #expect(!host.isListed("slot"))
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1))) struct LeftoverShutdownTests {
    @Test func aSignalDuringALeftoverWaitDestroysTheVMAndRemovesTheRecordOnceItsRunnerIsDeleted() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        await Run.stopRunners(work, controls: [f.control], coordinators: [f.coordinator])

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.count("DELETE 42") == 2)
        #expect(!f.exists(url))
        #expect(f.count("tart clone") == 0)
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aLeftoverFoundAfterARestartBeganIsLeftToTheRestartedSand() async throws {
        let f = try WarmLeftoverFixture()
        try await f.leftover()
        let called = OnceFlag()
        await f.coordinator.spareLeftovers()

        await f.coordinator.activateLeftover(name: WarmLeftoverFixture.vm) { called.set() }
        await f.coordinator.cleanup(reason: "signal shutdown")
        await f.coordinator.deregister()

        #expect(f.host.isRunning(WarmLeftoverFixture.vm))
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
        #expect(!called.isSet)
    }

    @Test func aSignalWhileGitHubStillCallsTheRunnerBusyKeepsTheRecordForTheNextStart() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        await Run.stopRunners(work, controls: [f.control], coordinators: [f.coordinator])

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.exists(url))
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}
