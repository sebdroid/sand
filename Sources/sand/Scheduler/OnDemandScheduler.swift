import Foundation
import Synchronization

// What an on-demand VM is built with: the same pieces Run gives a warm Runner.
struct OnDemandEnvironment: Sendable {
    let tart: Tart
    let imageRefresh: ImageRefreshCoordinator?
    let runnerVersionResolver: GitHubRunnerVersionResolver
    let runnerCache: RunnerCache
    let provisioner: GitHubProvisioner
    let guestDetector: GuestOSDetector
    var sshRetryDelays: [TimeInterval] = Runner.defaultSSHRetryDelays
    var sshWaitInterval: TimeInterval = Runner.defaultSSHWaitInterval
    var healthCheckProbeTimeout: TimeInterval = Runner.defaultHealthCheckProbeTimeout
    let logger: @Sendable (_ label: String) -> Logger
    var sshFiles: SSHFileStore? = nil
    var toolCacheBuilds: ToolCacheBuilds? = nil
    var toolCacheAttachment: ToolCacheAttachment = .flockOnly
}

// Reads every client's queue, runs the picker, boots and stops on-demand runners, and keeps their delays and
// backoffs. Decisions never wait on a poll: each client polls in its own task, and every new snapshot, runner
// event and tick runs the picker again with the latest snapshot of every client.
actor OnDemandScheduler: TrackedRunnerDelegate, RunnerObserver {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let tickInterval: Duration = .seconds(5)
    // A warm slot reports its next boot within a second of a run that exits 0, after deleting the VM.
    static let warmRestartLimit: Duration = .seconds(5)
    static let staleIntervals = 2.5
    static let shutdownDeleteLimit: Duration = .seconds(10)
    static let imageRetry: Duration = .seconds(60)
    static let pullRecheck: Duration = .seconds(30)
    static let delayReloadLimit: Duration = .seconds(600)
    static let backoffReloadLimit: Duration = .seconds(300)
    static let listLimit: Duration = .seconds(30)

    private struct Client {
        let source: JobDemandSource
        let routes: Set<Int>
        var polling = false
        var lastPollStart: ContinuousClock.Instant?
        var snapshot: DemandSnapshot?
        var poked = false
        var wants = false
        var wantingSince: ContinuousClock.Instant?
        var staleWarned = false
    }

    private struct Tracked {
        let tracker: TrackedRunner
        let routeIndex: Int?
        let client: Int?
        let job: QueuedJob?
        let scope: RunnerScope
        let startedAt: ContinuousClock.Instant
        var view: TrackedRunnerView
        var take: JobTake?
        var jobTaken = false
        var stopRequested = false
        // What an idle stop charged, given back if the runner turns out busy after all.
        var idleStopCost: IdleStopCost?
        var ticking = false
        // A recorded VM missing at start may still appear from a clone a killed sand left running.
        var holdUntil: ContinuousClock.Instant?
        // A record whose App the config no longer names: nothing is sent, deleted or destroyed for it.
        var appMissing = false
        var appErrorAt: ContinuousClock.Instant?
        var drainRemovingSince: ContinuousClock.Instant?
        var drainRemovalGivenUp = false
        // The memory and cores the runner's VM holds in the ledger.
        var memoryMb = 0
        var cores = 0
        // Its reports to the park book; none for a runner a sand before this one started.
        var ticket: ParkTicket?
    }

    private struct IdleStopCost {
        var wasted: (key: BootDelayKey, before: BootDelay?, after: BootDelay)?
        var typeFailure: (before: Backoff?, after: Backoff)?
    }

    private struct WarmState {
        let info: WarmRunnerInfo
        var phase: RunnerPhase = .gone
        var since: ContinuousClock.Instant
        var bootedAt: ContinuousClock.Instant
        var restartingSince: ContinuousClock.Instant?
        var runnerName: String?
        var take: JobTake?
    }

    // A job whose recheck was not `queued` waits for a poll of its client that started after the recheck, and
    // for at least one poll interval, so the picker does not choose it again in a loop of rechecks.
    private struct RecheckMark {
        let client: Int
        let recheckedAt: ContinuousClock.Instant
        let earliest: ContinuousClock.Instant
        let reason: String
        var pollSeen = false
    }

    private let routes: [ScheduledRoute]
    private let routesByIndex: [Int: ScheduledRoute]
    private let apps: Set<AppIdentity>
    private let typeNames: [TypeKey: String]
    private let slots: MacOSSlots
    // nil while host.memory is unlimited.
    private let memory: MemoryBudget?
    // nil while host.memory.liveCheck is off or host.memory is unlimited.
    private let hostLive: HostLive?
    // Why the core budget is what it is, for reasons.
    private let coreSource: String
    // nil while host.disk is unlimited.
    private let hostDisk: HostDisk?
    private var pullsRefused: Set<String> = []
    private let records: OnDemandRecords
    private let registrations: RunnerRegistrations
    private let environment: OnDemandEnvironment
    private let parks: TypeParks?

    nonisolated var sshFiles: SSHFileStore? {
        environment.sshFiles
    }
    private let topLevelPollInterval: Duration
    private let clock: DemandClock
    private let sleep: Sleep
    private let jitter: @Sendable () -> Double
    private let listLimit: Duration
    private let reportLimit: Duration
    private let logger: Logger
    // Set by the shutdown: true when it cut off a runner's job.
    private(set) var cutJobsAtShutdown = false

    private var clients: [Client]
    private var runners: [String: Tracked] = [:]
    private var warmRunners: [String: WarmState] = [:]
    // A runner that ended keeps holding a job for its take, since GitHub can still list that job as queued.
    private var endedTakes: [(runner: PickerRunner, client: Int?)] = []
    private var marks: [Int: RecheckMark] = [:]
    private var scopeHolds: [ScopeKey: (until: ContinuousClock.Instant, reason: String)] = [:]
    private(set) var bootDelays: [BootDelayKey: BootDelay] = [:]
    private(set) var typeBackoffs: [TypeKey: Backoff] = [:]
    private(set) var registrationBackoffs: [RegistrationKey: Backoff] = [:]
    private(set) var refusedRoutes: [Int: String] = [:]
    private var warnedWithoutMarker: Set<TypeKey> = []
    private var lastWaiting: [Int: String] = [:]
    private var guests: [Int: GuestOS] = [:]
    private var imageReady: Set<String> = []
    private var imagesPrepared: Set<String> = []
    // Images that left Tart's cache after they were ready, until a pull of their own shows their size again.
    private var pulledAgain: Set<String> = []
    private var nextPrepare: [String: ContinuousClock.Instant] = [:]
    private var imagesToPrepare: [Config.VMSource] = []
    private var imageWaits: [PickerDecision.ImageWait] = []
    private var preparerTask: Task<Void, Never>?
    private var pollTasks: [Int: Task<Void, Never>] = [:]
    private var loaded = false
    private var stepping = false
    private var stepAgain = false
    private var shuttingDown = false
    private var draining = false
    private var drainPurpose = DrainPurpose.reload
    private var cleanedUp = false
    private var shutdownTask: Task<Void, Never>?
    private var lastForeignCheck: ContinuousClock.Instant?
    private var warnedForeignSizes: Set<String> = []
    private var builderTask: Task<Void, Never>?

    init(
        routes: [ScheduledRoute],
        clients: [JobDemandSource],
        warmRunners: [WarmRunnerInfo] = [],
        registrations: RunnerRegistrations,
        apps: Set<AppIdentity>? = nil,
        records: OnDemandRecords,
        slots: MacOSSlots,
        memory: MemoryBudget? = nil,
        hostLive: HostLive? = nil,
        hostDisk: HostDisk? = nil,
        coreSource: String = "",
        environment: OnDemandEnvironment,
        parks: TypeParks? = nil,
        topLevelPollInterval: Duration,
        clock: DemandClock = .system,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0..<BootPacing.jitterLimit) },
        listLimit: Duration = OnDemandScheduler.listLimit,
        reportLimit: Duration = RunnerControl.reportLimit,
        logger: Logger
    ) {
        self.routes = routes
        routesByIndex = Dictionary(routes.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        typeNames = Dictionary(routes.map { ($0.type, $0.typeName) }, uniquingKeysWith: { first, _ in first })
        self.apps = apps ?? Set(routes.map { AppIdentity(apiURL: $0.apiURL, app: $0.app) })
        self.clients = clients.map { Client(source: $0, routes: Set($0.routes.map(\.index))) }
        let start = clock.instant()
        for info in warmRunners {
            self.warmRunners[info.vm] = WarmState(info: info, since: start, bootedAt: start)
        }
        self.registrations = registrations
        self.records = records
        self.slots = slots
        self.memory = memory
        self.hostLive = hostLive
        self.hostDisk = hostDisk
        self.coreSource = coreSource
        self.environment = environment
        self.parks = parks
        self.topLevelPollInterval = topLevelPollInterval
        self.clock = clock
        self.sleep = sleep
        self.jitter = jitter
        self.listLimit = listLimit
        self.reportLimit = reportLimit
        self.logger = logger
    }

    var pollsInFlight: Int {
        clients.filter(\.polling).count
    }

    // No poll and no pass under way.
    var settled: Bool {
        pollsInFlight == 0 && !stepping
    }

    var runnerPhases: [String: RunnerPhase] {
        runners.mapValues(\.view.phase)
    }

    var runnerCores: [String: Int] {
        runners.mapValues(\.cores)
    }

    // MARK: Running

    // Cleanup of recorded runners starts here, in parallel and without holding up the warm runners. Without a
    // served on-demand route, run returns once every record it can act on is resolved.
    func run() async {
        await loadIfNeeded()
        await startCleanup()
        let servesOnDemand = routes.contains { $0.served && $0.onDemand }
        while !Task.isCancelled, !shuttingDown {
            await tick()
            if !servesOnDemand, runners.values.allSatisfy(\.appMissing) {
                return
            }
            do {
                try await sleep(nextWake())
            } catch {
                break
            }
        }
        // Unstructured, so the cancellation that ended the loop does not cancel the shutdown's requests.
        let shutdown = Task { await self.shutdown() }
        await shutdown.value
    }

    // A second call waits for the first. A stop of sand run passes its own deadline, so that warm and on-demand
    // runners report their jobs in the same window.
    func shutdown(reportBy deadline: ContinuousClock.Instant? = nil) async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        let deadline = deadline ?? .now + reportLimit
        let task = Task { await self.performShutdown(reportBy: deadline) }
        shutdownTask = task
        await task.value
    }

    func tick() async {
        guard !shuttingDown else {
            return
        }
        await loadIfNeeded()
        let now = clock.instant()
        await records.flush()
        prepareImages(now: now)
        scopeHolds = scopeHolds.filter { $0.value.until > now }
        for vm in runners.keys {
            tickRunner(vm)
        }
        repeatMissingApps(now: now)
        await checkForeignVMs(now: now)
        await step()
    }

    func step() async {
        guard !shuttingDown else {
            return
        }
        if stepping {
            stepAgain = true
            return
        }
        stepping = true
        repeat {
            stepAgain = false
            await pass()
        } while stepAgain && !shuttingDown
        stepping = false
    }

    // MARK: Draining

    // While draining, nothing boots and every runner that holds no job is stopped by the usual rule.
    func beginDrain(purpose: DrainPurpose = .reload) {
        draining = true
        drainPurpose = purpose
        requestStep()
    }

    func endDrain() {
        draining = false
        for vm in runners.keys {
            runners[vm]?.drainRemovingSince = nil
            runners[vm]?.drainRemovalGivenUp = false
        }
        requestStep()
    }

    // For a reload, quiet once only the records a normal shutdown leaves for the next start are left. A removal GitHub
    // has not confirmed within the limit is one of those: the restart's shutdown tries it once more and keeps the
    // record. A drain to stop also waits for the records the start cleanup has not taken up yet and for a record held
    // while its clone may still appear, since their VMs can be running jobs, and counts the records whose App the
    // config no longer names, which nothing in this process acts on.
    func drainStatus() async -> DrainStatus {
        let now = clock.instant()
        let stop = drainPurpose == .stop
        var status = DrainStatus()
        if stop, !cleanedUp, await records.state.runners.contains(where: { runners[$0.vm] == nil }) {
            status.stopping += 1
        }
        for (vm, tracked) in runners {
            if tracked.appMissing {
                status.leftBehind += stop ? 1 : 0
                continue
            }
            if let holdUntil = tracked.holdUntil, now < holdUntil {
                status.stopping += stop ? 1 : 0
                continue
            }
            if tracked.view.phase != .removing {
                runners[vm]?.drainRemovingSince = nil
                runners[vm]?.drainRemovalGivenUp = false
            }
            switch tracked.view.phase {
            case .gone, .vmGone:
                continue
            case .busy, .kept:
                status.onDemandJobs += 1
            case .removing:
                let since = tracked.drainRemovingSince ?? now
                runners[vm]?.drainRemovingSince = since
                if now - since < Drain.removalLimit {
                    status.waitingForGitHub += 1
                    continue
                }
                status.leftBehind += stop ? 1 : 0
                if !tracked.drainRemovalGivenUp {
                    runners[vm]?.drainRemovalGivenUp = true
                    logger.warning("\(drainPurpose.name): GitHub has not confirmed the removal of \(vm) for \(DoctorJobs.describe(Drain.removalLimit)); \(drainPurpose.shutdown) tries once more and keeps its record")
                }
            case .chosen, .cloning, .booting, .registering, .starting, .listening, .destroying:
                status.stopping += 1
            }
        }
        return status
    }

    // MARK: Events

    func runner(_ vm: String, reported report: RunnerReport) async {
        guard let tracked = runners[vm] else {
            return
        }
        let route = tracked.routeIndex.flatMap { routesByIndex[$0] }
        switch report {
        case .phase(let phase):
            setView(vm, TrackedRunnerView(phase: phase, record: tracked.view.record))
            let cost = tracked.idleStopCost
            if phase == .busy || phase == .destroying || phase == .vmGone {
                runners[vm]?.idleStopCost = nil
            }
            if phase == .gone {
                if let routeIndex = tracked.routeIndex, let take = tracked.take, take.until >= clock.instant() {
                    endedTakes.append((pickerRunner(vm, tracked, routeIndex: routeIndex, phase: .gone), tracked.client))
                }
                runners[vm] = nil
                await hostDisk?.forget(vm)
                if let client = tracked.client {
                    clients[client].poked = true
                }
            }
            if phase == .busy {
                await tracked.ticket?.succeeded("took a job")
                if let cost, let route {
                    await refund(cost, route: route, vm: vm)
                }
            }
        case .rechecked(let answer):
            if let job = tracked.job, let client = tracked.client {
                let now = clock.instant()
                let reason = Self.describe(answer)
                logger.info("no boot for job \(job.id): \(reason)")
                marks[job.id] = RecheckMark(client: client, recheckedAt: now, earliest: now + clients[client].source.pollInterval, reason: reason)
                if case .held(let hold) = answer, let route {
                    holdScope(ScopeKey(apiURL: route.apiURL, scope: tracked.scope), hold)
                }
            }
        case let .typeFailed(error, counts):
            if let route {
                await typeFailed(route.type, error: error)
            }
            _ = await tracked.ticket?.failed(error, counts: counts)
        case .pullRefused(let line):
            // The image left Tart's cache and the disk has no room to pull it: the preparer tries again, and the
            // route's jobs wait for it as for a first pull.
            if let route {
                let key = Tart.normalizeOCI(route.source.resolvedSource)
                if pullsRefused.insert(key).inserted {
                    logger.info(line)
                }
                imageReady.remove(key)
                imagesPrepared.remove(key)
                nextPrepare[key] = clock.instant() + Self.pullRecheck
            }
        case .refused(let refusal):
            if let route, refusedRoutes[route.index] == nil {
                refusedRoutes[route.index] = refusal.localizedDescription
                logger.error("\(refusal.localizedDescription); \(route.title) boots no on-demand VM until the config is reloaded or sand restarts, and its jobs stay queued")
            }
        case .markerSeen:
            if let route {
                await clearTypeBackoff(route.type, by: vm)
            }
            await tracked.ticket?.succeeded("printed Listening for Jobs")
        case .listeningWithoutMarker:
            if let route, warnedWithoutMarker.insert(route.type).inserted {
                logger.warning("run.sh on \(vm) printed no 'Listening for Jobs' within 2m; idle time counts from now")
            }
        case .registrationFailed(let error):
            if let route {
                await registrationFailed(registrationKey(route, tracked.scope), error: error)
            }
        case .registered:
            if let route {
                await clearRegistrationBackoff(registrationKey(route, tracked.scope))
            }
        case .scopeHeld(let hold):
            if let route {
                holdScope(ScopeKey(apiURL: route.apiURL, scope: tracked.scope), hold)
            }
        case .finishedJob:
            if let route {
                await clearBootDelays(route, by: vm)
            }
        }
        requestStep()
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        guard var warm = warmRunners[vm] else {
            return
        }
        let now = clock.instant()
        let route = routesByIndex[warm.info.routeIndex]
        switch phase {
        case .booting:
            warm.phase = .booting
            warm.since = now
            warm.bootedAt = now
            warm.restartingSince = nil
            warm.runnerName = nil
        case .started(let runnerName):
            warm.phase = .starting
            warm.since = now
            warm.runnerName = runnerName
        case .listening:
            warm.phase = .listening(since: now, fromMarker: true)
        case .busy:
            warm.phase = .busy
            warm.take = namedBusy(warm.runnerName) ? nil : JobTake(at: now, until: now + pollInterval(route: warm.info.routeIndex), bootedForJob: nil)
        case .finished(_, let exitCode):
            warm.phase = .gone
            warm.restartingSince = exitCode == 0 ? now : nil
            for index in clients.indices where clients[index].routes.contains(warm.info.routeIndex) {
                clients[index].poked = true
            }
        }
        warmRunners[vm] = warm
        if let route {
            switch phase {
            case .listening:
                await clearTypeBackoff(route.type, by: vm)
            case .finished(true, 0):
                await clearBootDelays(route, by: vm)
            default:
                break
            }
        }
        requestStep()
    }

    // MARK: The picker pass

    private func pass() async {
        await loadIfNeeded()
        for vm in Array(runners.keys) {
            guard let tracker = runners[vm]?.tracker else {
                continue
            }
            setView(vm, await tracker.view)
        }
        let free = await slots.freeForOnDemand()
        let holders = await slots.holders()
        let memoryView = await memory?.view()
        let live = memoryView == nil ? nil : await hostLive?.ceiling(warm: false)
        if let hostDisk {
            let booting = Set(runners.filter { [.chosen, .cloning, .booting, .registering, .starting].contains($0.value.view.phase) }.keys)
            await hostDisk.syncOnDemand(booting: booting, alive: Set(runners.keys))
        }
        let diskView = await hostDisk?.view(runnerCaches: routes.filter(\.served).map(\.runnerConfig.vm.runnerCacheFolder))
        let canRecord = await records.canRecord
        let parked = await parks?.all() ?? [:]
        guard !shuttingDown else {
            return
        }
        let now = clock.instant()
        marks = marks.filter { !$0.value.pollSeen || $0.value.earliest > now }
        endedTakes.removeAll { $0.runner.take.map { $0.until < now } ?? true }
        let pickerRoutes = routes.map { pickerRoute($0, parked: parked) }
        var jobs: [PickerJob] = []
        var jobClients: [Int: Int] = [:]
        var busyNames = Set<String>()
        var blocked: [ScopeKey: String] = [:]
        for (index, client) in clients.enumerated() {
            guard let snapshot = client.snapshot else {
                continue
            }
            let apiURL = client.source.host.apiURL
            for job in snapshot.jobs where jobClients[job.job.id] == nil {
                jobClients[job.job.id] = index
                jobs.append(PickerJob(job: job.job, apiURL: apiURL, match: job.match, servingRoutes: job.servingRoutes, polledAt: job.observedAt))
            }
            busyNames.formUnion(snapshot.busyRunnerNames.map { $0.lowercased() })
            for installation in snapshot.installations {
                guard let reason = Self.describe(installation.state) else {
                    continue
                }
                for scope in installation.scopes {
                    blocked[ScopeKey(apiURL: apiURL, scope: scope.lowercased)] = reason
                }
            }
        }
        for (key, hold) in scopeHolds where hold.until > now {
            blocked[key] = hold.reason
        }
        let pickerRunners = runners.compactMap { vm, tracked in tracked.routeIndex.map { pickerRunner(vm, tracked, routeIndex: $0) } }
            + endedTakes.map(\.runner)
            + warmRunners.values.compactMap { warmRunner($0, now: now) }
        if draining {
            updatePolling(now: now, routes: pickerRoutes, runners: pickerRunners, freeSlots: free)
            applyDrainStops(now: now)
            return
        }
        let input = PickerInput(
            now: now,
            date: clock.date(),
            routes: pickerRoutes,
            jobs: jobs,
            runners: pickerRunners,
            macOSHolders: holders,
            freeMacOSSlots: free,
            bootDelays: bootDelays,
            typeBackoffs: typeBackoffs,
            registrationBackoffs: registrationBackoffs,
            blockedScopes: blocked,
            notBefore: marks.mapValues { (until: $0.pollSeen ? $0.earliest : now + .seconds(86_400), reason: $0.reason) },
            busyRunnerNames: busyNames,
            canRecord: canRecord,
            memory: memoryView.flatMap { view in
                guard self.memory?.limitsMemory == true else {
                    return nil
                }
                var memory = PickerMemory(view, ceilingMb: live?.mb, outsideMb: live?.outsideMb)
                memory.reserveMb = hostLive?.limit.reserveMb ?? 0
                return memory
            },
            disk: diskView,
            cores: memoryView.flatMap { PickerCores($0, source: coreSource) }
        )
        let decision = Picker.pick(input)
        imageWaits = decision.imageWaits
        updatePolling(now: now, routes: pickerRoutes, runners: pickerRunners, freeSlots: free)
        logWaiting(decision.waiting)
        await applyStops(decision.stops)
        await applyBoots(decision.boots, jobClients: jobClients)
        if decision.boots.isEmpty, decision.waiting.allSatisfy(\.parked) {
            await startToolCacheBuild()
        }
    }

    // Only in a pass that boots nothing while no job waits, other than for a parked type, and only in a slot nobody
    // holds, so a build never keeps a job from a slot. A facts boot of an image a first build waits for comes first. A
    // build's base is a served macOS route that takes the cache, of an image baseSources names, in the order it names
    // them, then in config order.
    private func startToolCacheBuild() async {
        guard let builds = environment.toolCacheBuilds, builderTask == nil, !draining, !shuttingDown else {
            return
        }
        for source in await builds.factsWanted {
            guard let route = await firstReady(routes.filter { $0.source.resolvedSource == source.resolvedSource }) else {
                continue
            }
            let vm = ImageFactsBoot.vmName(source)
            guard await takeBuilder(vm, route: route) else {
                return
            }
            let base = route.runnerConfig
            builderTask = Task {
                await builds.factsBoot(base: base)
                await self.builderFinished(vm)
            }
            return
        }
        for image in await builds.readyImages {
            var chosen: ScheduledRoute?
            for source in await builds.baseSources(image) {
                let takers = routes.filter { route in
                    route.source.resolvedSource == source && route.runnerConfig.vm.resolvedToolCaches.contains { $0.builds && $0.image == image }
                }
                if let route = await firstReady(takers) {
                    chosen = route
                    break
                }
            }
            guard let route = chosen else {
                continue
            }
            let vm = ToolCacheBuildSpec.builderVM(image: image)
            guard await takeBuilder(vm, route: route) else {
                return
            }
            guard let claim = await builds.claim(image: image, by: vm) else {
                await releaseBuilderHolds(vm)
                return
            }
            let base = route.runnerConfig
            builderTask = Task {
                await builds.build(claim, base: base, slot: "in a free macOS slot")
                await self.builderFinished(vm)
            }
            return
        }
    }

    // A builder or a facts boot pulls nothing inside the slot it takes. An on-demand route's image is ready once this
    // scheduler has prepared it; a warm route's image, which its runner pulls, once Tart lists it.
    private func firstReady(_ candidates: [ScheduledRoute]) async -> ScheduledRoute? {
        for route in candidates where route.served && countsAsMacOS(route) {
            if route.source.type == .local || imageReady.contains(Tart.normalizeOCI(route.source.resolvedSource)) {
                return route
            }
            if !route.onDemand, (try? await environment.tart.hasOCI(source: route.source.resolvedSource)) == true {
                return route
            }
        }
        return nil
    }

    private func takeBuilder(_ vm: String, route: ScheduledRoute) async -> Bool {
        guard await slots.takeBuilder(vm) else {
            return false
        }
        guard await takeBuilderHolds(vm, route: route) else {
            await slots.release(.builder(vm))
            return false
        }
        return true
    }

    // The builder boots from the route's VM, so it takes what an on-demand boot of the route would: its memory and
    // cores in the ledger, room beside what is in use outside sand's guests, and a boot allowance on disk, kept until
    // the build ends: admitted as warm, since the pass drops the allowances of on-demand boots no longer booting.
    private func takeBuilderHolds(_ vm: String, route: ScheduledRoute) async -> Bool {
        if let memory {
            var mb = 0
            if memory.limitsMemory {
                guard case .known(let size, _) = environment.guestDetector.memoryMb(for: route.runnerConfig.vm) else {
                    return false
                }
                mb = MemoryLimit.counted(size)
                if let live = await hostLive?.ceiling(warm: false), live.outsideMb != nil {
                    let view = await memory.view()
                    guard mb <= view.freeMb - (view.budgetMb - live.mb) else {
                        return false
                    }
                }
            }
            let cores = memory.coreBudget == nil ? 0 : environment.guestDetector.cpuCount(for: route.runnerConfig.vm) ?? 0
            guard await memory.takeOnDemand(vm, mb: mb, cores: cores) else {
                return false
            }
        }
        if let hostDisk, await hostDisk.admitBoot(vm, warm: true) != .fits {
            await memory?.release(.onDemand(vm))
            return false
        }
        return true
    }

    private func releaseBuilderHolds(_ vm: String) async {
        await slots.release(.builder(vm))
        await memory?.release(.onDemand(vm))
        await hostDisk?.forget(vm)
    }

    private func builderFinished(_ vm: String) async {
        await releaseBuilderHolds(vm)
        builderTask = nil
        requestStep()
    }

    // The take is noted with the first view that shows busy, so no pass sees one without the other, unless a
    // snapshot already names the runner busy.
    private func setView(_ vm: String, _ view: TrackedRunnerView) {
        guard let tracked = runners[vm] else {
            return
        }
        runners[vm]?.view = view
        if view.phase == .busy, !tracked.jobTaken {
            runners[vm]?.jobTaken = true
            guard !namedBusy(tracked.view.record.runnerName) else {
                return
            }
            let now = clock.instant()
            let interval = tracked.client.map { clients[$0].source.pollInterval } ?? topLevelPollInterval
            runners[vm]?.take = JobTake(at: now, until: now + interval, bootedForJob: tracked.job?.id)
        }
    }

    private func namedBusy(_ runnerName: String?) -> Bool {
        guard let name = runnerName?.lowercased() else {
            return false
        }
        return clients.contains { $0.snapshot?.busyRunnerNames.contains { $0.lowercased() == name } ?? false }
    }

    private func pickerRunner(_ vm: String, _ tracked: Tracked, routeIndex: Int, phase: RunnerPhase? = nil) -> PickerRunner {
        var runner = PickerRunner(
            id: vm,
            routeIndex: routeIndex,
            runnerName: tracked.view.record.runnerName,
            scope: tracked.view.record.scope,
            // A runner whose stop is under way serves no job, though one still registering stays in that phase.
            phase: phase ?? (tracked.stopRequested && tracked.view.phase.canTakeJob ? .removing : tracked.view.phase),
            warm: false,
            bootedFor: tracked.job.map { BootDelayKey(routeIndex: routeIndex, labels: $0.labels) },
            startedAt: tracked.startedAt,
            take: tracked.take
        )
        runner.memoryMb = tracked.memoryMb
        runner.cores = tracked.cores
        return runner
    }

    private func pickerRoute(_ route: ScheduledRoute, parked: [ParkUnit: Park]) -> PickerRoute {
        let key = Tart.normalizeOCI(route.source.resolvedSource)
        // Read in every pass, so a pull that changes an image's size is seen at once.
        let size = memory == nil ? nil : environment.guestDetector.memoryMb(for: route.runnerConfig.vm)
        if size == .notPulled, imageReady.contains(key), !pulledAgain.contains(key) {
            // Tart prunes its OCI cache by itself when a clone or a pull needs room, and `tart prune` does it by hand.
            logger.info("image \(route.source.resolvedSource) is no longer in Tart's cache; pulling it again")
            imageReady.remove(key)
            imagesPrepared.remove(key)
            nextPrepare[key] = nil
            pulledAgain.insert(key)
        } else if case .known = size {
            pulledAgain.remove(key)
        }
        let imageReady = route.source.type == .local || imageReady.contains(key)
        var picked = PickerRoute(
            index: route.index,
            title: route.title,
            typeName: route.typeName,
            serverName: route.serverName,
            image: route.source.resolvedSource,
            apiURL: route.apiURL,
            type: route.type,
            server: route.server,
            countsAsMacOS: countsAsMacOS(route),
            served: route.served,
            onDemand: route.onDemand,
            imageReady: imageReady,
            warm: route.warm,
            maxRunners: route.maxRunners,
            typeMaxRunners: route.typeMaxRunners,
            serverMaxRunners: route.serverMaxRunners,
            idleTimeout: route.idleTimeout,
            refused: refusedRoutes[route.index]
        )
        picked.runnerCache = route.runnerConfig.vm.runnerCacheFolder
        if let park = parked[route.parkUnit] {
            picked.parked = PickerPark(subject: "type \(route.typeName)", failures: park.failures, lastError: park.lastError, until: park.until)
        } else if let park = parked[route.listenUnit] {
            let subject = "type \(route.typeName)" + (route.serverName.map { " on \($0)" } ?? "")
            picked.parked = PickerPark(subject: subject, failures: park.failures, lastError: park.lastError, until: park.until)
        }
        if memory?.coreBudget != nil {
            picked.cores = environment.guestDetector.cpuCount(for: route.runnerConfig.vm)
        }
        switch size {
        case .known(let mb, _):
            picked.memoryMb = MemoryLimit.counted(mb)
        case .notPulled:
            // Still missing after a pull of its own, so the file is not where Tart keeps it.
            if imageReady {
                picked.memoryUnreadable = environment.guestDetector.configURL(for: route.source)?.path ?? route.source.resolvedSource
            }
        case .unreadable(let path):
            picked.memoryUnreadable = path
        case nil:
            break
        }
        return picked
    }

    // Unknown counts as macOS, and a guest once known is kept.
    private func countsAsMacOS(_ route: ScheduledRoute) -> Bool {
        if let guest = guests[route.index] {
            return guest != .linux
        }
        guard let guest = environment.guestDetector.guest(for: route.runnerConfig.vm) else {
            return true
        }
        guests[route.index] = guest
        return guest != .linux
    }

    // A warm runner is supply while it boots, starts or listens, and as chosen while it restarts after a run that exits
    // 0, which schedules no restart backoff, so a job GitHub releases at that run's end boots nothing. Otherwise between
    // two VMs it is passed only for a take that still holds. Its listener gets the same 2-minute fallback as an
    // on-demand one.
    private func warmRunner(_ warm: WarmState, now: ContinuousClock.Instant) -> PickerRunner? {
        var phase = warm.phase
        var startedAt = warm.bootedAt
        if phase == .starting, now - warm.since >= TrackedRunner.listeningFallback {
            phase = .listening(since: warm.since + TrackedRunner.listeningFallback, fromMarker: false)
        }
        if phase == .gone, let since = warm.restartingSince, now - since < Self.warmRestartLimit {
            phase = .chosen
            startedAt = since
        }
        guard phase != .gone || warm.take.map({ $0.until >= now }) == true else {
            return nil
        }
        return PickerRunner(
            id: warm.info.vm,
            routeIndex: warm.info.routeIndex,
            runnerName: warm.runnerName,
            scope: warm.info.scope,
            phase: phase,
            warm: true,
            bootedFor: nil,
            startedAt: startedAt,
            take: warm.take
        )
    }

    private func pollInterval(route index: Int) -> Duration {
        client(route: index).map { clients[$0].source.pollInterval } ?? topLevelPollInterval
    }

    private func client(route index: Int) -> Int? {
        clients.firstIndex { $0.routes.contains(index) }
    }

    // Every take that has not run out, with the client whose poll ends it.
    private func liveTakes(now: ContinuousClock.Instant) -> [(take: JobTake, client: Int?)] {
        let tracked = runners.values.compactMap { tracked in tracked.take.map { (take: $0, client: tracked.client) } }
        let warm = warmRunners.values.compactMap { warm in warm.take.map { (take: $0, client: client(route: warm.info.routeIndex)) } }
        let ended = endedTakes.compactMap { ended in ended.runner.take.map { (take: $0, client: ended.client) } }
        return (tracked + warm + ended).filter { $0.take.until >= now }
    }

    private func logWaiting(_ waiting: [PickerDecision.Waiting]) {
        var current: [Int: String] = [:]
        for entry in waiting {
            let identity = entry.key ?? entry.reason
            current[entry.jobID] = identity
            if lastWaiting[entry.jobID] == identity {
                logger.debug("job \(entry.jobID): \(entry.reason)")
            } else {
                logger.info("job \(entry.jobID): \(entry.reason)")
            }
        }
        lastWaiting = current
    }

    // MARK: Stops and boots

    private func applyStops(_ stops: [PickerDecision.Stop]) async {
        for stop in stops {
            guard let tracked = runners[stop.runnerID], !tracked.stopRequested else {
                continue
            }
            runners[stop.runnerID]?.stopRequested = true
            logger.info(stop.reason)
            if stop.kind != .notNeeded, let route = tracked.routeIndex.flatMap({ routesByIndex[$0] }) {
                var cost = IdleStopCost()
                if let job = tracked.job, let client = tracked.client, clients[client].snapshot?.jobs.contains(where: { $0.job.id == job.id }) == true {
                    let key = BootDelayKey(routeIndex: route.index, labels: job.labels)
                    let before = bootDelays[key]
                    cost.wasted = (key, before, await wastedBoot(key, route: route))
                }
                if case .listening(_, false) = tracked.view.phase {
                    let before = typeBackoffs[route.type]
                    cost.typeFailure = (before, await typeFailed(route.type, error: "removed idle after run.sh printed no 'Listening for Jobs'"))
                }
                runners[stop.runnerID]?.idleStopCost = cost
            }
            let tracker = tracked.tracker
            Task {
                await tracker.stop()
                await self.stopFinished(stop.runnerID)
            }
        }
    }

    // No idle stop cost: a drain is no wasted boot and no failure of the type.
    private func applyDrainStops(now: ContinuousClock.Instant) {
        var stopped = 0
        for (vm, tracked) in runners where !tracked.stopRequested && !tracked.appMissing && tracked.holdUntil.map({ now >= $0 }) ?? true {
            switch tracked.view.phase {
            case .chosen, .cloning, .booting, .registering, .starting, .listening:
                break
            default:
                continue
            }
            runners[vm]?.stopRequested = true
            stopped += 1
            let tracker = tracked.tracker
            Task {
                await tracker.stop()
                await self.stopFinished(vm)
            }
        }
        if stopped > 0 {
            logger.info("\(drainPurpose.name): stopping \(stopped) idle or booting on-demand runners")
        }
    }

    // A stop that found the runner busy with something else leaves it to the next pass.
    private func stopFinished(_ vm: String) async {
        guard let tracker = runners[vm]?.tracker else {
            return
        }
        let phase = await tracker.phase
        if phase == .starting || phase.idleSince != nil {
            runners[vm]?.stopRequested = false
            if let cost = runners[vm]?.idleStopCost, let route = runners[vm]?.routeIndex.flatMap({ routesByIndex[$0] }) {
                runners[vm]?.idleStopCost = nil
                await refund(cost, route: route, vm: vm)
            }
        }
    }

    private func applyBoots(_ boots: [PickerDecision.Boot], jobClients: [Int: Int]) async {
        guard !boots.isEmpty else {
            return
        }
        let listed: [Tart.ListedVM]
        do {
            listed = try await listCountingForeign()
        } catch {
            logger.warning("not booting: cannot list VMs to pick a free name: \(String(describing: error))")
            return
        }
        let recorded = await records.state.runners.map(\.vm)
        var taken = Set((listed.map(\.name) + recorded + Array(runners.keys)).map { $0.lowercased() })
        for boot in boots {
            guard !shuttingDown, let route = routesByIndex[boot.routeIndex], let client = jobClients[boot.job.id] else {
                continue
            }
            let vm = Self.vmName(prefix: route.typeName, taken: taken)
            if boot.usesMacOSSlot, !(await slots.takeOnDemand(vm)) {
                continue
            }
            // The next pass explains the wait.
            if let memory, boot.memoryMb != nil || boot.cores != nil, !(await memory.takeOnDemand(vm, mb: boot.memoryMb ?? 0, cores: boot.cores ?? 0)) {
                if boot.usesMacOSSlot {
                    await slots.release(.onDemand(vm))
                }
                continue
            }
            if let hostDisk, await hostDisk.admitBoot(vm, warm: false, runnerCache: route.runnerConfig.vm.runnerCacheFolder) != .fits {
                if boot.usesMacOSSlot {
                    await slots.release(.onDemand(vm))
                }
                await memory?.release(.onDemand(vm))
                continue
            }
            taken.insert(vm.lowercased())
            logger.info("\(boot.reason); VM \(vm)")
            await start(vm: vm, route: route, boot: boot, client: client)
        }
    }

    // The lowest number free across this process, the state file and Tart, since sand never deletes a VM it did not record.
    static func vmName(prefix: String, taken: Set<String>) -> String {
        var number = 1
        while taken.contains("\(prefix)-od\(number)".lowercased()) {
            number += 1
        }
        return "\(prefix)-od\(number)"
    }

    private func start(vm: String, route: ScheduledRoute, boot: PickerDecision.Boot, client index: Int) async {
        let source = clients[index].source
        let date = clock.date()
        let hostLogger = environment.logger("host.\(vm)")
        let tart = Tart(processRunner: environment.tart.processRunner, logger: environment.logger("tart.\(vm)"), pullGate: hostDisk)
        let control = RunnerControl(vm: vm, logger: hostLogger)
        let record = OnDemandRecord(
            vm: vm,
            route: route.label,
            type: route.typeName,
            guest: boot.usesMacOSSlot ? GuestOS.macos.rawValue : GuestOS.linux.rawValue,
            apiURL: route.apiURL,
            app: route.app,
            scope: boot.scope,
            runnerName: nil,
            runnerId: nil,
            phase: "chosen",
            registrationGone: false,
            createdAt: date,
            phaseSince: date
        )
        let tracker = TrackedRunner(
            record: record,
            phase: .chosen,
            recordWritten: false,
            slot: boot.usesMacOSSlot ? .onDemand(vm) : nil,
            slots: slots,
            records: records,
            registrations: registrations,
            teardown: VMTeardown(tart: tart, logger: hostLogger, sshFiles: environment.sshFiles, runnerTrees: environment.runnerCache.trees),
            control: control,
            delegate: self,
            clock: clock,
            retryInterval: source.pollInterval,
            memoryHolder: memory != nil && (boot.memoryMb != nil || boot.cores != nil) ? .onDemand(vm) : nil,
            memory: memory,
            logger: hostLogger
        )
        let destroyer = VMDestroyer(tart: tart, logger: hostLogger, sshFiles: environment.sshFiles, runnerTrees: environment.runnerCache.trees)
        let lifecycle = VMLifecycle(
            tart: tart,
            config: route.runnerConfig,
            imageRefresh: environment.imageRefresh?.refreshes(route.source) == true ? environment.imageRefresh : nil,
            runnerVersionResolver: environment.runnerVersionResolver,
            runnerCache: environment.runnerCache,
            guestDetector: environment.guestDetector,
            coordinator: VMShutdownCoordinator(destroyer: destroyer, logger: hostLogger),
            control: control,
            toolCache: ToolCacheDisk(detector: environment.guestDetector, attachment: environment.toolCacheAttachment),
            sshRetryDelays: environment.sshRetryDelays,
            sshWaitInterval: environment.sshWaitInterval,
            healthCheckProbeTimeout: environment.healthCheckProbeTimeout,
            logger: hostLogger,
            vmLogger: environment.logger("vm.\(vm)"),
            sshFiles: environment.sshFiles
        )
        let isOrganization: Bool
        if case .organization = boot.scope {
            isOrganization = true
        } else {
            isOrganization = false
        }
        let runner = OnDemandRunner(
            vm: vm,
            job: boot.job,
            demand: source,
            lifecycle: lifecycle,
            provisioner: environment.provisioner,
            registrations: registrations,
            // Repository runners always register in the default group.
            registration: OnDemandRegistration(
                apiURL: route.apiURL,
                app: route.app,
                scope: boot.scope,
                runnerGroup: isOrganization ? route.runnerGroup : nil,
                nameBase: route.nameBase,
                extraLabels: route.extraLabels
            ),
            events: tracker
        )
        runners[vm] = Tracked(
            tracker: tracker,
            routeIndex: route.index,
            client: index,
            job: boot.job,
            scope: boot.scope,
            startedAt: clock.instant(),
            view: TrackedRunnerView(phase: .chosen, record: record),
            memoryMb: memory == nil ? 0 : boot.memoryMb ?? 0,
            cores: memory == nil ? 0 : boot.cores ?? 0,
            ticket: parks.map { ParkTicket(parks: $0, unit: route.parkUnit, listenUnit: route.listenUnit, vm: vm) }
        )
        let task = Task { await runner.run() }
        await tracker.attach(task)
    }

    private func tickRunner(_ vm: String) {
        guard let tracked = runners[vm], !tracked.ticking, !tracked.appMissing, tracked.holdUntil.map({ clock.instant() >= $0 }) ?? true else {
            return
        }
        runners[vm]?.ticking = true
        let tracker = tracked.tracker
        Task {
            await tracker.tick()
            self.tickFinished(vm)
        }
    }

    private func tickFinished(_ vm: String) {
        runners[vm]?.ticking = false
    }

    // MARK: Polling

    // A client wants to poll when one of its served on-demand routes has room, or while any on-demand runner
    // here could still take a job, since stopping it needs fresh demand from every server. While draining nothing
    // boots, so only a runner that could hold a job, or whose removal waits out the veto window, needs a poll, and each
    // take still gets its poll 10 s after it, as `startPolls` says.
    private func updatePolling(now: ContinuousClock.Instant, routes pickerRoutes: [PickerRoute], runners pickerRunners: [PickerRunner], freeSlots: Int) {
        var counts = CapCounts()
        let byIndex = Dictionary(pickerRoutes.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        for route in pickerRoutes where route.warm > 0 {
            counts.add(route, route.warm)
        }
        for runner in pickerRunners where !runner.warm && runner.phase != .gone && runner.phase != .vmGone {
            if let route = byIndex[runner.routeIndex] {
                counts.add(route, 1)
            }
        }
        let comingUp = pickerRunners.contains { !$0.warm && $0.phase.canTakeJob }
        let watched = pickerRunners.contains { runner in
            switch runner.phase {
            case .starting, .listening, .removing, .busy:
                return !runner.warm
            default:
                return false
            }
        }
        for index in clients.indices {
            let wants = draining ? watched : comingUp || clients[index].routes.contains { routeIndex in
                guard let route = byIndex[routeIndex], route.served, route.onDemand else {
                    return false
                }
                if route.countsAsMacOS, freeSlots <= 0 {
                    return false
                }
                return counts.hasRoom(route)
            }
            clients[index].wants = wants
            checkStale(index, now: now)
        }
        startPolls(now: now)
    }

    // A take ends at the first poll that starts `takeSettle` after it, so its client polls then, whether or not it
    // wants to, instead of leaving the job to the take's `until`.
    private func startPolls(now: ContinuousClock.Instant) {
        let takes = liveTakes(now: now)
        for index in clients.indices where !clients[index].polling && !shuttingDown {
            let client = clients[index]
            let intervalPassed = client.lastPollStart.map { now - $0 >= client.source.pollInterval } ?? true
            let settlesATake = takes.contains { entry in
                let settles = entry.take.at + Picker.takeSettle
                return entry.client == index && now >= settles && client.lastPollStart.map { $0 < settles } ?? true
            }
            guard client.poked || (client.wants && intervalPassed) || settlesATake else {
                continue
            }
            clients[index].poked = false
            clients[index].polling = true
            clients[index].lastPollStart = now
            let source = client.source
            pollTasks[index] = Task {
                let snapshot = await source.poll()
                await self.received(snapshot, from: index, startedAt: now)
            }
        }
    }

    private func received(_ snapshot: DemandSnapshot, from index: Int, startedAt: ContinuousClock.Instant) async {
        clients[index].polling = false
        pollTasks[index] = nil
        guard !shuttingDown else {
            return
        }
        clients[index].snapshot = snapshot
        for (id, mark) in marks where mark.client == index && mark.recheckedAt <= startedAt {
            marks[id]?.pollSeen = true
        }
        if clients[index].staleWarned, let last = snapshot.lastSuccessfulPoll, last >= startedAt {
            clients[index].staleWarned = false
            logger.info("polls of \(snapshot.server) succeed again")
        }
        // A snapshot that names a runner busy shows where its job went, so the take ends for good, even once the job
        // finishes and the name leaves the next snapshot.
        let busy = Set(snapshot.busyRunnerNames.map { $0.lowercased() })
        let isBusy = { (name: String?) in name.map { busy.contains($0.lowercased()) } ?? false }
        for (vm, tracked) in runners where isBusy(tracked.view.record.runnerName) {
            runners[vm]?.take = nil
            let tracker = tracked.tracker
            Task { await tracker.seenBusy(takenAt: startedAt) }
        }
        for (vm, warm) in warmRunners where isBusy(warm.runnerName) {
            warmRunners[vm]?.take = nil
        }
        endedTakes.removeAll { isBusy($0.runner.runnerName) }
        await step()
    }

    // A pause because nothing could act never warns: the time counts only while the client wants to poll.
    private func checkStale(_ index: Int, now: ContinuousClock.Instant) {
        guard clients[index].wants else {
            clients[index].wantingSince = nil
            return
        }
        let since = clients[index].wantingSince ?? now
        clients[index].wantingSince = since
        let client = clients[index]
        let last = client.snapshot?.lastSuccessfulPoll
        guard !client.staleWarned, now - max(last ?? since, since) >= client.source.pollInterval * Self.staleIntervals else {
            return
        }
        clients[index].staleWarned = true
        let lastText = last.map { "last at \(DoctorJobs.clockTime(date(of: $0, now: now)))" } ?? "none since sand started"
        logger.warning("no successful poll of \(client.source.server) for \(DoctorJobs.describe(now - (last ?? since))) (\(lastText))")
    }

    private func nextWake() -> Duration {
        let now = clock.instant()
        var wake = Self.tickInterval
        for client in clients where client.wants && !client.polling {
            if let last = client.lastPollStart {
                wake = min(wake, last + client.source.pollInterval - now)
            }
        }
        // A take's poll starts when it can end the take, and a job the take held back is booted for when it runs out.
        for (take, _) in liveTakes(now: now) {
            let settles = take.at + Picker.takeSettle
            wake = min(wake, (settles > now ? settles : take.until) - now)
        }
        return max(wake, .milliseconds(100))
    }

    private nonisolated func requestStep() {
        Task { await self.step() }
    }

    // MARK: Foreign VMs and images

    // Running VMs this process did not start count against the slots, when macOS, and the memory of on-demand boots
    // only. Every boot lists them first, so a tick needs to list only to notice that a foreign VM ended, at most once
    // per tick.
    private func checkForeignVMs(now: ContinuousClock.Instant) async {
        guard countsForeignVMs, lastForeignCheck.map({ now - $0 >= Self.tickInterval }) ?? true else {
            return
        }
        var anyForeign = await slots.holders().contains { if case .foreign = $0 { true } else { false } }
        if !anyForeign, let memory {
            anyForeign = await memory.hasForeign
        }
        guard anyForeign else {
            return
        }
        lastForeignCheck = now
        do {
            _ = try await listCountingForeign()
        } catch {
            logger.warning("cannot list VMs to count the macOS slots: \(String(describing: error))")
        }
    }

    private var countsForeignVMs: Bool {
        routes.contains { $0.served && $0.onDemand && (memory != nil || countsAsMacOS($0)) }
    }

    private func listCountingForeign() async throws -> [Tart.ListedVM] {
        // Names held before or after the list both count, so a VM that ends while the list runs is not taken for foreign.
        let oursBefore = Set(runners.keys)
        let heldBefore = await heldNames()
        let listed = try await listVMs()
        guard countsForeignVMs else {
            return listed
        }
        let held = heldBefore.union(await heldNames())
        let ours = oursBefore.union(runners.keys).union(warmRunners.keys)
        let foreign = listed.filter { vm in vm.running && !held.contains(vm.name) && !ours.contains(vm.name) }
        await slots.setForeign(Set(foreign.filter { environment.guestDetector.guest(vmNamed: $0.name) != .linux }.map(\.name)))
        if let memory {
            var sizes: [String: Int] = [:]
            var cores: [String: Int] = [:]
            for vm in foreign {
                if memory.coreBudget != nil {
                    cores[vm.name] = environment.guestDetector.cpuCount(vmNamed: vm.name) ?? 0
                }
                if let mb = environment.guestDetector.memoryMb(vmNamed: vm.name) {
                    sizes[vm.name] = MemoryLimit.counted(mb)
                } else {
                    sizes[vm.name] = 0
                    if warnedForeignSizes.insert(vm.name).inserted {
                        logger.warning("cannot read the memory size of \(vm.name), which sand did not start; it is counted as 0")
                    }
                }
            }
            await memory.setForeign(sizes, cores: cores)
        }
        return listed
    }

    // tart list has no limit of its own, and a hung one must not stall the passes that retry deletes and teardowns.
    private func listVMs() async throws -> [Tart.ListedVM] {
        let tart = environment.tart
        let limit = listLimit
        return try await withThrowingTaskGroup(of: [Tart.ListedVM]?.self) { group in
            group.addTask {
                try await tart.list()
            }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            defer {
                group.cancelAll()
            }
            guard let first = try await group.next(), let listed = first else {
                throw ListTimeout(limit: limit)
            }
            return listed
        }
    }

    // The ledger leaves out the names it holds itself when it is told about foreign VMs.
    private func heldNames() async -> Set<String> {
        await slots.heldNames()
    }

    // Images are pulled one at a time outside any slot, so a first pull of a large image holds no slot. Every due
    // image already on the host is ready before the first pull starts, so no job waits for another image's pull.
    private func prepareImages(now: ContinuousClock.Instant) {
        guard preparerTask == nil, !shuttingDown else {
            return
        }
        let due = dueImages(now: now)
        guard !due.isEmpty else {
            return
        }
        imagesToPrepare = due
        preparerTask = Task {
            await self.markPresent(due)
            while !Task.isCancelled, let source = self.nextImage() {
                await self.prepare(source)
            }
            self.preparerFinished()
        }
    }

    private func dueImages(now: ContinuousClock.Instant) -> [Config.VMSource] {
        var due: [Config.VMSource] = []
        var seen = Set<String>()
        for route in routes where route.served && route.onDemand && route.source.type == .oci {
            let key = Tart.normalizeOCI(route.source.resolvedSource)
            guard seen.insert(key).inserted else {
                continue
            }
            let isDue = imagesPrepared.contains(key) ? nextPrepare[key].map { now >= $0 } ?? false : nextPrepare[key].map { now >= $0 } ?? true
            if isDue {
                due.append(route.source)
            }
        }
        return due
    }

    private func markPresent(_ sources: [Config.VMSource]) async {
        var found = false
        for source in sources where !Task.isCancelled {
            let key = Tart.normalizeOCI(source.resolvedSource)
            if !imageReady.contains(key), !pulledAgain.contains(key), (try? await environment.tart.hasOCI(source: source.resolvedSource)) == true {
                imageReady.insert(key)
                found = true
            }
        }
        if found {
            requestStep()
        }
    }

    // Chosen afresh before each pull: the image of the oldest job waiting for it, then config order. An image a job
    // waits for whose retry came due during this run is taken too, so it never waits behind images no job needs.
    private func nextImage() -> Config.VMSource? {
        for wait in imageWaits {
            let key = Tart.normalizeOCI(wait.image)
            let matches = { (source: Config.VMSource) in Tart.normalizeOCI(source.resolvedSource) == key }
            guard !imageReady.contains(key) else {
                continue
            }
            let source: Config.VMSource
            if let index = imagesToPrepare.firstIndex(where: matches) {
                source = imagesToPrepare.remove(at: index)
            } else if let retry = dueImages(now: clock.instant()).first(where: matches) {
                source = retry
            } else {
                continue
            }
            logger.info("prepare image \(wait.image) first: job \(wait.jobID) is waiting for it")
            return source
        }
        return imagesToPrepare.isEmpty ? nil : imagesToPrepare.removeFirst()
    }

    private func prepare(_ source: Config.VMSource) async {
        let image = source.resolvedSource
        let key = Tart.normalizeOCI(image)
        let tart = environment.tart
        do {
            if let imageRefresh = environment.imageRefresh, imageRefresh.refreshes(source) {
                try await imageRefresh.prepare(tart: tart, source: image, logger: logger)
            } else {
                try await tart.prepare(source: image)
            }
            pullsRefused.remove(key)
            imageReady.insert(key)
            imagesPrepared.insert(key)
            if case .every(let interval) = source.refreshPolicy {
                nextPrepare[key] = clock.instant() + .seconds(interval.seconds)
            } else {
                nextPrepare[key] = nil
            }
        } catch let refused as PullRefused {
            // Not a failure: the next try comes sooner and logs nothing new.
            if pullsRefused.insert(key).inserted {
                logger.info(refused.line)
            }
            nextPrepare[key] = clock.instant() + Self.pullRecheck
        } catch {
            guard !Task.isCancelled else {
                return
            }
            logger.warning("prepare image \(image) failed: \(String(describing: error)); retrying in \(DoctorJobs.describe(Self.imageRetry))")
            nextPrepare[key] = clock.instant() + Self.imageRetry
        }
        requestStep()
    }

    private func preparerFinished() {
        preparerTask = nil
        imagesToPrepare = []
    }

    // MARK: Delays and backoffs

    @discardableResult
    private func wastedBoot(_ key: BootDelayKey, route: ScheduledRoute) async -> BootDelay {
        let wasted = (bootDelays[key]?.wasted ?? 0) + 1
        let delay = BootPacing.delay(afterWasted: wasted)
        let bootDelay = BootDelay(wasted: wasted, until: clock.instant() + delay)
        bootDelays[key] = bootDelay
        logger.info("boot delay for \(route.title) [\(key.labels.joined(separator: ", "))]: \(DoctorJobs.describe(delay)) after \(wasted) wasted boots")
        await persistPacing()
        return bootDelay
    }

    // A runner stopped idle that took a job after all was no wasted boot and no failure of its type.
    private func refund(_ cost: IdleStopCost, route: ScheduledRoute, vm: String) async {
        var refunded = false
        if let wasted = cost.wasted, bootDelays[wasted.key] == wasted.after {
            bootDelays[wasted.key] = wasted.before
            refunded = true
        }
        if let failure = cost.typeFailure, typeBackoffs[route.type] == failure.after {
            typeBackoffs[route.type] = failure.before
            refunded = true
        }
        guard refunded else {
            return
        }
        logger.info("\(vm) took a job as it was stopped idle; its stop no longer counts against \(route.title)")
        await persistPacing()
    }

    private func clearBootDelays(_ route: ScheduledRoute, by vm: String) async {
        guard bootDelays.keys.contains(where: { $0.routeIndex == route.index }) else {
            return
        }
        bootDelays = bootDelays.filter { $0.key.routeIndex != route.index }
        logger.info("boot delay for \(route.title) cleared: \(vm) finished a job")
        await persistPacing()
    }

    @discardableResult
    private func typeFailed(_ type: TypeKey, error: String) async -> Backoff {
        let failures = (typeBackoffs[type]?.failures ?? 0) + 1
        let backoff = BootPacing.backoff(afterFailures: failures, jitter: jitter())
        let entry = Backoff(failures: failures, until: clock.instant() + backoff, lastError: error)
        typeBackoffs[type] = entry
        logger.warning("type \(typeName(type)) backs off \(DoctorJobs.describe(backoff)) (failure \(failures): \(error))")
        await persistPacing()
        return entry
    }

    private func clearTypeBackoff(_ type: TypeKey, by vm: String) async {
        guard typeBackoffs.removeValue(forKey: type) != nil else {
            return
        }
        logger.info("type \(typeName(type)) backoff cleared: \(vm) printed Listening for Jobs")
        await persistPacing()
    }

    private func registrationFailed(_ key: RegistrationKey, error: String) async {
        let failures = (registrationBackoffs[key]?.failures ?? 0) + 1
        let backoff = BootPacing.backoff(afterFailures: failures, jitter: jitter())
        registrationBackoffs[key] = Backoff(failures: failures, until: clock.instant() + backoff, lastError: error)
        logger.warning("registration of \(typeName(key.type)) at \(DoctorJobs.describe(key.scope.scope)) backs off \(DoctorJobs.describe(backoff)) (failure \(failures): \(error))")
        await persistPacing()
    }

    private func clearRegistrationBackoff(_ key: RegistrationKey) async {
        guard registrationBackoffs.removeValue(forKey: key) != nil else {
            return
        }
        logger.info("registration of \(typeName(key.type)) at \(DoctorJobs.describe(key.scope.scope)) backoff cleared")
        await persistPacing()
    }

    private func registrationKey(_ route: ScheduledRoute, _ scope: RunnerScope) -> RegistrationKey {
        RegistrationKey(type: route.type, scope: ScopeKey(apiURL: route.apiURL, scope: scope.lowercased))
    }

    private func holdScope(_ key: ScopeKey, _ hold: Hold) {
        let key = ScopeKey(apiURL: key.apiURL, scope: key.scope.lowercased)
        if let current = scopeHolds[key], current.until >= hold.until {
            return
        }
        scopeHolds[key] = (until: hold.until, reason: StopRule.describe(hold))
    }

    private func typeName(_ type: TypeKey) -> String {
        typeNames[type] ?? "\(type)"
    }

    // Until dates are wall-clock in the file, so a restart can turn them back into instants.
    private func persistPacing() async {
        let now = clock.instant()
        let date = clock.date()
        func wall(_ until: ContinuousClock.Instant) -> Date {
            date.addingTimeInterval((until - now).seconds)
        }
        let delays = bootDelays.compactMap { key, delay in
            routesByIndex[key.routeIndex].map { RecordedBootDelay(route: $0.label, labels: key.labels, wasted: delay.wasted, until: wall(delay.until)) }
        }.sorted { ($0.route, $0.labels.joined(separator: ",")) < ($1.route, $1.labels.joined(separator: ",")) }
        let backoffs = (typeBackoffs.map { key, backoff in
            RecordedBackoff(key: PacingKey.type(typeName(key)), failures: backoff.failures, until: wall(backoff.until), lastError: backoff.lastError)
        } + registrationBackoffs.map { key, backoff in
            RecordedBackoff(key: PacingKey.registration(typeName(key.type), scope: key.scope), failures: backoff.failures, until: wall(backoff.until), lastError: backoff.lastError)
        }).sorted { $0.key < $1.key }
        await records.setPacing(bootDelays: delays, backoffs: backoffs)
    }

    // A crash loop under launchd must not restart a broken image or a held matrix from zero, so counts survive
    // a restart; the time left is capped, and an expired one no longer blocks but keeps its count.
    private func loadIfNeeded() async {
        guard !loaded else {
            return
        }
        loaded = true
        let state = await records.state
        let now = clock.instant()
        let date = clock.date()
        func instant(_ until: Date, limit: Duration) -> ContinuousClock.Instant {
            let remaining = until.timeIntervalSince(date)
            return remaining > 0 ? now + min(.seconds(remaining), limit) : now
        }
        for delay in state.bootDelays {
            guard let route = routes.first(where: { $0.label == delay.route }) else {
                continue
            }
            bootDelays[BootDelayKey(routeIndex: route.index, labels: delay.labels)] = BootDelay(wasted: delay.wasted, until: instant(delay.until, limit: Self.delayReloadLimit))
        }
        for recorded in state.backoffs {
            let backoff = Backoff(failures: recorded.failures, until: instant(recorded.until, limit: Self.backoffReloadLimit), lastError: recorded.lastError)
            if let type = PacingKey.typeKey(recorded.key, names: typeNames) {
                typeBackoffs[type] = backoff
            } else if let key = PacingKey.registrationKey(recorded.key, names: typeNames) {
                registrationBackoffs[key] = backoff
            }
        }
    }

    // MARK: Shutdown

    // Runners that hold a job are told to stop first, and each VM waits for its runner's report until the deadline.
    // Deletes go before stops: one DELETE for each runner with an ID that holds no job, at most 10 seconds,
    // then every VM goes, and the state file keeps whatever is not confirmed gone.
    private func performShutdown(reportBy deadline: ContinuousClock.Instant) async {
        shuttingDown = true
        for task in pollTasks.values {
            task.cancel()
        }
        pollTasks = [:]
        preparerTask?.cancel()
        // A record still inside its wait for a missing clone stays for the next start, which waits again.
        let now = clock.instant()
        let trackers = runners.values.filter { !$0.appMissing && $0.holdUntil.map { now >= $0 } ?? true }.map(\.tracker)
        guard !trackers.isEmpty else {
            await records.flush()
            return
        }
        logger.info("stopping \(trackers.count) on-demand runners")
        let told = await withTaskGroup(of: String?.self) { group in
            for tracker in trackers {
                group.addTask { await tracker.shutdownTell(by: deadline) ? tracker.vm : nil }
            }
            var told: [String] = []
            for await vm in group {
                if let vm {
                    told.append(vm)
                }
            }
            return told.sorted()
        }
        if !told.isEmpty {
            logger.info(RunnerControl.stopNowLine(told))
        }
        let deletes = Task {
            await withTaskGroup(of: Void.self) { group in
                for tracker in trackers {
                    group.addTask { await tracker.shutdownDelete() }
                }
            }
        }
        await Self.wait(for: deletes, atMost: Self.shutdownDeleteLimit, sleep: sleep)
        await withTaskGroup(of: Void.self) { group in
            for tracker in trackers {
                group.addTask { await tracker.shutdownTeardown() }
            }
        }
        for tracker in trackers {
            if await tracker.cutJobAtShutdown {
                cutJobsAtShutdown = true
            }
        }
        await records.flush()
    }

    static func wait(for task: Task<Void, Never>, atMost limit: Duration, sleep: @escaping Sleep) async {
        let sleeper = Task { try? await sleep(limit) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            Task {
                await task.value
                once.resume()
            }
            Task {
                await sleeper.value
                once.resume()
            }
        }
        sleeper.cancel()
    }

    // MARK: Cleanup at start

    // Kept slots were counted before the task group started, from a list of its own. Each record's tracker owns
    // exactly the slot counted for it, and one that runs now but was not counted is added.
    private func startCleanup() async {
        let state = await records.state
        let listed: [Tart.ListedVM]?
        do {
            listed = try await environment.tart.list()
        } catch {
            logger.warning("cannot list VMs before the cleanup of recorded runners: \(String(describing: error))")
            listed = nil
        }
        if let listed {
            warnUnrecorded(listed, state: state)
        }
        let now = clock.instant()
        let counted = Set(await slots.holders())
        let countedMemory = Dictionary(
            (await memory?.view().holders ?? []).filter { $0.kind == .kept }.map { ($0.name, (mb: $0.mb, cores: $0.cores)) },
            uniquingKeysWith: { first, _ in first }
        )
        let recorded = state.runners.filter { runners[$0.vm] == nil }
        if !recorded.isEmpty {
            logger.info("cleaning up \(recorded.count) recorded on-demand runners")
        }
        for record in recorded {
            let phase = RecordCleanup.startPhase(record, listed: listed)
            let runs = RecordCleanup.runs(record, listed: listed)
            let client = clients.firstIndex { $0.source.host.apiURL == record.apiURL && $0.source.app == record.app }
            let hostLogger = environment.logger("host.\(record.vm)")
            let tart = Tart(processRunner: environment.tart.processRunner, logger: environment.logger("tart.\(record.vm)"))
            var slot: MacOSSlots.Holder?
            // A VM that no longer runs gives back what start counted for it, since a tracker that starts without its
            // VM never reaches the release.
            if counted.contains(.kept(record.vm)), !runs {
                await slots.release(.kept(record.vm))
            } else if counted.contains(.kept(record.vm)) {
                slot = .kept(record.vm)
            } else if runs, record.guest != GuestOS.linux.rawValue {
                await slots.addKept(record.vm)
                slot = .kept(record.vm)
            }
            var memoryHolder: MemoryBudget.Holder?
            var memoryMb = 0
            var keptCores = 0
            if let memory {
                if countedMemory[record.vm] != nil, !runs {
                    await memory.release(.kept(record.vm))
                } else if let counted = countedMemory[record.vm] {
                    (memoryHolder, memoryMb, keptCores) = (.kept(record.vm), counted.mb, counted.cores)
                } else if runs {
                    memoryMb = RecordCleanup.keptMemory(of: record.vm, detector: environment.guestDetector, logger: logger)
                    keptCores = memory.coreBudget == nil ? 0 : environment.guestDetector.cpuCount(vmNamed: record.vm) ?? 0
                    await memory.addKept(record.vm, mb: memoryMb, cores: keptCores)
                    memoryHolder = .kept(record.vm)
                }
            }
            let tracker = TrackedRunner(
                record: record,
                phase: phase,
                recordWritten: true,
                slot: slot,
                slots: slots,
                records: records,
                registrations: registrations,
                teardown: VMTeardown(tart: tart, logger: hostLogger, runnerTrees: environment.runnerCache.trees),
                control: RunnerControl(),
                delegate: self,
                clock: clock,
                retryInterval: client.map { clients[$0].source.pollInterval } ?? topLevelPollInterval,
                memoryHolder: memoryHolder,
                memory: memory,
                logger: hostLogger
            )
            var tracked = Tracked(
                tracker: tracker,
                routeIndex: routes.first { $0.label == record.route }?.index,
                client: client,
                job: nil,
                scope: record.scope,
                startedAt: now,
                view: TrackedRunnerView(phase: phase, record: record),
                memoryMb: memoryMb,
                cores: keptCores
            )
            if RecordCleanup.needsRequest(record), !apps.contains(RecordCleanup.app(of: record)) {
                tracked.appMissing = true
                tracked.appErrorAt = now
                logger.error(RecordCleanup.missingApp(record))
            } else if record.runnerName == nil, !record.registrationGone, let listed, !listed.contains(where: { $0.name == record.vm }) {
                tracked.holdUntil = now + RecordCleanup.missingCloneRecheck
            }
            runners[record.vm] = tracked
            tickRunner(record.vm)
        }
        cleanedUp = true
    }

    // What the state file still records, read after the shutdown.
    func recordedVMs() async -> [String] {
        await records.state.runners.map(\.vm)
    }

    func listedVMs() async -> [Tart.ListedVM] {
        (try? await environment.tart.list()) ?? []
    }

    // sand never deletes a VM it did not record, but one that looks like its own is worth a word.
    private func warnUnrecorded(_ listed: [Tart.ListedVM], state: OnDemandState) {
        let recorded = Set(state.runners.map { $0.vm.lowercased() })
        let prefixes = Set(routes.filter(\.served).map { "\($0.typeName.lowercased())-od" })
        for vm in listed where !recorded.contains(vm.name.lowercased()) && runners[vm.name] == nil {
            let name = vm.name.lowercased()
            let looksOnDemand = prefixes.contains { prefix in
                name.hasPrefix(prefix) && name.count > prefix.count && name.dropFirst(prefix.count).allSatisfy { $0.isASCII && $0.isWholeNumber }
            }
            if looksOnDemand {
                logger.warning("VM \(vm.name) looks like an on-demand VM but has no record; sand leaves it alone. Delete it with tart delete and its runner in GitHub's runner settings if it is not yours.")
            }
        }
    }

    private func repeatMissingApps(now: ContinuousClock.Instant) {
        for (vm, tracked) in runners where tracked.appMissing {
            if let last = tracked.appErrorAt, now - last < RecordCleanup.missingAppRepeat {
                continue
            }
            runners[vm]?.appErrorAt = now
            logger.error(RecordCleanup.missingApp(tracked.view.record))
        }
    }

    // MARK: Text

    static func describe(_ answer: JobRecheck) -> String {
        switch answer {
        case .queued:
            return "queued"
        case let .notQueued(status, conclusion):
            return conclusion.map { "\(status) (\($0))" } ?? status
        case .gone:
            return "gone"
        case .held(let hold):
            return "held: \(StopRule.describe(hold))"
        case .failed(let message):
            return "failed: \(message)"
        }
    }

    static func describe(_ state: InstallationStatus.State) -> String? {
        switch state {
        case .ok:
            return nil
        case .held(let hold):
            return StopRule.describe(hold)
        case .notInstalled(let message), .moved(let message), .failed(let message):
            return message
        }
    }

    private func date(of instant: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Date {
        clock.date().addingTimeInterval(-(now - instant).seconds)
    }
}

struct ListTimeout: LocalizedError, CustomStringConvertible {
    let limit: Duration

    var description: String {
        "tart list did not answer within \(DoctorJobs.describe(limit))"
    }

    var errorDescription: String? {
        description
    }
}

private struct CapCounts {
    var routes: [Int: Int] = [:]
    var types: [TypeKey: Int] = [:]
    var servers: [Int: Int] = [:]

    mutating func add(_ route: PickerRoute, _ amount: Int) {
        routes[route.index, default: 0] += amount
        types[route.type, default: 0] += amount
        if let server = route.server {
            servers[server, default: 0] += amount
        }
    }

    // A Linux route with no cap never boots, so it never wants a poll either.
    func hasRoom(_ route: PickerRoute) -> Bool {
        if !route.countsAsMacOS, route.maxRunners == nil, route.typeMaxRunners == nil, route.serverMaxRunners == nil {
            return false
        }
        let routeRoom = route.maxRunners.map { routes[route.index, default: 0] < $0 } ?? true
        let typeRoom = route.typeMaxRunners.map { types[route.type, default: 0] < $0 } ?? true
        let serverRoom = route.server.flatMap { server in route.serverMaxRunners.map { servers[server, default: 0] < $0 } } ?? true
        return routeRoom && typeRoom && serverRoom
    }
}

// How a backoff's key reads in the state file, for the scheduler to read back and for sand doctor to print.
enum PacingKey {
    static func type(_ name: String) -> String {
        "type \(name)"
    }

    static func registration(_ name: String, scope: ScopeKey) -> String {
        switch scope.scope {
        case .organization(let organization):
            return "registration \(name) \(scope.apiURL) organization \(organization)"
        case .repository(let repository):
            return "registration \(name) \(scope.apiURL) repository \(repository)"
        }
    }

    static func typeKey(_ key: String, names: [TypeKey: String]) -> TypeKey? {
        names.first { type($0.value) == key }?.key
    }

    static func registrationKey(_ key: String, names: [TypeKey: String]) -> RegistrationKey? {
        for (type, name) in names {
            let prefix = "registration \(name) "
            guard key.hasPrefix(prefix) else {
                continue
            }
            let parts = key.dropFirst(prefix.count).split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count == 3 else {
                continue
            }
            switch parts[1] {
            case "organization":
                return RegistrationKey(type: type, scope: ScopeKey(apiURL: parts[0], scope: .organization(parts[2])))
            case "repository":
                return RegistrationKey(type: type, scope: ScopeKey(apiURL: parts[0], scope: .repository(parts[2])))
            default:
                continue
            }
        }
        return nil
    }
}

private final class ResumeOnce: Sendable {
    private let continuation: Mutex<CheckedContinuation<Void, Never>?>

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume() {
        continuation.withLock { stored in
            let taken = stored
            stored = nil
            return taken
        }?.resume()
    }
}
