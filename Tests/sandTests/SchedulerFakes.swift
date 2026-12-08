import Foundation
import Synchronization
import Testing
@testable import sand

/// A demand client whose snapshot the test sets. Each poll can wait in a gate, as a slow server does.
final class ScriptedDemand: JobDemandSource, @unchecked Sendable {
    let server: String
    let host: GitHubHost
    let app: GitHubApp
    let pollInterval: Duration
    let routes: [DemandRoute]
    private let clock: DemandClock
    private let lock = NSLock()
    private var jobs: [DemandJob] = []
    private var busy: Set<String> = []
    private var unread: Set<Int> = []
    private var installations: [InstallationStatus] = []
    private var succeeds = true
    private var lastSuccess: ContinuousClock.Instant?
    private var recheckAnswer: JobRecheck?
    private var recheckAnswers: [Int: JobRecheck] = [:]
    private var gate: (@Sendable () async -> Void)?
    private var polls = 0
    private var rechecks = 0

    init(server: String = "work", host: GitHubHost = .dotCom, app: GitHubApp = .appId(1), pollInterval: Duration = .seconds(30), routes: [DemandRoute], clock: DemandClock) {
        self.server = server
        self.host = host
        self.app = app
        self.pollInterval = pollInterval
        self.routes = routes
        self.clock = clock
    }

    var pollCount: Int {
        lock.withLock { polls }
    }

    var recheckCount: Int {
        lock.withLock { rechecks }
    }

    func setJobs(_ jobs: [DemandJob]) {
        lock.withLock { self.jobs = jobs }
    }

    func setBusy(_ names: Set<String>) {
        lock.withLock { busy = names }
    }

    /// Jobs a successful poll leaves as last confirmed, as the real client does for a run it did not reach.
    func setUnread(_ ids: Set<Int>) {
        lock.withLock { unread = ids }
    }

    func setInstallations(_ statuses: [InstallationStatus]) {
        lock.withLock { installations = statuses }
    }

    func setSucceeds(_ value: Bool) {
        lock.withLock { succeeds = value }
    }

    /// nil answers from the job list: `queued` with the job as asked while the list has it, `gone` once it does not.
    func setRecheck(_ answer: JobRecheck?) {
        lock.withLock { recheckAnswer = answer }
    }

    func setRecheck(_ answer: JobRecheck, forJob id: Int) {
        lock.withLock { recheckAnswers[id] = answer }
    }

    func holdPolls(_ gate: (@Sendable () async -> Void)?) {
        lock.withLock { self.gate = gate }
    }

    func poll() async -> DemandSnapshot {
        let started = clock.instant()
        let gate = lock.withLock { () -> (@Sendable () async -> Void)? in
            polls += 1
            return self.gate
        }
        await gate?()
        return lock.withLock {
            if succeeds {
                lastSuccess = started
                jobs = jobs.map { job in
                    DemandJob(job: job.job, match: job.match, servingRoutes: job.servingRoutes, observedAt: unread.contains(job.job.id) ? job.observedAt : started)
                }
            }
            return DemandSnapshot(server: server, takenAt: clock.date(), jobs: jobs, busyRunnerNames: busy, installations: installations, lastSuccessfulPoll: lastSuccess)
        }
    }

    func recheck(_ job: QueuedJob) async -> JobRecheck {
        lock.withLock {
            rechecks += 1
            return recheckAnswers[job.id] ?? recheckAnswer ?? (jobs.contains { $0.job.id == job.id } ? .queued(job) : .gone)
        }
    }
}

/// The run.sh sessions in the order they start, each a FakeListener the test drives.
final class Sessions: Sendable {
    private let log: EventLog
    private let listeners = Mutex<[FakeListener]>([])

    init(log: EventLog) {
        self.log = log
    }

    var count: Int {
        listeners.withLock { $0.count }
    }

    func handle(_ lines: OutputLines?) -> ProcessHandle {
        let listener = FakeListener(log: log)
        listeners.withLock { $0.append(listener) }
        return listener.handle(lines)
    }

    /// The nth session, counted from 1, once it has started.
    func session(_ number: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> FakeListener {
        try await waitUntil("session \(number) to start", sourceLocation: sourceLocation) { self.count >= number }
        return listeners.withLock { $0[number - 1] }
    }
}

final class LogLines: Sendable {
    let path: String
    let sink: LogFileSink

    init() throws {
        let directory = try TemporaryFolders.make("log")
        path = directory.appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: path)
    }

    var lines: [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func count(_ text: String) -> Int {
        lines.filter { $0.contains(text) }.count
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }
}

/// A scheduler over fakes: one runner type on one github entry by default, a Tart host that tracks clones, run.sh
/// sessions the test drives, played registration answers, a real state file in a temporary folder and a manual clock.
/// Nothing ticks by itself: the test advances the clock and calls `tick()` or `step()`.
final class SchedulerFixture: Sendable {
    static let type = "macos-27"
    static let defaultTypes = """
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
        """
    static let defaultGitHub = """
        github:
          - name: work
            appId: 1
            privateKeyPath: /dev/null
            organizations: [ios]
        """

    let log = EventLog()
    let lines: LogLines
    let host: FakeVMHost
    let manual = ManualDemandClock()
    let registrations: FakeRegistrations
    let sessions: Sessions
    let slots: MacOSSlots
    let memory: MemoryBudget?
    let directory: URL
    let tartHome: URL
    let store: OnDemandStateStore
    let records: OnDemandRecords
    let config: Config
    let routes: [ScheduledRoute]
    let clients: [ScriptedDemand]
    let parks: TypeParks?
    let placer: ToolCacheBuildPlacer?
    let scheduler: OnDemandScheduler

    var demand: ScriptedDemand {
        clients[0]
    }

    init(
        yaml: String = defaultTypes + "\n" + defaultGitHub,
        clientEntries: [[Int]] = [[0]],
        state: OnDemandState? = nil,
        warmReservations: [String] = [],
        warmRunners: [WarmRunnerInfo] = [],
        jitter: (@Sendable () -> Double)? = nil,
        sleep: OnDemandScheduler.Sleep? = nil,
        listLimit: Duration = OnDemandScheduler.listLimit,
        reportLimit: Duration = RunnerControl.reportLimit,
        sshFiles: SSHFileStore? = nil,
        memory: MemoryBudget? = nil,
        hostLive: HostLive? = nil,
        hostDisk: HostDisk? = nil,
        imageRefresh: ImageRefreshCoordinator? = nil,
        coreSource: String = "",
        toolCacheBuilds: ToolCacheBuilds? = nil,
        parking: Bool = false,
        sharedHost: FakeVMHost? = nil,
        limitRefusals: MacOSLimitRefusals = MacOSLimitRefusals(),
        readyImages: ReadyImages? = nil
    ) async throws {
        directory = TemporaryFolders.path("scheduler")
        let cache = try verifiedRunnerCache(in: directory)
        let tartHome = directory.appendingPathComponent("tart")
        self.tartHome = tartHome
        self.memory = memory
        config = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "CACHE", with: cache.path)).path)
        lines = try LogLines()

        host = sharedHost ?? FakeVMHost(vmName: "unused", tracksClones: true, tartHome: tartHome, log: log)
        registrations = FakeRegistrations(log: log)
        sessions = Sessions(log: log)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n") }
        host.onStart("run.sh", withLines: { [sessions] _, lines in sessions.handle(lines) })

        let quiet = Logger(label: "test", minimumLevel: .critical)
        let logger = Logger(label: "sand.on-demand", minimumLevel: .debug, sink: lines.sink)
        store = try OnDemandStateStore.open(directory: directory.appendingPathComponent("sand"))
        let initial = state ?? OnDemandState(pid: getpid())
        try store.write(initial)
        records = OnDemandRecords(store: store, state: initial, logger: logger)
        slots = MacOSSlots(warmReservations: warmReservations)
        let guest: @Sendable (Config.VM) -> GuestOS? = { $0.guestOverride }
        routes = try ScheduledRoute.routes(config: config, guest: guest)
        let manual = manual
        let config = config
        clients = clientEntries.enumerated().map { position, entries in
            let server = config.github[entries[0]]
            return ScriptedDemand(
                server: server.name ?? "work",
                host: (try? GitHubHost(serverUrl: server.serverUrl)) ?? .dotCom,
                app: server.app ?? .appId(1),
                routes: DemandRoute.routes(config: config, entries: entries, guest: guest),
                clock: manual.clock
            )
        }
        let (routes, slots, host, lines) = (routes, slots, host, lines)
        let placer = toolCacheBuilds.map { builds in
            ToolCacheBuildPlacer(
                builds: builds, bases: ToolCacheBuildPlacer.bases(routes: routes), slots: slots, memory: memory, hostLive: hostLive, hostDisk: hostDisk,
                tart: Tart(processRunner: host, logger: quiet, pullGate: hostDisk), guestDetector: GuestOSDetector(tartHome: tartHome), clock: manual.clock,
                limitRefusals: limitRefusals, logger: Logger(label: "sand.tool-cache", minimumLevel: .debug, sink: lines.sink)
            )
        }
        self.placer = placer
        var environment = OnDemandEnvironment(
            tart: Tart(processRunner: host, logger: quiet, pullGate: hostDisk),
            imageRefresh: imageRefresh,
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            provisioner: GitHubProvisioner(),
            guestDetector: GuestOSDetector(tartHome: tartHome),
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 5,
            logger: { [lines] label in Logger(label: label, minimumLevel: .info, sink: lines.sink) },
            sshFiles: sshFiles,
            toolCachePlacer: placer
        )
        environment.readyImages = readyImages
        let parks = parking ? TypeParks(rules: config.parkRules(only: []), clock: manual.clock, file: nil, logger: Logger(label: "sand.park", minimumLevel: .debug, sink: lines.sink)) : nil
        self.parks = parks
        scheduler = OnDemandScheduler(
            routes: routes,
            clients: clients,
            warmRunners: warmRunners,
            registrations: registrations,
            records: records,
            slots: slots,
            memory: memory,
            hostLive: hostLive,
            hostDisk: hostDisk,
            coreSource: coreSource,
            environment: environment,
            parks: parks,
            topLevelPollInterval: .seconds(30),
            clock: manual.clock,
            sleep: sleep ?? { _ in try await Task.sleep(for: .seconds(3_600)) },
            jitter: jitter ?? { 0 },
            listLimit: listLimit,
            reportLimit: reportLimit,
            logger: logger
        )
    }

    func job(_ id: Int, queuedFor age: TimeInterval = 60, labels: [String] = ["self-hosted", "macos-27"], route: Int = 0, scope: RunnerScope = .organization("ios")) -> DemandJob {
        let job = QueuedJob(
            id: id, runId: id + 100_000, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci",
            labels: labels, runnerGroupId: nil, runnerGroupName: nil,
            createdAt: manual.clock.date().addingTimeInterval(-age), htmlUrl: nil
        )
        return DemandJob(job: job, match: .matched(routeIndex: route, scope: scope), servingRoutes: [route], observedAt: manual.clock.instant())
    }

    /// Lets a pass still under way read the clock first, then advances it, ticks, and waits for any poll the tick
    /// started to be handled.
    func advance(_ duration: Duration) async throws {
        try await settlePolls()
        manual.advance(by: duration)
        await scheduler.tick()
        try await settlePolls()
    }

    /// Ticks in steps of one poll interval, so each step polls and the polls stay fresh, by default through the idle
    /// window and the first poll it needs.
    func idle(for duration: Duration = ToolCacheIdle.window + .seconds(30)) async throws {
        var passed = Duration.zero
        while passed < duration {
            try await advance(.seconds(30))
            passed += .seconds(30)
        }
    }

    /// A tick during a pass only asks for another pass, so this also waits for the passes to finish.
    func settlePolls(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("polls and passes to finish", sourceLocation: sourceLocation) { [scheduler] in await scheduler.settled }
    }

    /// The info lines the scheduler wrote about a job: a boot for it, or a waiting reason that changed.
    func decisionLines(job id: Int) -> Int {
        lines.lines.filter { $0.contains("[info] sand.on-demand") && ($0.contains("for job \(id) ") || $0.contains("job \(id): ")) }.count
    }

    func phase(_ vm: String) async -> String? {
        await scheduler.runnerPhases[vm]?.name
    }

    /// The veto window starts from the clock when the delete's answer is handled, and the record is written after.
    func waitForVetoWindow(_ vm: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("the delete's answer for \(vm)", sourceLocation: sourceLocation) { (try? self.recorded(vm))?.registrationGone == true }
    }

    func waitForPhase(_ vm: String, _ name: String?, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("\(vm) in \(name ?? "no phase")", sourceLocation: sourceLocation) { await self.phase(vm) == name }
    }

    /// Waits for the nth run.sh session and prints Listening for Jobs on it.
    func listen(session number: Int, vm: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("run.sh session \(number)", sourceLocation: sourceLocation) { self.sessions.count >= number }
        try await sessions.session(number).print("√ Listening for Jobs")
        try await waitForPhase(vm, "listening", sourceLocation: sourceLocation)
    }

    func waitFor(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @Sendable () async -> Bool) async throws {
        if try await eventually(condition) {
            return
        }
        Issue.record("timed out waiting for \(what); phases \(await scheduler.runnerPhases.mapValues(\.name)), events: \(events)", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    /// A VM that is cloned and running before the scheduler starts, as one a killed sand left behind.
    func runVM(_ name: String) async throws {
        let tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        try await tart.clone(source: "golden", name: name)
        _ = try tart.run(name: name)
    }

    static func record(
        _ vm: String,
        runnerName: String? = "macos-27-0a1b2",
        runnerId: Int? = 42,
        phase: String = "registered",
        apiURL: String = "https://api.github.com",
        app: GitHubApp = .appId(1),
        registrationGone: Bool = false
    ) -> OnDemandRecord {
        let date = Date(timeIntervalSince1970: 1_799_999_000)
        return OnDemandRecord(
            vm: vm, route: "github work: macos-27", type: "macos-27", guest: "macos", apiURL: apiURL, app: app,
            scope: .organization("ios"), runnerName: runnerName, runnerId: runnerId, phase: phase,
            registrationGone: registrationGone, createdAt: date, phaseSince: date
        )
    }

    /// The config.json Tart keeps beside a local VM, giving the VM `mb` of memory.
    func writeMemorySize(vm: String, mb: Int, os: String = "darwin") throws {
        let url = tartHome.appendingPathComponent("vms/\(vm)/config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"os":"\#(os)","memorySize":\#(UInt64(mb) * 1_048_576)}"#.utf8).writeUnsynced(to: url)
    }

    func recorded(_ vm: String) throws -> OnDemandRecord? {
        try store.read().runners.first { $0.vm == vm }
    }

    func holdsSlot(_ vm: String) async -> Bool {
        await slots.holders().contains(.onDemand(vm))
    }

    /// The event log without the list calls that health checks and waits make.
    var events: [String] {
        log.entries.filter { $0 != "tart list" }
    }

    func index(_ event: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
        try #require(log.first(event), "no event \(event) in \(events)", sourceLocation: sourceLocation)
    }
}
