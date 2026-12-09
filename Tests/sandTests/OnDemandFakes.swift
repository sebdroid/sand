import Foundation
import Synchronization
import Testing
@testable import sand

/// Plays registration answers and logs each call to the shared EventLog.
/// Answers for one call play in order, and the last one repeats.
final class FakeRegistrations: RunnerRegistrations, @unchecked Sendable {
    typealias RegisterAnswer = @Sendable (_ name: String) -> RegistrationAnswer

    private let log: EventLog
    private let lock = NSLock()
    private var registerAnswers: [RegisterAnswer] = [{ name in .registered(JITRunner(id: 42, name: name, encodedConfig: "jit-config-secret")) }]
    private var deleteAnswers: [DeleteAnswer] = [.deleted]
    private var deleteAnswersByID: [Int: [DeleteAnswer]] = [:]
    private var checkAnswers: [RunnerCheck] = [.gone]
    private var findAnswers: [NameLookup] = [.none]
    private var registerGate: (@Sendable () async -> Void)?
    private var deleteGate: (@Sendable () async -> Void)?
    private var names: [String] = []
    private var labelLists: [[String]] = []

    init(log: EventLog) {
        self.log = log
    }

    var registeredNames: [String] {
        lock.withLock { names }
    }

    var registeredLabels: [[String]] {
        lock.withLock { labelLists }
    }

    func onRegister(_ answers: RegisterAnswer...) {
        lock.withLock { registerAnswers = answers }
    }

    func onDelete(_ answers: DeleteAnswer...) {
        lock.withLock { deleteAnswers = answers }
    }

    /// Answers for one runner ID, ahead of those for every ID.
    func onDelete(id: Int, _ answers: DeleteAnswer...) {
        lock.withLock { deleteAnswersByID[id] = answers }
    }

    func onCheck(_ answers: RunnerCheck...) {
        lock.withLock { checkAnswers = answers }
    }

    func onFind(_ answers: NameLookup...) {
        lock.withLock { findAnswers = answers }
    }

    /// The registration request waits in the gate, as a request in flight does.
    func holdRegistration(_ gate: @escaping @Sendable () async -> Void) {
        lock.withLock { registerGate = gate }
    }

    /// Each DELETE waits in the gate after it is logged, as a request in flight does.
    func holdDeletes(_ gate: @escaping @Sendable () async -> Void) {
        lock.withLock { deleteGate = gate }
    }

    func register(apiURL: String, app: GitHubApp, scope: RunnerScope, name: String, labels: [String], runnerGroup: String?) async -> RegistrationAnswer {
        log.append("register \(name)")
        let gate = lock.withLock { () -> (@Sendable () async -> Void)? in
            names.append(name)
            labelLists.append(labels)
            return registerGate
        }
        await gate?()
        return lock.withLock { next(&registerAnswers) }(name)
    }

    func delete(_ registration: RecordedRegistration) async -> DeleteAnswer {
        log.append("DELETE \(registration.runnerId ?? 0)")
        await lock.withLock { deleteGate }?()
        return lock.withLock {
            if let id = registration.runnerId, deleteAnswersByID[id] != nil {
                return next(&deleteAnswersByID[id]!)
            }
            return next(&deleteAnswers)
        }
    }

    func check(_ registration: RecordedRegistration) async -> RunnerCheck {
        log.append("GET \(registration.runnerId ?? 0)")
        return lock.withLock { next(&checkAnswers) }
    }

    func find(_ registration: RecordedRegistration) async -> NameLookup {
        log.append("find \(registration.runnerName)")
        return lock.withLock { next(&findAnswers) }
    }

    private func next<Answer>(_ answers: inout [Answer]) -> Answer {
        answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

final class FakeDemandSource: JobDemandSource, @unchecked Sendable {
    let server = "work"
    let host = GitHubHost.dotCom
    let app = GitHubApp.appId(1)
    let pollInterval: Duration = .seconds(30)
    let routes: [DemandRoute] = []
    private let answer: Mutex<JobRecheck?>
    private let rechecks = Mutex(0)

    init(answer: JobRecheck? = nil) {
        self.answer = Mutex(answer)
    }

    var recheckCount: Int {
        rechecks.withLock { $0 }
    }

    func poll() async -> DemandSnapshot {
        DemandSnapshot(server: server, takenAt: Date(), jobs: [], busyRunnerNames: [], installations: [], lastSuccessfulPoll: nil)
    }

    func recheck(_ job: QueuedJob) async -> JobRecheck {
        rechecks.withLock { $0 += 1 }
        return answer.withLock { $0 } ?? .queued(job)
    }
}

/// A fake run.sh session: the test prints its lines and ends it with an exit code.
final class FakeListener: @unchecked Sendable {
    private let log: EventLog
    private let lock = NSLock()
    private var lines: OutputLines?
    private var exitCode: Int32?
    private var terminatedStorage = false

    init(log: EventLog) {
        self.log = log
    }

    var terminated: Bool {
        lock.withLock { terminatedStorage }
    }

    var ended: Bool {
        lock.withLock { terminatedStorage || exitCode != nil }
    }

    func handle(_ lines: OutputLines?) -> ProcessHandle {
        lock.withLock { self.lines = lines }
        log.append("run.sh started")
        return ProcessHandle(
            waitAsync: { [self] in
                while true {
                    let (exitCode, terminated) = lock.withLock { (self.exitCode, terminatedStorage) }
                    if terminated {
                        throw sshFailure(exitCode: 255)
                    }
                    if let exitCode {
                        if exitCode == 0 {
                            return succeeded()
                        }
                        throw sshFailure(exitCode: exitCode)
                    }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
            },
            // As ProcessHandle.terminate, which leaves a process that has already exited alone.
            terminate: { [self] in
                guard lock.withLock({ exitCode == nil }) else {
                    return
                }
                log.append("run.sh terminated")
                lock.withLock { terminatedStorage = true }
            }
        )
    }

    func print(_ line: String) {
        lock.withLock { lines }?.onLine(line)
    }

    func end(exitCode: Int32) {
        lock.withLock { self.exitCode = exitCode }
    }
}

final class ReportLog: TrackedRunnerDelegate, Sendable {
    private let reports = Mutex<[RunnerReport]>([])

    var all: [RunnerReport] {
        reports.withLock { $0 }
    }

    var phases: [String] {
        all.compactMap {
            if case let .phase(phase) = $0 {
                return phase.name
            }
            return nil
        }
    }

    func runner(_ vm: String, reported report: RunnerReport) async {
        reports.withLock { $0.append(report) }
    }
}

/// Fails every request, so the runner version lookup falls back to the verified tarball in the cache.
final class OfflineRunnerReleases: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

/// A runner cache folder holding a verified macOS arm64 tarball, which installRunner falls back to offline.
func verifiedRunnerCache(in directory: URL) throws -> URL {
    let cache = directory.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let tarball = cache.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz")
    try Data("runner".utf8).writeUnsynced(to: tarball)
    try Data(try RunnerCache.sha256(ofFileAt: tarball.path).utf8).writeUnsynced(to: URL(fileURLWithPath: tarball.path + ".sha256"))
    return cache
}

/// A tiny archive in the layout of the real runner's, made with the host's tar. `marker` goes into every file, so two
/// archives of one version can differ.
func makeRunnerArchive(
    at archive: URL,
    marker: String = "",
    files: [String] = ["run.sh", "config.sh", "env.sh", "safe_sleep.sh", "bin/Runner.Listener", "bin/sub/x", "externals/node24/bin/node"]
) async throws {
    let source = TemporaryFolders.path("runner-tree")
    for file in files {
        let url = source.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("\(file)\(marker)\n".utf8).writeUnsynced(to: url)
    }
    for file in ["run.sh", "bin/Runner.Listener", "externals/node24/bin/node"] where files.contains(file) {
        chmod(source.appendingPathComponent(file).path, 0o755)
    }
    _ = try await SystemProcessRunner().run(
        executable: "/usr/bin/tar",
        arguments: ["-czf", archive.path, "-C", source.path, "."],
        environment: ["COPYFILE_DISABLE": "1"],
        wait: true
    )
    try FileManager.default.removeItem(at: source)
}

/// A runner cache folder holding a real verified archive of each platform, as sand leaves it after a download.
func runnerArchiveCache(in directory: URL, platforms: [String] = ["osx-arm64"], version: String = "2.330.0") async throws -> URL {
    let cache = directory.appendingPathComponent("cache")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    for platform in platforms {
        let archive = cache.appendingPathComponent(RunnerAsset(platform: platform, version: version).name)
        try await makeRunnerArchive(at: archive, marker: platform)
        try Data(try RunnerCache.sha256(ofFileAt: archive.path).utf8).writeUnsynced(to: URL(fileURLWithPath: archive.path + ".sha256"))
    }
    return cache
}

func verifiedTarball(in cache: URL, platform: String = "osx-arm64", version: String = "2.330.0") throws -> VerifiedTarball {
    let path = cache.appendingPathComponent(RunnerAsset(platform: platform, version: version).name).path
    return VerifiedTarball(path: path, platform: platform, version: version, digest: try RunnerCache.sha256(ofFileAt: path))
}

func offlineRunnerVersionResolver() -> GitHubRunnerVersionResolver {
    let offline = URLSessionConfiguration.ephemeral
    offline.protocolClasses = [OfflineRunnerReleases.self]
    return GitHubRunnerVersionResolver(session: URLSession(configuration: offline))
}

/// One on-demand runner and its TrackedRunner over fakes: a Tart host that tracks clones, a run.sh the test
/// drives, played registration answers, a real state file in a temporary folder and a manual clock.
final class OnDemandFixture: Sendable {
    static let vm = "macos-27-od1"
    static let healthCommand = "probe-health"

    let log = EventLog()
    let host: FakeVMHost
    let manual = ManualDemandClock()
    let registrations: FakeRegistrations
    let demand: FakeDemandSource
    let listener: FakeListener
    let reports = ReportLog()
    let slots = MacOSSlots(warmReservations: [])
    let store: OnDemandStateStore
    let records: OnDemandRecords
    let control = RunnerControl()
    let tracker: TrackedRunner
    let runner: OnDemandRunner
    let job: QueuedJob
    let limitRefusals: MacOSLimitRefusals
    // The Tart home the VM's guest detector reads, where the source image's config.json goes.
    let detectorHome: URL
    private let healthy = HealthFlag()

    /// `cache` is a runner cache folder, by default one holding a fake verified macOS archive. `runnerCache`,
    /// `guest` and `mounts` go into the VM's config, and `uname` is what the guest answers. `facts` and `trees` are what the
    /// runner cache records about images and the trees VMs use.
    init(
        healthCheckDelay: TimeInterval = 3_600,
        recheck: JobRecheck? = nil,
        stateCalls: StateFileCalls = .system,
        cache: URL? = nil,
        runnerCache: RunnerCacheMode = .copy,
        guest: String? = nil,
        mounts: [Config.DirectoryMount] = [],
        uname: String = "Darwin\narm64\n",
        tartHome: URL? = nil,
        toolCache: Config.ToolCache? = nil,
        facts: ImageFactsStore? = nil,
        trees: RunnerTreeFiles? = nil,
        runnerVersionResolver: GitHubRunnerVersionResolver? = nil,
        logSink: LogFileSink? = nil,
        limitRefusals: MacOSLimitRefusals = MacOSLimitRefusals()
    ) async throws {
        self.limitRefusals = limitRefusals
        let directory = TemporaryFolders.path("on-demand")
        let cache = try cache ?? verifiedRunnerCache(in: directory)
        detectorHome = directory.appendingPathComponent("tart")

        host = FakeVMHost(vmName: Self.vm, tracksClones: true, tartHome: tartHome, log: log)
        registrations = FakeRegistrations(log: log)
        demand = FakeDemandSource(answer: recheck)
        listener = FakeListener(log: log)
        host.onExec("uname -s") { _ in succeeded(uname) }
        host.onExec(Self.healthCommand) { [healthy] _ in
            succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:\(healthy.passes ? 0 : 1)\n")
        }
        host.onStart("run.sh", withLines: { [listener] _, lines in listener.handle(lines) })

        let logger = Logger(label: "test", minimumLevel: logSink == nil ? .critical : .info, sink: logSink)
        let tart = Tart(processRunner: host, logger: logger)
        let provisioner = GitHubProvisionerConfig(appId: 1, organization: "ios", repository: nil, privateKeyPath: "/dev/null", runnerName: "macos-27", labels: RunnerLabels(typeName: "macos-27"))
        let config = Config.RunnerConfig(
            name: Self.vm,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: mounts,
                runnerCache: runnerCache,
                runnerCacheFolder: cache.path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: guest,
                toolCache: toolCache
            ),
            provisioner: .init(type: .github, script: nil, github: provisioner),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: Config.HealthCheck(command: Self.healthCommand, interval: 0.01, delay: healthCheckDelay)
        )
        var lifecycle = VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: nil,
            runnerVersionResolver: runnerVersionResolver ?? offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }, trees: trees, facts: facts),
            guestDetector: GuestOSDetector(tartHome: detectorHome),
            coordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger, runnerTrees: trees), logger: logger),
            control: control,
            toolCache: ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome ?? TemporaryFolders.path("tart"))),
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 5,
            logger: logSink.map { Logger(label: "host.\(Self.vm)", minimumLevel: .debug, sink: $0) } ?? logger,
            vmLogger: logger
        )
        lifecycle.limitRefusals = limitRefusals

        store = try OnDemandStateStore.open(directory: directory.appendingPathComponent("sand"), calls: stateCalls)
        records = OnDemandRecords(store: store, state: OnDemandState(pid: getpid()), logger: logger)
        job = QueuedJob(
            id: 7001, runId: 501, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci",
            labels: ["self-hosted", "macos-27"], runnerGroupId: nil, runnerGroupName: nil,
            createdAt: manual.startDate.addingTimeInterval(-60), htmlUrl: nil
        )
        let scope = RunnerScope.organization("ios")
        let record = OnDemandRecord(
            vm: Self.vm, route: "macos-27 on work", type: "macos-27", guest: "macos", apiURL: "https://api.github.com", app: .appId(1),
            scope: scope, runnerName: nil, runnerId: nil, phase: "chosen", registrationGone: false,
            createdAt: manual.startDate, phaseSince: manual.startDate
        )
        _ = await slots.takeOnDemand(Self.vm)
        tracker = TrackedRunner(
            record: record,
            phase: .chosen,
            recordWritten: false,
            slot: .onDemand(Self.vm),
            slots: slots,
            records: records,
            registrations: registrations,
            teardown: VMTeardown(tart: tart, logger: logger, runnerTrees: trees),
            control: control,
            delegate: reports,
            clock: manual.clock,
            retryInterval: .seconds(30),
            logger: logger
        )
        runner = OnDemandRunner(
            vm: Self.vm,
            job: job,
            demand: demand,
            lifecycle: lifecycle,
            provisioner: GitHubProvisioner(),
            registrations: registrations,
            registration: OnDemandRegistration(apiURL: "https://api.github.com", app: .appId(1), scope: scope, runnerGroup: nil, nameBase: "macos-27", labels: RunnerLabels(typeName: "macos-27")),
            events: tracker
        )
    }

    @discardableResult
    func start(on executor: (any TaskExecutor)? = nil) async -> Task<Void, Never> {
        let task = Task(executorPreference: executor) { [runner] in await runner.run() }
        await tracker.attach(task)
        return task
    }

    /// Starts the runner and waits until run.sh printed Listening for Jobs.
    func startListening() async throws {
        await start()
        try await waitFor("run.sh") { [log] in log.count("run.sh started") == 1 }
        listener.print("√ Listening for Jobs")
        try await waitForPhase("listening")
    }

    /// A failure before any probe has passed counts only after the health check's startup grace, which is wall time.
    func failHealthCheck() async throws {
        try await waitFor("a health probe that passed") { [host] in host.callCount(Self.healthCommand) >= 2 }
        healthy.fail()
    }

    func waitForPhase(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("phase \(name)", sourceLocation: sourceLocation) { [tracker] in await tracker.phase.name == name }
    }

    func waitFor(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @Sendable () async -> Bool) async throws {
        if try await eventually(condition) {
            return
        }
        let phase = await tracker.phase.name
        Issue.record("timed out waiting for \(what); phase is \(phase), events: \(log.entries.filter { $0 != "tart list" })", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    func recorded() throws -> OnDemandRecord? {
        try store.read().runners.first { $0.vm == Self.vm }
    }

    func holdsSlot() async -> Bool {
        await slots.holders().contains(.onDemand(Self.vm))
    }

    /// The event log without the list calls that health checks and waits make.
    var events: [String] {
        log.entries.filter { $0 != "tart list" }
    }

    func index(_ event: String) throws -> Int {
        try #require(log.first(event), "no event \(event) in \(events)")
    }
}

private final class HealthFlag: Sendable {
    private let state = Mutex(true)

    var passes: Bool {
        state.withLock { $0 }
    }

    func fail() {
        state.withLock { $0 = false }
    }
}
