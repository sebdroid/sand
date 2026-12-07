import Foundation
import Synchronization
import Testing
@testable import sand

/// Sleeps that end only when the test lets them, each moving the manual clock on by its own length.
final class SleepGate: Sendable {
    private struct Sleeper {
        let id: UUID
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private let manual: ManualDemandClock?
    private let state = Mutex<(sleepers: [Sleeper], cancelled: Set<UUID>, durations: [Duration])>(([], [], []))

    init(manual: ManualDemandClock? = nil) {
        self.manual = manual
    }

    var waiting: Int {
        state.withLock { $0.sleepers.count }
    }

    var durations: [Duration] {
        state.withLock { $0.durations }
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let cancelled = state.withLock { state -> Bool in
                    if state.cancelled.contains(id) {
                        return true
                    }
                    state.sleepers.append(Sleeper(id: id, duration: duration, continuation: continuation))
                    state.durations.append(duration)
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return state.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Ends the oldest sleep.
    func release() {
        guard let sleeper = state.withLock({ $0.sleepers.isEmpty ? nil : $0.sleepers.removeFirst() }) else {
            return
        }
        manual?.advance(by: sleeper.duration)
        sleeper.continuation.resume()
    }
}

/// Answers the GitHub calls of a warm iteration: JIT or token registration, the runner lookup by name and the
/// deletes, each logged to the shared EventLog.
final class WarmAPI: URLSessionProtocol, @unchecked Sendable {
    let base: FakeGitHubSession
    private let log: EventLog
    private let lock = NSLock()
    private var beforeAnswers: [@Sendable (String) -> Void] = []
    private var namedIDs: [Int] = []
    private var jitConflict = false

    init(log: EventLog) {
        self.log = log
        base = FakeGitHubSession(log: log)
        base.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        base.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        base.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        base.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        base.answer("POST", "/orgs/org/actions/runners/registration-token", status: 201, body: #"{"token":"runner-token"}"#)
    }

    /// Runs before each request is answered, with its method and path.
    func before(_ hook: @escaping @Sendable (String) -> Void) {
        lock.withLock { beforeAnswers.append(hook) }
    }

    /// generate-jitconfig answers 409 from now on.
    func refuseJITNames() {
        lock.withLock { jitConflict = true }
    }

    /// A lookup by any name finds these IDs under that name.
    func findByName(_ ids: [Int]) {
        lock.withLock { namedIDs = ids }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.github.com")!
        let key = "\(request.httpMethod ?? "GET") \(url.path)"
        for hook in lock.withLock({ beforeAnswers }) {
            hook(key)
        }
        if key == "POST /orgs/org/actions/runners/generate-jitconfig", lock.withLock({ jitConflict }) {
            log.append(key)
            return (Data(#"{"message":"Already exists"}"#.utf8), HTTPURLResponse(url: url, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        if request.httpMethod == "GET", url.path == "/orgs/org/actions/runners",
           let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value {
            log.append("GET runners?name")
            let runners = lock.withLock { namedIDs }.map { #"{"id":\#($0),"name":"\#(name)"}"# }.joined(separator: ",")
            return (Data(#"{"total_count":1,"runners":[\#(runners)]}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
        return try await base.data(for: request)
    }
}

/// A warm slot named `slot` over fakes: a Tart host that tracks clones, run.sh sessions the test drives, played stop
/// rule answers for recorded runners, a GitHub API for the live iteration, a temporary state folder, a manual clock
/// and sleeps the test ends.
final class WarmLeftoverFixture: Sendable {
    enum Registration {
        case jit
        case token
        case script
    }

    static let vm = "slot"
    static let app = AppIdentity(apiURL: "https://api.github.com", app: .appId(1))

    let log = EventLog()
    let lines: LogLines
    let host: FakeVMHost
    let tart: Tart
    let registrations: FakeRegistrations
    let manual = ManualDemandClock()
    let sleeps: SleepGate
    let state: URL
    let directory: URL
    let api: WarmAPI
    let sessions: Sessions
    let coordinator: VMShutdownCoordinator
    let control = RunnerControl()
    let runningVMs = RunningVMs()
    let lock: WarmVMLock
    let leftovers: WarmLeftovers
    let drain: WarmDrainHandle
    let runner: Runner
    private let probeFails = OnceFlag()

    init(
        registration: Registration = .jit,
        stopAfter: Int? = 1,
        apps: Set<AppIdentity> = [WarmLeftoverFixture.app],
        calls: StateFileCalls = .system,
        slots: MacOSSlots? = nil,
        adopted: MacOSSlots.Holder? = nil,
        askSleeps: SleepGate? = nil,
        healthCheckDelay: TimeInterval = 3_600
    ) throws {
        lines = try LogLines()
        host = FakeVMHost(vmName: Self.vm, tracksClones: true, log: log)
        tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        registrations = FakeRegistrations(log: log)
        sleeps = SleepGate(manual: manual)
        sessions = Sessions(log: log)
        api = WarmAPI(log: log)
        let root = TemporaryFolders.path("warm-leftover")
        state = root.appendingPathComponent("state/sand")
        directory = WarmRecords.directory(stateDirectory: state)
        let cache = try verifiedRunnerCache(in: root)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        host.onExec("probe-health") { [probeFails] _ in
            if probeFails.isSet {
                throw sshFailure(exitCode: 255)
            }
            return succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n")
        }
        host.onStart("echo \"Runner configured") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        host.onStart(registration == .script ? "run-job" : "run.sh", withLines: { [sessions] _, lines in sessions.handle(lines) })
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let hostLogger = Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
        let provisioner: Config.Provisioner = registration == .script
            ? .init(type: .script, script: .init(run: "run-job"), github: nil)
            : .init(type: .github, script: nil, github: GitHubProvisionerConfig(
                appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil,
                registration: registration == .token ? .token : .jit
            ))
        let config = Config.RunnerConfig(
            name: Self.vm,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [],
                runnerCache: .copy, runnerCacheFolder: cache.path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: provisioner,
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 0.01, delay: healthCheckDelay)
        )
        coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: hostLogger)
        lock = WarmVMLock(directory: directory, vm: Self.vm)
        let gate = sleeps
        leftovers = WarmLeftovers(
            vm: Self.vm,
            lock: lock,
            directory: directory,
            registrations: WarmRecordRegistrations(own: nil, others: registrations, apps: apps),
            tart: tart,
            coordinator: coordinator,
            slots: slots,
            adopted: adopted,
            calls: calls,
            clock: manual.clock,
            runningVMs: runningVMs,
            sleep: { try await gate.sleep($0) },
            askSleep: { duration in
                if let askSleeps {
                    try await askSleeps.sleep(duration)
                } else {
                    try await Task.sleep(for: .seconds(3_600))
                }
            },
            logger: hostLogger
        )
        drain = WarmDrainHandle(label: Self.vm, control: control, registrations: nil, registrationScope: nil, leftovers: leftovers, clock: manual.clock, logger: hostLogger)
        runner = Runner(
            tart: tart,
            github: registration == .script ? nil : GitHubService(auth: MockAuth(), session: api, organization: "org", repository: nil, host: .dotCom),
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: coordinator,
            control: control,
            vmName: Self.vm,
            logLabel: Self.vm,
            logLevel: .debug,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            drain: drain,
            leftovers: leftovers,
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
    }

    func start() -> Task<Void, Error> {
        let runner = runner
        return Task { try await runner.run() }
    }

    /// A VM of the slot's name that an earlier sand left.
    func leftover(running: Bool = true) async throws {
        host.place(Self.vm, running: running)
    }

    func stopLeftover() {
        host.place(Self.vm, running: false)
    }

    /// From now on every health probe fails as a guest that does not answer, so the check fails after three.
    func failHealthProbes() {
        probeFails.set()
    }

    @discardableResult
    func write(_ record: OnDemandRecord) throws -> URL {
        try writeWarmRecord(record, in: directory)
    }

    var records: [OnDemandRecord] {
        WarmRecords.scan(directory: directory).found.map(\.record)
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func waitFor(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @Sendable () async -> Bool) async throws {
        if try await eventually(condition) {
            return
        }
        Issue.record("timed out waiting for \(what); events: \(events)", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    /// Waits until the slot sleeps between two rounds of its wait.
    func waitForWait(_ count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("the slot to wait", sourceLocation: sourceLocation) { self.sleeps.waiting >= count }
    }

    func waitForSession(_ number: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> FakeListener {
        try await waitFor("run.sh session \(number)", sourceLocation: sourceLocation) { self.sessions.count >= number }
        return sessions.session(number)
    }

    func index(_ event: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
        try #require(log.first(event), "no event \(event) in \(events)", sourceLocation: sourceLocation)
    }

    var events: [String] {
        log.entries.filter { $0 != "tart list" }
    }

    func count(_ event: String) -> Int {
        log.count(event)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmLeftoverTests {
    private typealias Fixture = WarmLeftoverFixture

    // MARK: At start

    @Test(arguments: [1, nil] as [Int?])
    func anIdleRecordedRunnerIsDeletedBeforeItsVMGoesThenTheSlotClonesAndTheFileIsGone(stopAfter: Int?) async throws {
        let f = try Fixture(stopAfter: stopAfter)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let task = f.start()
        let session = try await f.waitForSession(1)

        #expect(try f.index("DELETE 42") < f.index("tart stop slot"))
        #expect(try f.index("tart stop slot") < f.index("tart delete slot"))
        #expect(try f.index("tart delete slot") < f.index("tart clone slot"))
        #expect(!f.exists(url))
        #expect(f.lines.count("runner slot-0a1b2 of slot is recorded from an earlier sand; asking GitHub before its VM goes") == 1)
        #expect(f.lines.count("deleted runner slot-0a1b2 of slot") == 1)

        if stopAfter == nil {
            task.cancel()
            _ = await task.result
        } else {
            session.end(exitCode: 0)
            try await task.value
        }
    }

    @Test func aBusyRunnerKeepsItsVMAndTheSlotWaitsUntilGitHubLetsItGo() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("Runner slot-0a1b2 is currently running a job"), .busy("still"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let task = f.start()
        try await f.waitForWait()

        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0 && f.count("tart clone") == 0)
        #expect(f.host.isRunning(Fixture.vm))
        #expect(f.lines.count("[info] host.slot keeping VM slot while GitHub says runner slot-0a1b2 is busy: Runner slot-0a1b2 is currently running a job") == 1)
        #expect(f.records.first?.phase == "kept")

        f.sleeps.release()
        try await f.waitForWait(1)
        try await f.waitFor("the second DELETE") { f.count("DELETE 42") == 2 }
        #expect(f.count("tart stop") == 0 && f.count("tart clone") == 0)
        f.sleeps.release()
        let session = try await f.waitForSession(1)

        #expect(f.count("DELETE 42") == 3)
        #expect(try f.log.last("DELETE 42")! < f.index("tart stop slot"))
        #expect(try f.index("tart delete slot") < f.index("tart clone slot"))
        #expect(!f.exists(url))
        session.end(exitCode: 0)
        try await task.value
    }

    @Test func theWaitForALeftoverSaysEveryTenMinutesHowLongItHasWaited() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover()
        try f.write(warmRecord())
        let task = f.start()
        for _ in 0..<20 {
            try await f.waitForWait()
            f.sleeps.release()
        }
        try await f.waitForWait()

        #expect(f.lines.count("[info] host.slot keeping VM slot while GitHub says runner slot-0a1b2 is busy: running a job") == 1)
        #expect(f.lines.count("[debug] host.slot keeping VM slot while GitHub says runner slot-0a1b2 is busy: running a job") == 20)
        #expect(f.lines.count("[info] host.slot still waiting for runner slot-0a1b2 in VM slot (10m); GitHub last said it is busy: running a job") == 1)
        task.cancel()
        _ = await task.result
    }

    @Test func aBusyRunnerWhoseVMStopsLetsTheSlotBootAndIsDeletedLater() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover()
        let url = try f.write(warmRecord())
        let task = f.start()
        try await f.waitForWait()

        f.stopLeftover()
        f.sleeps.release()
        let session = try await f.waitForSession(1)

        #expect(try f.index("tart delete slot") < f.index("tart clone slot"))
        #expect(try WarmRecords.read(url).phase == "vmGone")

        f.registrations.onDelete(.deleted)
        await f.leftovers.askVMGone()
        #expect(f.exists(url))
        f.manual.advance(by: .seconds(30))
        await f.leftovers.askVMGone()
        #expect(!f.exists(url))
        session.end(exitCode: 0)
        try await task.value
    }

    @Test func theSlotAsksAboutAVMGoneRecordEveryRoundWhileItServes() async throws {
        let asks = SleepGate()
        let f = try Fixture(askSleeps: asks)
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover(running: false)
        let url = try f.write(warmRecord())
        let task = f.start()
        let session = try await f.waitForSession(1)
        #expect(try WarmRecords.read(url).phase == "vmGone")

        f.registrations.onDelete(.deleted)
        f.manual.advance(by: .seconds(30))
        try await f.waitFor("the slot's round") { asks.waiting == 1 }
        asks.release()
        try await f.waitFor("the record to go") { !f.exists(url) }

        #expect(asks.durations.first == .seconds(30))
        session.end(exitCode: 0)
        try await task.value
    }

    @Test func aStaleTemporaryFileOfTheVMIsRemovedAndAnUnreadableRecordIsLeftWithOneError() async throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: true)
        let temporary = f.directory.appendingPathComponent("slot.0a1b2.json.tmp")
        let broken = f.directory.appendingPathComponent("slot.33333.json")
        try Data("{".utf8).writeUnsynced(to: temporary)
        try Data("not json".utf8).writeUnsynced(to: broken)

        try await f.leftovers.settle()
        try await f.leftovers.settle()

        #expect(!f.exists(temporary))
        #expect(f.exists(broken))
        #expect(f.lines.count("cannot read \(broken.path): not a warm runner record of this sand; leaving it, and replacing the VM of any warm runner it may belong to") == 1)
    }

    @Test func afterTheWaitTheCoordinatorNoLongerActsOnTheLeftover() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        try f.write(warmRecord())
        let settling = Task { try await f.leftovers.settle() }
        try await f.waitForWait()
        f.sleeps.release()
        try await settling.value
        let calls = f.log.entries.count

        await f.coordinator.cleanup(reason: "runOnce failed")
        await f.coordinator.deregister()

        #expect(f.log.entries.dropFirst(calls).filter { $0 != "tart list" }.isEmpty)
    }

    @Test func aVMGoneRecordPastADayIsGivenUpOnlyAfterGitHubWasAskedOnce() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"))
        let url = try f.write(warmRecord(phase: "vmGone", createdAt: f.manual.startDate.addingTimeInterval(-25 * 3_600)))

        try await f.leftovers.settle()
        await f.leftovers.askVMGone()

        #expect(f.count("DELETE 42") == 1)
        #expect(f.exists(url))
        #expect(f.lines.count("gave up deleting runner") == 0)

        await f.leftovers.askVMGone()
        #expect(f.lines.count("gave up deleting runner 42 (slot-0a1b2)") == 1)
        #expect(!f.exists(url))
    }

    @Test func aRunnerGitHubNoLongerKnowsIsSettledAtOnce() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.notFound)
        f.registrations.onCheck(.gone)
        try await f.leftover()
        let url = try f.write(warmRecord())

        try await f.leftovers.settle()

        #expect(try f.index("DELETE 42") < f.index("GET 42"))
        #expect(try f.index("GET 42") < f.index("tart stop slot"))
        #expect(!f.host.isListed(Fixture.vm))
        #expect(!f.exists(url))
        #expect(f.sleeps.durations.isEmpty)
    }

    @Test func aTokenRecordWithNoIDIsLookedUpByItsExactName() async throws {
        let f = try Fixture()
        f.registrations.onFind(.found([7]), .none)
        try await f.leftover()
        let found = try f.write(warmRecord(name: "slot-0000a", id: nil))

        try await f.leftovers.settle()

        #expect(f.log.entries.filter { $0.hasPrefix("find") || $0.hasPrefix("DELETE") } == ["find slot-0000a", "DELETE 7", "find slot-0000a"])
        #expect(!f.exists(found) && !f.host.isListed(Fixture.vm))

        let g = try Fixture()
        try await g.leftover()
        let none = try g.write(warmRecord(name: "slot-0000b", id: nil))
        try await g.leftovers.settle()
        #expect(g.count("DELETE") == 0 && g.count("find slot-0000b") == 1)
        #expect(!g.exists(none) && !g.host.isListed(Fixture.vm))
    }

    @Test(arguments: [false, true])
    func aDeleteThatFailsOrATartListThatFailsKeepsTheSlotWaiting(listFails: Bool) async throws {
        let f = try Fixture()
        f.registrations.onDelete(listFails ? .busy("running a job") : .failed("the delete of runner 42 answered 500"))
        try await f.leftover()
        try f.write(warmRecord())
        if listFails {
            f.host.failTart("list", times: 1_000)
        }
        let task = f.start()
        try await f.waitForWait()
        f.sleeps.release()
        try await f.waitForWait()
        try await f.waitFor("the second DELETE") { f.count("DELETE 42") == 2 }

        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0 && f.count("tart clone") == 0)
        #expect(f.host.isRunning(Fixture.vm))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aLeftoverWithNoRecordIsDeletedBeforeTheCloneAsBefore() async throws {
        let f = try Fixture()
        try await f.leftover()
        let other = try f.write(warmRecord(vm: "other"))
        let task = f.start()
        let session = try await f.waitForSession(1)

        #expect(try f.index("tart delete slot") < f.index("tart clone slot"))
        #expect(f.lines.count("deleted leftover VM slot") == 1)
        #expect(f.count("DELETE 42") == 0)
        #expect(f.exists(other))
        session.end(exitCode: 0)
        try await task.value
    }

    // An old record's VM name is the next VM's. A record stored as vmGone, or older than another, never acts on it.
    @Test func aVMGoneRecordNeverTouchesTheNextVMOfItsName() async throws {
        let f = try Fixture()
        f.registrations.onDelete(id: 41, .notFound)
        f.registrations.onCheck(.gone)
        f.registrations.onDelete(id: 42, .busy("running a job"))
        try await f.leftover()
        let old = try f.write(warmRecord(name: "slot-00001", id: 41, phase: "vmGone", createdAt: Date(timeIntervalSince1970: 1)))
        try f.write(warmRecord(name: "slot-00002", id: 42, createdAt: Date(timeIntervalSince1970: 2)))
        let task = Task { try await f.leftovers.settle() }
        try await f.waitForWait()

        await f.leftovers.askVMGone()

        #expect(f.count("DELETE 41") == 1)
        #expect(!f.exists(old))
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
        #expect(f.host.isRunning(Fixture.vm))
        task.cancel()
        _ = await task.result
    }

    @Test func aVMGoneRecordAloneLeavesAVMWithoutARecordToTheCloneAndSendsNothingFirst() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.notFound)
        f.registrations.onCheck(.gone)
        try await f.leftover()
        try f.write(warmRecord(phase: "vmGone"))

        try await f.leftovers.settle()

        #expect(f.count("DELETE") == 0)
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
    }

    @Test func ofTwoRecordsOnlyTheNewestActsOnTheVM() async throws {
        let f = try Fixture()
        f.registrations.onDelete(id: 41, .notFound)
        f.registrations.onCheck(.gone)
        f.registrations.onDelete(id: 42, .busy("running a job"))
        try await f.leftover()
        let stale = try f.write(warmRecord(name: "slot-00001", id: 41, createdAt: Date(timeIntervalSince1970: 1)))
        try f.write(warmRecord(name: "slot-00002", id: 42, createdAt: Date(timeIntervalSince1970: 2)))
        let task = Task { try await f.leftovers.settle() }
        try await f.waitForWait()

        #expect(try WarmRecords.read(stale).phase == "vmGone")
        #expect(f.count("DELETE 42") == 1 && f.count("DELETE 41") == 0)
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
        task.cancel()
        _ = await task.result
    }

    @Test func aFailedVMGoneWriteKeepsTheSlotFromCloningUntilItSucceeds() async throws {
        let failing = Mutex(false)
        var calls = StateFileCalls.syncing
        calls.fullSync = { descriptor, path in
            failing.withLock { $0 } ? -1 : StateFileCalls.syncing.fullSync(descriptor, path)
        }
        let f = try Fixture(calls: calls)
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover(running: false)
        let url = try f.write(warmRecord())
        failing.withLock { $0 = true }
        let task = f.start()
        try await f.waitForWait()

        #expect(!f.host.isListed(Fixture.vm))
        #expect(f.count("tart clone") == 0)
        #expect(try WarmRecords.read(url).phase == "registered")

        failing.withLock { $0 = false }
        f.sleeps.release()
        let session = try await f.waitForSession(1)
        #expect(try WarmRecords.read(url).phase == "vmGone")
        session.end(exitCode: 0)
        try await task.value
    }

    @Test func aRecordWhoseAppTheConfigNoLongerNamesKeepsARunningVMAndSendsNothing() async throws {
        let f = try Fixture(apps: [])
        try await f.leftover()
        let url = try f.write(warmRecord())
        let task = f.start()
        try await f.waitForWait()

        #expect(f.count("DELETE") == 0 && f.count("find") == 0)
        #expect(f.count("tart stop") == 0)
        #expect(f.lines.count("record slot needs App 1 on https://api.github.com, which this config does not name; keeping VM slot. Delete it with tart delete slot once its job is done") == 1)

        f.stopLeftover()
        f.sleeps.release()
        let session = try await f.waitForSession(1)
        #expect(try WarmRecords.read(url).phase == "vmGone")
        #expect(f.count("DELETE") == 0)
        session.end(exitCode: 0)
        try await task.value
    }

    // A record of another scope, server or App would be deleted by its ID on the wrong path, and a 404 there
    // would read as gone and tear down a VM that still runs its job.
    @Test(arguments: ["same", "scope", "server", "app"])
    func onlyARecordOfTheSlotsOwnScopeServerAndAppGoesThroughItsOwnRegistrations(differs: String) async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"))
        let session = FakeGitHubSession(log: f.log)
        let own = WarmRegistrations(service: GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom))
        let record = switch differs {
        case "scope": warmRecord(scope: .repository("org/tool"))
        case "server": warmRecord(apiURL: "https://ghe.example.com/api/v3")
        case "app": warmRecord(app: .appId(2))
        default: warmRecord()
        }
        try await f.leftover()
        try f.write(record)
        let gate = f.sleeps
        let leftovers = WarmLeftovers(
            vm: Fixture.vm, lock: WarmVMLock(directory: f.directory, vm: Fixture.vm), directory: f.directory,
            registrations: WarmRecordRegistrations(own: own, others: f.registrations, apps: [RecordCleanup.app(of: record)]),
            tart: f.tart, coordinator: nil, slots: nil, sleep: { try await gate.sleep($0) }, logger: Logger(label: "test", minimumLevel: .critical)
        )
        let settling = Task { try await leftovers.settle() }
        try await f.waitForWait()

        if differs == "same" {
            #expect(!session.requests.isEmpty)
            #expect(f.count("DELETE 42") == 0)
        } else {
            #expect(session.requests.isEmpty)
            #expect(f.count("DELETE 42") == 1)
        }
        #expect(f.count("tart stop") == 0 && f.host.isRunning(Fixture.vm))
        settling.cancel()
        _ = await settling.result
    }

    @Test func aLeftoverHeldAsKeptGivesItsSlotBackOnceTheWaitEnds() async throws {
        let logger = Logger(label: "test", minimumLevel: .critical)
        let slots = MacOSSlots(warmReservations: [Fixture.vm])
        await slots.addKept("macos-od1")
        await slots.addKept("macos-od2")
        try #require(await slots.adoptLeftover(Fixture.vm) == .kept(Fixture.vm))
        await slots.release(.kept("macos-od1"))
        let f = try Fixture(slots: slots, adopted: .kept(Fixture.vm))
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        try f.write(warmRecord())
        let settling = Task { try await f.leftovers.settle() }
        try await f.waitForWait()
        #expect(await slots.holders() == [.kept("macos-od2"), .kept(Fixture.vm)])

        f.sleeps.release()
        try await settling.value

        try #require(await slots.holders() == [.kept("macos-od2")])
        #expect(try await slots.acquireWarm(Fixture.vm, guest: .macos, logger: logger))
        #expect(await slots.holders() == [.kept("macos-od2"), .warm(Fixture.vm)])
    }

    @Test func aScriptSlotSettlesARecordLeftWhileItWasAGitHubSlot() async throws {
        let f = try Fixture(registration: .script)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let task = f.start()
        let session = try await f.waitForSession(1)

        #expect(try f.index("DELETE 42") < f.index("tart stop slot"))
        #expect(!f.exists(url))
        session.end(exitCode: 0)
        try await task.value
    }

    @Test func theWaitEndsOnlyWithCancellation() async throws {
        struct Broken: Error {}
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"))
        try await f.leftover()
        try f.write(warmRecord())
        let leftovers = WarmLeftovers(
            vm: Fixture.vm, lock: WarmVMLock(directory: f.directory, vm: Fixture.vm), directory: f.directory,
            registrations: WarmRecordRegistrations(own: nil, others: f.registrations, apps: [Fixture.app]),
            tart: f.tart, coordinator: nil, slots: nil, sleep: { _ in throw Broken() }, logger: Logger(label: "test", minimumLevel: .critical)
        )

        await #expect(throws: CancellationError.self) { try await leftovers.settle() }
    }

    @Test func recordsOfAVMAnotherProcessHoldsAreLeftUntilItLetsGo() async throws {
        let f = try Fixture()
        try await f.leftover()
        let url = try f.write(warmRecord())
        let other = WarmVMLock(directory: f.directory, vm: Fixture.vm)
        #expect(other.acquire() == .acquired)
        let task = Task { try await f.leftovers.settle() }
        try await f.waitForWait()

        #expect(f.count("DELETE") == 0 && f.host.isRunning(Fixture.vm))
        #expect(f.lines.count("the records of VM slot are held by another sand process (pid \(getpid())); waiting for it") == 1)

        other.release()
        f.sleeps.release()
        try await task.value
        #expect(f.count("DELETE 42") == 1 && !f.exists(url))
    }

    @Test func aSlotWithNoRecordsHoldsItsLockFromBeforeItsFirstClone() async throws {
        let f = try Fixture(registration: .script)
        let directory = f.directory
        let atClone = Mutex<WarmVMLock.Outcome?>(nil)
        f.host.onTart("clone") { _ in
            let probe = WarmVMLock(directory: directory, vm: Fixture.vm)
            atClone.withLock { $0 = probe.acquire() }
            probe.release()
        }
        let task = f.start()
        let session = try await f.waitForSession(1)

        #expect(atClone.withLock { $0 } == .held(pid: getpid()))
        #expect(f.records.isEmpty)
        session.end(exitCode: 0)
        try await task.value
        #expect(!f.lock.isHeld)
    }

    @Test func aSlotWithNoRecordsWaitsForALockHeldElsewhereBeforeItClones() async throws {
        let f = try Fixture(registration: .script)
        let other = WarmVMLock(directory: f.directory, vm: Fixture.vm)
        #expect(other.acquire() == .acquired)
        let task = f.start()
        try await f.waitForWait()

        #expect(f.count("tart clone") == 0)
        #expect(f.lines.count("the records of VM slot are held by another sand process (pid \(getpid())); waiting for it") == 1)

        other.release()
        f.sleeps.release()
        let session = try await f.waitForSession(1)
        session.end(exitCode: 0)
        try await task.value
    }

    // MARK: The live iteration

    @Test func theJITIterationRecordsTheNameBeforeTheRequestAndTheIDBeforeRunShAndRemovesItOnceGone() async throws {
        let f = try Fixture()
        let seen = Mutex<[String]>([])
        let directory = f.directory
        let describe: @Sendable () -> String = {
            WarmRecords.scan(directory: directory).found.map { "\($0.record.phase) \($0.record.runnerId.map(String.init) ?? "nil")" }.joined(separator: ",")
        }
        f.api.before { key in
            if key == "POST /orgs/org/actions/runners/generate-jitconfig" {
                seen.withLock { $0.append("jit: \(describe())") }
            }
        }
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 204)
        let task = f.start()
        let session = try await f.waitForSession(1)
        seen.withLock { $0.append("run.sh: \(describe())") }
        let name = try #require(f.records.first?.runnerName)

        session.print("Running job: build")
        session.end(exitCode: 0)
        try await task.value

        #expect(seen.withLock { $0 } == ["jit: registering nil", "run.sh: registered 42"])
        #expect(name.wholeMatch(of: /slot-[0-9a-f]{5}/) != nil)
        #expect(f.records.isEmpty)
        #expect(f.count("DELETE /orgs/org/actions/runners/42") == 1)
        #expect(f.count("GET runners?name") == 0)
    }

    @Test func aBusyDeregistrationKeepsTheRecordWithoutWaitingToTryAgain() async throws {
        let f = try Fixture()
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 422, body: #"{"message":"busy"}"#)
        let task = f.start()
        let session = try await f.waitForSession(1)
        session.end(exitCode: 0)
        try await task.value

        #expect(f.sleeps.durations.isEmpty)
        #expect(f.count("DELETE /orgs/org/actions/runners/42") == 1)
        #expect(f.records.map(\.phase) == ["registered"])
        #expect(f.records.first?.runnerId == 42)
    }

    @Test func aDeregistrationGitHubRefusesRightAfterTheJobEndsIsSettledBeforeTheNextVMBoots() async throws {
        let f = try Fixture(stopAfter: nil)
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 422, body: #"{"message":"busy"}"#)
        let task = f.start()
        let first = try await f.waitForSession(1)
        let name = try #require(f.records.first?.runnerName)
        first.end(exitCode: 0)
        _ = try await f.waitForSession(2)

        #expect(f.count("DELETE /orgs/org/actions/runners/42") == 1)
        #expect(f.count("DELETE 42") == 1)
        #expect(try f.index("DELETE 42") < f.log.last("tart clone slot")!)
        #expect(!f.records.contains { $0.runnerName == name })
        #expect(f.lines.count("runner \(name) of slot is still registered; asking GitHub again before the next VM boots") == 1)
        #expect(f.lines.count("is recorded from an earlier sand") == 0)
        task.cancel()
        _ = await task.result
    }

    @Test func theTokenPathRecordsTheNameBeforeConfigShAndAddsTheIDOnceTheRunnerListens() async throws {
        let f = try Fixture(registration: .token)
        f.api.findByName([77])
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/77", status: 204)
        let atConfig = Mutex<[OnDemandRecord]?>(nil)
        let directory = f.directory
        f.host.onStart("config.sh") { _ in
            atConfig.withLock { $0 = WarmRecords.scan(directory: directory).found.map(\.record) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let task = f.start()
        let session = try await f.waitForSession(1)
        #expect(atConfig.withLock { $0 }?.map(\.phase) == ["registering"])
        #expect(atConfig.withLock { $0 }?.first?.runnerId == nil)

        session.print("√ Listening for Jobs")
        try await f.waitFor("the ID in the record") { f.records.first?.runnerId == 77 }
        session.end(exitCode: 0)
        try await task.value

        #expect(f.count("GET runners?name") == 1)
        #expect(f.count("DELETE /orgs/org/actions/runners/77") == 1)
        #expect(f.records.isEmpty)
    }

    @Test func aTokenRunnerThatNeverPrintsListeningIsLookedUpAfterTwoMinutes() async throws {
        let f = try Fixture(registration: .token)
        f.api.findByName([77])
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/77", status: 204)
        let task = f.start()
        let session = try await f.waitForSession(1)
        try await f.waitForWait()
        #expect(f.sleeps.durations == [.seconds(120)])
        #expect(f.count("GET runners?name") == 0)

        f.sleeps.release()
        try await f.waitFor("the ID in the record") { f.records.first?.runnerId == 77 }
        session.end(exitCode: 0)
        try await task.value

        #expect(f.count("DELETE /orgs/org/actions/runners/77") == 1)
        #expect(f.records.isEmpty)
    }

    @Test func aTokenRunnerWhoseNameGitHubListsTwiceKeepsNoID() async throws {
        let f = try Fixture(registration: .token)
        f.api.findByName([77, 78])
        let task = f.start()
        let session = try await f.waitForSession(1)
        session.print("√ Listening for Jobs")
        try await f.waitFor("the lookup") { f.count("GET runners?name") >= 1 }
        session.end(exitCode: 0)
        try await task.value

        #expect(f.records.count == 1)
        #expect(f.records.first?.runnerId == nil)
    }

    @Test func aRecordThatCannotBeWrittenIsLoggedAndTheIterationGoesOn() async throws {
        var calls = StateFileCalls.syncing
        calls.fullSync = { _, _ in -1 }
        let f = try Fixture(calls: calls)
        f.api.base.answer("DELETE", "/orgs/org/actions/runners/42", status: 204)
        let task = f.start()
        let session = try await f.waitForSession(1)
        session.end(exitCode: 0)
        try await task.value

        #expect(f.lines.count("is not recorded; if sand stops during its job, the next start replaces the VM at once") == 1)
        #expect(f.count("DELETE /orgs/org/actions/runners/42") == 1)
        #expect(f.records.isEmpty)
    }

    @Test func aNameGitHubSaysIsTakenDropsTheRecordAndDeletesNothing() async throws {
        let f = try Fixture()
        f.api.refuseJITNames()
        let task = f.start()
        // A refused registration is GitHub's answer, so the loop only backs off before it tries again.
        try await f.waitFor("the refused registration") { f.lines.count("provisioner failed, restarting VM") == 1 }
        task.cancel()
        _ = await task.result

        #expect(f.count("POST /orgs/org/actions/runners/generate-jitconfig") == 1)
        #expect(f.records.isEmpty)
        #expect(f.count("DELETE /orgs") == 0 && f.count("GET runners?name") == 0)
    }

    // MARK: GitHub's limits

    @Test func aRateLimitedDeleteHoldsTheNextOneBack() async throws {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("DELETE", "/orgs/org/actions/runners/42", status: 429)
        let registrations = WarmRegistrations(service: GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom, holds: GitHubHolds()))
        let registration = RecordedRegistration(apiURL: "https://api.github.com", app: .appId(1), scope: .organization("org"), runnerName: "slot-0a1b2", runnerId: 42)

        let first = await StopRule.apply(registration, registrations: registrations)
        let sent = session.requests.count
        let second = await StopRule.apply(registration, registrations: registrations)

        guard case .retry = first, case .retry = second else {
            Issue.record("expected two retries, got \(first) and \(second)")
            return
        }
        #expect(session.requests.dropFirst(sent).allSatisfy { $0.httpMethod != "DELETE" })
        #expect(session.requests.filter { $0.httpMethod == "DELETE" }.count == 1)
    }

    // MARK: Records of an earlier name

    @Test func anEarlierNamesVMGoneRecordIsAskedAboutEveryRoundUntilItsRunnerIsDeletedThenTheLockGoesBack() async throws {
        let f = try Fixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        let url = try writeWarmRecord(warmRecord(vm: "renamed", name: "renamed-0a1b2", phase: "vmGone"), in: f.directory)
        let lock = WarmVMLock(directory: f.directory, vm: "renamed")
        #expect(lock.acquire() == .acquired)
        let asks = SleepGate(manual: f.manual)
        let orphan = WarmLeftovers(
            vm: "renamed", lock: lock, directory: f.directory,
            registrations: WarmRecordRegistrations(own: nil, others: f.registrations, apps: [Fixture.app]),
            tart: f.tart, coordinator: nil, slots: nil, waitsForMissingApp: false, clock: f.manual.clock,
            askSleep: { try await asks.sleep($0) }, logger: Logger(label: "test", minimumLevel: .critical)
        )
        let slotHost = FakeVMHost(vmName: "other-slot")
        let listener = LongRunningCommand()
        slotHost.onStart("run-job") { _ in listener.handle() }
        let setup = RunSetup(
            runners: [makeRunner(host: slotHost, provisionerRun: "run-job", stopAfter: nil)],
            warmSlots: [],
            scheduler: nil,
            servesOnDemand: false,
            orphans: [orphan],
            keys: GitHubAppKeys()
        )
        let work = Task { try await setup.run() }

        try await f.waitFor("the next round") { asks.waiting == 1 }
        #expect(f.count("DELETE 42") == 1)
        #expect(f.exists(url) && lock.isHeld)
        #expect(asks.durations == [.seconds(30)])

        asks.release()
        try await f.waitFor("the record to go") { !f.exists(url) && !lock.isHeld }

        #expect(f.count("DELETE 42") == 2)
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
        work.cancel()
        _ = await work.result
    }

    @Test func recordsOfAnEarlierNameAreSettledBesideTheSlotsAndTheirLockIsGivenBack() async throws {
        let f = try Fixture()
        f.host.place("renamed", running: true)
        let url = try writeWarmRecord(warmRecord(vm: "renamed", name: "renamed-0a1b2"), in: f.directory)
        let lock = WarmVMLock(directory: f.directory, vm: "renamed")
        #expect(lock.acquire() == .acquired)
        let orphan = WarmLeftovers(
            vm: "renamed", lock: lock, directory: f.directory,
            registrations: WarmRecordRegistrations(own: nil, others: f.registrations, apps: [Fixture.app]),
            tart: f.tart, coordinator: nil, slots: nil, waitsForMissingApp: false, logger: Logger(label: "test", minimumLevel: .critical)
        )
        let slotHost = FakeVMHost(vmName: "other-slot")
        let listener = LongRunningCommand()
        slotHost.onStart("run-job") { _ in listener.handle() }
        let setup = RunSetup(
            runners: [makeRunner(host: slotHost, provisionerRun: "run-job", stopAfter: nil)],
            warmSlots: [],
            scheduler: nil,
            servesOnDemand: false,
            orphans: [orphan],
            keys: GitHubAppKeys()
        )
        let work = Task { try await setup.run() }

        try await f.waitFor("the earlier name's record to go") { !f.exists(url) && !lock.isHeld }

        #expect(try f.index("DELETE 42") < f.index("tart stop renamed"))
        #expect(!f.host.isListed("renamed"))
        work.cancel()
        _ = await work.result
    }
}
