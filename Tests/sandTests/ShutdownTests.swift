import Foundation
import Synchronization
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
    let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
    let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
    return Runner(
        tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(), config: config, shutdownCoordinator: makeCoordinator(fake),
        control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil, budget: config.stopAfter.map { RunBudget(limit: $0) }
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

    @Test(.timeLimit(.minutes(5)))
    func signalShutdownDeletesVMThatStartsDuringDestroy() async {
        let fake = BootRaceTart()
        let coordinator = makeCoordinator(fake)
        await coordinator.activate(name: "vm")
        await Run.stopRunners(Task {}, slots: [WarmSlot(control: RunnerControl(), coordinator: coordinator)])
        #expect(fake.deleted == ["vm"])
    }

    @Test(.timeLimit(.minutes(5)))
    func cleanupRetriesARunningVMOnlyOnce() async {
        let fake = BootRaceTart(stopTakesEffect: false)
        let coordinator = makeCoordinator(fake)
        await coordinator.activate(name: "vm")
        await coordinator.cleanup(reason: "signal shutdown")
        #expect(fake.stops == 2)
        #expect(fake.deleted.isEmpty)
    }

    @Test(.timeLimit(.minutes(5)))
    func signalShutdownCancelsSlotsAndSweepsLateVM() async {
        let fake = FakeTart()
        let coordinator = makeCoordinator(fake)
        let work = Task<Void, Error> {
            try? await Task.sleep(for: .seconds(600))
            await coordinator.activate(name: "late")
            throw CancellationError()
        }
        await Run.stopRunners(work, slots: [WarmSlot(control: RunnerControl(), coordinator: coordinator)])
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

    @Test(.timeLimit(.minutes(5)))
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
        let shutdown = Task { await Run.stopRunners(work, slots: [WarmSlot(control: RunnerControl(), coordinator: coordinator)]) }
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
    var onDelete: @Sendable () -> Void = {}

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if request.httpMethod == "DELETE" {
            onDelete()
        }
        guard let url = request.url, request.httpMethod == "GET", url.path == "/orgs/org/actions/runners",
              let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value else {
            return try await base.data(for: request)
        }
        let body = #"{"total_count":1,"runners":[{"id":42,"name":"\#(name)"}]}"#
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5))) struct ShutdownDeregistrationTests {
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
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in listener.handle() }
        let tart = Tart(processRunner: host, logger: quietLogger)
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger)
        let control = RunnerControl()
        let config = Config.RunnerConfig(
            name: "slot",
            vm: Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], runnerCache: .copy, runnerCacheFolder: cache.path, run: .default, diskSizeGb: nil, ssh: .standard),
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
            sshWaitInterval: 0.001,
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
        let work = Task<Void, Error> { try await runner.run() }
        try await waitUntil("run.sh") { host.callCount(GitHubProvisioner.jitConfigVariable) > 0 }
        #expect(host.callCount(GitHubProvisioner.jitConfigVariable) == 1)

        await Run.stopRunners(work, slots: [WarmSlot(control: control, coordinator: coordinator)])

        #expect(lines.count("deregistered runner slot-") == 1)
        #expect(!host.isListed("slot"))
    }
}

private let jobEndedLine = "2026-01-01 10:00:00Z: Job build completed with result: Canceled"

/// One warm GitHub slot over fakes: its run.sh is a FakeListener the test drives, and every Tart and listener event
/// goes to one log.
private struct BusySlot {
    let host: FakeVMHost
    let listener: FakeListener
    let control: RunnerControl
    let coordinator: VMShutdownCoordinator
    let runner: Runner

    var slot: WarmSlot {
        WarmSlot(control: control, coordinator: coordinator)
    }

    /// With `stopWaitsForDeregistration`, tart stop logs whether the runner was deregistered before it, giving the
    /// deregistration a few seconds to arrive. With `records`, the slot keeps its warm records there.
    init(_ name: String, log: EventLog, lines: LogLines, stopWaitsForDeregistration: Bool = false, records: URL? = nil) throws {
        let directory = TemporaryFolders.path("stop-\(name)")
        let cache = try verifiedRunnerCache(in: directory)
        let session = StaleRunnerList()
        session.base.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.base.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.base.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.base.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        session.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 204)
        host = FakeVMHost(vmName: name, tracksClones: true, log: log)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        let listener = FakeListener(log: log)
        self.listener = listener
        session.onDelete = { log.append("DELETE \(name) while the session \(listener.ended ? "ended" : "ran")") }
        host.onStart(GitHubProvisioner.jitConfigVariable, withLines: { _, lines in listener.handle(lines) })
        host.onTart("stop") { [listener] arguments in
            let timeout = arguments.firstIndex(of: "--timeout").map { arguments[$0 + 1] } ?? "none"
            if stopWaitsForDeregistration {
                let deregistered = (try? await eventually { log.count("DELETE \(name)") > 0 }) ?? false
                log.append("tart stop \(name) deregistered first: \(deregistered)")
            }
            log.append("tart stop \(arguments.dropFirst().first ?? "") after the session \(listener.ended ? "ended" : "still ran") with timeout \(timeout)")
        }
        let tart = Tart(processRunner: host, logger: quietLogger)
        let hostLogger = Logger(label: "host.\(name)", minimumLevel: .info, sink: lines.sink)
        coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger)
        control = RunnerControl(vm: name, logger: hostLogger)
        let config = Config.RunnerConfig(
            name: name,
            vm: Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], runnerCache: .copy, runnerCacheFolder: cache.path, run: .default, diskSizeGb: nil, ssh: .standard),
            provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: name, extraLabels: nil)),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        let github = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom)
        var leftovers: WarmLeftovers?
        if let records {
            leftovers = WarmLeftovers(
                vm: name,
                lock: WarmVMLock(directory: records, vm: name),
                directory: records,
                registrations: WarmRecordRegistrations(own: WarmRegistrations(service: github), others: nil, apps: []),
                tart: tart,
                coordinator: coordinator,
                slots: nil,
                runningVMs: RunningVMs(),
                logger: hostLogger
            )
        }
        runner = Runner(
            tart: tart,
            github: github,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: coordinator,
            control: control,
            vmName: name,
            logLabel: name,
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            leftovers: leftovers,
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
    }

    /// Starts the slot and waits until its run.sh has printed Running job.
    func startBusy(job: Bool = true) async throws -> Task<Void, Error> {
        let runner = runner
        let work = Task<Void, Error> { try await runner.run() }
        try await waitForRunSh(job: job)
        return work
    }

    func waitForRunSh(job: Bool = true) async throws {
        try await waitUntil("run.sh on \(host.vmName)") { host.callCount(GitHubProvisioner.jitConfigVariable) == 1 }
        if job {
            listener.print("2026-01-01 09:59:00Z: Running job: build")
            try await waitUntil("the job on \(host.vmName)") { await control.sessionHoldsJob }
        }
    }

    /// The runner answers the tell as GitHub's does: it ends the job, prints its line and exits 0.
    func reportsWhenTold(_ log: EventLog, before: @escaping @Sendable () async -> Void = {}) {
        let (listener, name) = (listener, host.vmName)
        host.onExec(RunnerControl.tellCommand) { _ in
            log.append("pkill \(name)")
            await before()
            listener.print(jobEndedLine)
            listener.end(exitCode: 0)
            return succeeded()
        }
    }
}

/// How many tells have come; each waits until all have.
private final class TellBarrier: Sendable {
    private let state = Mutex((arrived: 0, expected: 0))

    init(expecting expected: Int) {
        state.withLock { $0.expected = expected }
    }

    var arrived: Int {
        state.withLock { $0.arrived }
    }

    func arrive() async {
        let expected = state.withLock { state -> Int in
            state.arrived += 1
            return state.expected
        }
        while arrived < expected, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5))) struct StopTellsTheRunnerTests {
    @Test func aStopNowTellsABusyWarmRunnerAndStopsItsVMOnlyOnceTheRunnerReported() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let busy = try BusySlot("slot", log: log, lines: lines, stopWaitsForDeregistration: true)
        // An early deregistration would reach GitHub while the runner still holds the job. Few looks, so that a busy
        // test run cannot stretch the wait past the tell's own limit.
        busy.reportsWhenTold(log) {
            _ = try? await eventually(within: .milliseconds(500), every: .milliseconds(50)) { log.count("DELETE slot") > 0 }
        }
        let work = try await busy.startBusy()

        let cutOff = await Run.stopRunners(work, slots: [busy.slot], logger: Logger(label: "sand.shutdown", minimumLevel: .info, sink: lines.sink))

        let tell = try #require(log.first("pkill slot"), "\(log.entries)")
        let stop = try #require(log.first("tart stop slot after"), "\(log.entries)")
        #expect(tell < stop)
        #expect(log.entries.filter { $0.hasPrefix("tart stop slot after") }.allSatisfy { $0.contains("the session ended") }, "\(log.entries)")
        #expect(log.count("DELETE slot while the session ran") == 0, "\(log.entries)")
        #expect(log.count("tart stop slot deregistered first: true") >= 1, "\(log.entries)")
        #expect(log.count("tart stop slot deregistered first: false") == 0, "\(log.entries)")
        #expect(!busy.host.isListed("slot"))
        #expect(cutOff)
        #expect(lines.count("stop now: telling the runners of slot to stop their jobs first; one more signal exits at once and leaves the VMs running") == 1)
        #expect(lines.count("the runner on slot finished cancelling its job and exited after") == 1)
        #expect(lines.count("runner session ended after the work was cancelled") == 1)
        #expect(lines.count("restarting VM") == 0)
        #expect(lines.count("deregistered runner slot-") >= 1)
    }

    // The live deregistration goes through the stop rule: tell, report, then one DELETE, and the record goes with it.
    @Test func aToldRunnerIsDeletedOnceByTheStopRuleAndItsWarmRecordIsRemoved() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let records = TemporaryFolders.path("stop-records")
        let busy = try BusySlot("slot", log: log, lines: lines, records: records)
        busy.reportsWhenTold(log)
        let work = try await busy.startBusy()
        let written = WarmRecords.scan(directory: records).found.map(\.record)
        #expect(written.map(\.runnerId) == [42], "\(written)")

        let cutOff = await Run.stopRunners(work, slots: [busy.slot])

        #expect(cutOff)
        let tell = try #require(log.first("pkill slot"), "\(log.entries)")
        let delete = try #require(log.first("DELETE slot"), "\(log.entries)")
        #expect(tell < delete)
        #expect(log.count("DELETE slot while the session ran") == 0, "\(log.entries)")
        #expect(log.count("DELETE slot") == 1, "\(log.entries)")
        #expect(lines.count("deregistered runner slot-") == 1)
        #expect(WarmRecords.scan(directory: records).found.isEmpty)
        #expect(!busy.host.isListed("slot"))
    }

    @Test func anIdleWarmRunnerIsNotToldAndItsSessionIsCut() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let idle = try BusySlot("slot", log: log, lines: lines)
        idle.reportsWhenTold(log)
        let work = try await idle.startBusy(job: false)

        let cutOff = await Run.stopRunners(work, slots: [idle.slot], logger: Logger(label: "sand.shutdown", minimumLevel: .info, sink: lines.sink))

        #expect(idle.host.callCount(RunnerControl.tellCommand) == 0)
        #expect(log.count("run.sh terminated") >= 1)
        #expect(!idle.host.isListed("slot"))
        #expect(lines.count("stop now:") == 0)
        #expect(!cutOff)
        // The limit counts down from the stop's start on the real clock, so a loaded run takes a second or more off the
        // usual 30. A stop that had first waited for the runner's report would be left at most the 10 of its window.
        let timeouts = log.entries.filter { $0.hasPrefix("tart stop slot after") }.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
        #expect(!timeouts.isEmpty && timeouts.allSatisfy { (20...VMDestroyer.stopLimit).contains($0) }, "\(log.entries)")
    }

    @Test func twoBusySlotsAreToldAtTheSameMoment() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let barrier = TellBarrier(expecting: 2)
        let first = try BusySlot("first", log: log, lines: lines)
        let second = try BusySlot("second", log: log, lines: lines)
        first.reportsWhenTold(log) { await barrier.arrive() }
        second.reportsWhenTold(log) { await barrier.arrive() }
        let runners = [first.runner, second.runner]
        let work = Task<Void, Error> {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for runner in runners {
                    group.addTask { try await runner.run() }
                }
                try await group.waitForAll()
            }
        }
        try await first.waitForRunSh()
        try await second.waitForRunSh()

        await Run.stopRunners(work, slots: [first.slot, second.slot], reportLimit: .seconds(5))

        #expect(barrier.arrived == 2)
        #expect(lines.count("finished cancelling its job") == 2)
    }

    @Test func aWarmRunnerThatNeverReportsIsCutAtTheLimitAndItsVMStops() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let busy = try BusySlot("slot", log: log, lines: lines)
        busy.host.onExec(RunnerControl.tellCommand) { _ in succeeded() }
        let work = try await busy.startBusy()

        await Run.stopRunners(work, slots: [busy.slot], reportLimit: .milliseconds(300))

        #expect(busy.listener.terminated)
        #expect(!busy.host.isListed("slot"))
        #expect(lines.count("the runner on slot did not exit within ") == 1)
        // The VM gets what is left of the window after the report deadline, so delete and deregistration still fit.
        let timeouts = log.entries.filter { $0.hasPrefix("tart stop slot after") }.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }
        #expect(!timeouts.isEmpty && timeouts.allSatisfy { (VMDestroyer.shortestStopLimit...10).contains($0) }, "\(log.entries)")
        #expect(lines.count("deregistered runner slot-") >= 1)
        #expect(try #require(log.first("tart stop slot after")) < #require(log.first("DELETE slot")), "\(log.entries)")
    }

    @Test func aStopWithoutJobsOrOtherCommandsCutsNothingOff() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let log = EventLog()
        let idle = try BusySlot("slot", log: log, lines: lines)
        let work = try await idle.startBusy(job: false)
        let other = RunnerControl()
        await other.setProvisioningHandle(LongRunningCommand().handle())
        let script = WarmSlot(control: other, coordinator: idle.coordinator)

        #expect(await !Run.stopRunners(work, slots: [idle.slot]))
        #expect(await Run.stopRunners(Task {}, slots: [script]))
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5))) struct LeftoverShutdownTests {
    @Test func aSignalDuringALeftoverWaitDestroysTheVMAndRemovesTheRecordOnceItsRunnerIsDeleted() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)])

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.count("DELETE 42") == 2)
        #expect(!f.exists(url))
        #expect(f.count("tart clone") == 0)
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    // sand holds no session to the leftover's guest, so its runner cannot be told; its VM goes first and one DELETE follows.
    @Test func aStopNowWhileALeftoverIsKeptForItsJobCutsTheJobOffAndDeletesTheRunnerOnceItsVMIsGone() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()
        let asked = f.count("DELETE 42")

        let cutOff = await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)])

        #expect(cutOff)
        #expect(f.count("DELETE 42") == asked + 1)
        let delete = try f.index("tart delete slot")
        #expect(f.log.entries.lastIndex(of: "DELETE 42").map { $0 > delete } == true, "\(f.events)")
        #expect(f.host.callCount(RunnerControl.tellCommand) == 0)
        #expect(!f.host.isListed(WarmLeftoverFixture.vm) && !f.exists(url))
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    // The slot activates the leftover only after the stop's own cleanup ran, so the last sweep stops it.
    @Test func aBusyFirstAnswerThatComesAfterTheStopBeganStillStopsTheLeftoverAndCutsTheJobOff() async throws {
        let f = try WarmLeftoverFixture()
        let answer = Latch()
        f.registrations.holdDeletes { await answer.hold() }
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitFor("the first DELETE") { f.count("DELETE 42") == 1 }

        let stopping = Task { await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)]) }
        try await f.waitFor("the stop to cancel the work") { work.isCancelled }
        answer.open()
        let cutOff = await stopping.value

        #expect(cutOff)
        #expect(f.count("DELETE 42") == 2)
        let stop = try f.index("tart stop slot")
        #expect(f.log.entries.lastIndex(of: "DELETE 42").map { $0 > stop } == true, "\(f.events)")
        #expect(!f.host.isListed(WarmLeftoverFixture.vm) && !f.exists(url))
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aStopNowWhileARunningLeftoverWhoseAppTheConfigNoLongerNamesIsKeptCutsItsJobOffAndSendsNothing() async throws {
        let f = try WarmLeftoverFixture(apps: [])
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        let cutOff = await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)])

        #expect(cutOff)
        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.count("DELETE") == 0)
        #expect(f.exists(url))
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aQuitNamesALeftoverTheSlotKeepsForItsJobUntilItGoes() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        #expect(f.runningVMs.names == [WarmLeftoverFixture.vm])

        f.sleeps.release()
        try await f.waitFor("the next clone") { f.count("tart clone") == 1 }
        #expect(f.runningVMs.names.isEmpty)
        work.cancel()
        _ = await work.result
    }

    @Test(arguments: [true, false])
    func aStopsEarlyDeregistrationWaitsForTheVMOnlyWhileTheLeftoversRunnerMayHoldAJob(holdsJob: Bool) async throws {
        let f = try WarmLeftoverFixture()
        try await f.leftover()
        let deregistered = OnceFlag()
        await f.coordinator.activateLeftover(name: WarmLeftoverFixture.vm, holdsJob: { holdsJob }) { deregistered.set() }

        await f.coordinator.deregisterEarly()
        #expect(deregistered.isSet == !holdsJob)

        await f.coordinator.cleanup(reason: "signal shutdown")
        #expect(deregistered.isSet)
        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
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

    // The leftover's SSH folder went with the process that started it, and its destroy does not need it.
    @Test func aSignalDestroysALeftoverWhoseSSHFolderIsMissing() async throws {
        let f = try WarmLeftoverFixture()
        try await f.leftover()
        let store = SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: getpid())
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: f.tart, logger: quietLogger, sshFiles: store), logger: quietLogger)
        let deregistered = OnceFlag()
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: WarmLeftoverFixture.vm).path))

        await coordinator.activateLeftover(name: WarmLeftoverFixture.vm) { deregistered.set() }
        await coordinator.cleanup(reason: "signal shutdown")

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(deregistered.isSet)
    }

    @Test func aSignalWhileGitHubStillCallsTheRunnerBusyKeepsTheRecordForTheNextStart() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover()
        let url = try f.write(warmRecord())
        let work = f.start()
        try await f.waitForWait()

        await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)])

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.exists(url))
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}
