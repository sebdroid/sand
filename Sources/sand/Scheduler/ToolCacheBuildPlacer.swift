import Foundation

// Starts tool cache builds and facts boots, one at a time, only while the Mac is idle and only in a macOS slot that no
// VM holds and no warm runner is owed. The on-demand scheduler hands it what each pass knows of jobs and VMs; a config
// with no on-demand route runs it on its own, every few seconds, with the warm runners' phases.
actor ToolCacheBuildPlacer: RunnerObserver {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    // A VM a builder or a facts boot may boot from: a served route's, or a warm runner's.
    struct Base: Sendable {
        let config: Config.RunnerConfig
        let onDemand: Bool
    }

    // What one pass knows: the jobs a served on-demand macOS route could boot a VM for, those of them left waiting for a
    // macOS slot, a server whose poll is too old to tell, the macOS VMs coming up, and the on-demand images prepared.
    struct Demand: Sendable {
        var jobs: [QueuedJob] = []
        var waitingForSlot: [QueuedJob] = []
        var stalePoll: String? = nil
        var booting: [String] = []
        var prepared: Set<String> = []
    }

    static let tickInterval: Duration = .seconds(5)
    static let waitingJobRepeat: Duration = .seconds(300)
    static let diskRepeat: Duration = .seconds(3_600)
    static let notProven = "suspension is not proven on this Mac"

    private struct UnderWay {
        let vm: String
        let what: String
        let build: (name: String, limit: TimeInterval, since: ContinuousClock.Instant)?
    }

    private struct Refusal {
        let text: String
        let key: String
        var every: Duration? = nil
    }

    private let builds: ToolCacheBuilds
    private let bases: [Base]
    private let slots: MacOSSlots
    private let memory: MemoryBudget?
    private let hostLive: HostLive?
    private let hostDisk: HostDisk?
    private let tart: Tart
    private let guestDetector: GuestOSDetector
    private let clock: DemandClock
    private let sleep: Sleep
    // On its own, nothing else tells the slots about running VMs sand did not start.
    private let countsForeign: Bool
    private let linuxWarm: Set<String>
    private let logger: Logger
    private var window = ToolCacheIdle.Window()
    private var underWay: UnderWay?
    // A pass suspends while it reads Tart, so a pass asked for meanwhile runs once it ends, with the latest demand.
    private var passing = false
    private var passAgain: Demand?
    private var lastForeignCheck: ContinuousClock.Instant?
    private var warmBooting: Set<String> = []
    private var wake: @Sendable () -> Void = {}
    // By what waits, the reason last said and when.
    private var said: [String: (key: String, at: ContinuousClock.Instant)] = [:]
    private var jobLines: [Int: ContinuousClock.Instant] = [:]

    init(
        builds: ToolCacheBuilds, bases: [Base], slots: MacOSSlots, memory: MemoryBudget? = nil, hostLive: HostLive? = nil, hostDisk: HostDisk? = nil,
        tart: Tart, guestDetector: GuestOSDetector, clock: DemandClock = .system, sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        countsForeign: Bool = false, linuxWarm: Set<String> = [], logger: Logger
    ) {
        self.builds = builds
        self.bases = bases
        self.slots = slots
        self.memory = memory
        self.hostLive = hostLive
        self.hostDisk = hostDisk
        self.tart = tart
        self.guestDetector = guestDetector
        self.clock = clock
        self.sleep = sleep
        self.countsForeign = countsForeign
        self.linuxWarm = linuxWarm
        self.logger = logger
    }

    // Served routes in config order, then the warm runners, whose script entries' types may serve no route.
    static func bases(routes: [ScheduledRoute], warm: [Config.RunnerConfig] = []) -> [Base] {
        routes.filter(\.served).map { Base(config: $0.runnerConfig, onDemand: $0.onDemand) } + warm.map { Base(config: $0, onDemand: false) }
    }

    func setWake(_ action: @escaping @Sendable () -> Void) {
        wake = action
    }

    // On its own: a pass every few seconds until cancelled, and one as soon as a build is ready or ends.
    func run() async {
        wake = { [weak self] in
            Task { await self?.pass() }
        }
        while !Task.isCancelled {
            await pass()
            do {
                try await sleep(Self.tickInterval)
            } catch {
                break
            }
        }
    }

    nonisolated func kick() {
        Task { await self.pass() }
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        guard !linuxWarm.contains(vm) else {
            return
        }
        switch phase {
        case .booting, .started:
            warmBooting.insert(vm)
        case .listening, .busy, .finished:
            warmBooting.remove(vm)
        }
    }

    // MARK: A pass

    func pass(_ demand: Demand = Demand()) async {
        guard !passing else {
            passAgain = demand
            return
        }
        passing = true
        var next: Demand? = demand
        while let demand = next {
            await onePass(demand)
            next = passAgain
            passAgain = nil
        }
        passing = false
    }

    private func onePass(_ demand: Demand) async {
        let now = clock.instant()
        await recountForeign(now: now)
        let snapshot = ToolCacheIdle.Snapshot(
            jobs: demand.jobs.map(Self.describe), stalePoll: demand.stalePoll, booting: demand.booting + warmBooting.sorted(),
            freePlaces: await slots.freeForOnDemand(), underWay: underWay?.what
        )
        let verdict = window.verdict(snapshot: snapshot, now: now)
        if let underWay {
            if let build = underWay.build {
                sayJobsWaiting(demand.waitingForSlot, build: build, now: now)
            }
            return
        }
        jobLines = [:]
        await start(verdict, demand: demand, now: now)
    }

    private func start(_ verdict: ToolCacheIdle.Verdict, demand: Demand, now: ContinuousClock.Instant) async {
        let facts = await builds.factsWanted
        let ready = await builds.readyImages
        guard !facts.isEmpty || !ready.isEmpty else {
            said = [:]
            return
        }
        for source in facts {
            let subject = "facts boot of image \(source.resolvedSource)"
            guard ToolCacheIdle.allowsFactsBoot(verdict) else {
                if case .busy(let reason) = verdict {
                    say(subject, Refusal(text: reason.text, key: reason.key), now: now)
                }
                continue
            }
            guard let base = await firstReady(bases.filter { $0.config.vm.source.resolvedSource == source.resolvedSource }, demand: demand) else {
                say(subject, Refusal(text: "the image is not on this Mac yet", key: "image"), now: now)
                continue
            }
            let vm = ImageFactsBoot.vmName(source)
            if let refusal = await take(vm, base: base, space: nil) {
                say(subject, refusal, now: now)
                return
            }
            said[subject] = nil
            underWay = UnderWay(vm: vm, what: "the facts boot of image \(source.resolvedSource)", build: nil)
            let builds = builds
            let config = base.config
            Task {
                await builds.factsBoot(base: config)
                await self.finished(vm)
            }
            return
        }
        for image in ready {
            guard let spec = await builds.spec(image) else {
                continue
            }
            let subject = "tool cache build of \(spec.name)"
            guard ToolCacheIdle.allowsBuild(verdict, firstBuild: builds.isFirstBuild(image), suspensionProven: false) else {
                switch verdict {
                case .busy(let reason):
                    say(subject, Refusal(text: reason.text, key: reason.key), now: now)
                case .settling:
                    say(subject, Refusal(text: "the Mac has to stay idle for \(DoctorJobs.describe(ToolCacheIdle.window)) first", key: "window"), now: now)
                case .idle:
                    break
                }
                continue
            }
            var chosen: Base?
            for source in await builds.baseSources(image) {
                let takers = bases.filter { base in
                    base.config.vm.source.resolvedSource == source && base.config.vm.resolvedToolCaches.contains { $0.builds && $0.image == image }
                }
                if let base = await firstReady(takers, demand: demand) {
                    chosen = base
                    break
                }
            }
            guard let base = chosen else {
                say(subject, Refusal(text: "no image it may be built on is on this Mac yet", key: "image"), now: now)
                continue
            }
            let vm = ToolCacheBuildSpec.builderVM(image: image)
            let builderMb: Int = if case .known(let mb, _) = guestDetector.memoryMb(for: base.config.vm) { mb } else { 4_096 }
            if let refusal = await take(vm, base: base, space: await builds.space(image, builderMb: builderMb)) {
                say(subject, refusal, now: now)
                return
            }
            guard let claim = await builds.claim(image: image, by: vm) else {
                await release(vm)
                return
            }
            said[subject] = nil
            underWay = UnderWay(vm: vm, what: "the tool cache build of \(spec.name)", build: (spec.name, spec.buildTimeout, now))
            let builds = builds
            let config = base.config
            Task {
                await builds.build(claim, base: config, slot: "in a free macOS slot")
                await self.finished(vm)
            }
            return
        }
    }

    // A builder or a facts boot pulls nothing inside the slot it takes. An on-demand image is ready once the scheduler
    // has prepared it; a warm runner's image, which its runner pulls, once Tart lists it.
    private func firstReady(_ candidates: [Base], demand: Demand) async -> Base? {
        for base in candidates where guestDetector.guest(for: base.config.vm) != .linux {
            let source = base.config.vm.source
            if source.type == .local || demand.prepared.contains(Tart.normalizeOCI(source.resolvedSource)) {
                return base
            }
            if !base.onDemand, (try? await tart.hasOCI(source: source.resolvedSource)) == true {
                return base
            }
        }
        return nil
    }

    // MARK: What the builder takes

    // The builder boots from the base's VM, so it takes what a VM of it would: a free slot, its memory and cores in the
    // ledger, room beside what is in use outside sand's guests, and room on disk. A build holds what it writes there
    // until it ends; a facts boot holds a boot's allowance.
    private func take(_ vm: String, base: Base, space: ToolCacheBuilds.Space?) async -> Refusal? {
        if countsForeign {
            await countForeign()
        }
        guard await slots.takeBuilder(vm) else {
            return Refusal(text: ToolCacheIdle.Reason.noPlace.text, key: "slot")
        }
        if let memory, let refusal = await takeMemory(vm, base: base, memory: memory) {
            await slots.release(.builder(vm))
            return refusal
        }
        if let refusal = await takeDisk(vm, space: space) {
            await slots.release(.builder(vm))
            await memory?.release(.onDemand(vm))
            return refusal
        }
        return nil
    }

    private func takeMemory(_ vm: String, base: Base, memory: MemoryBudget) async -> Refusal? {
        var mb = 0
        if memory.limitsMemory {
            guard case .known(let size, _) = guestDetector.memoryMb(for: base.config.vm) else {
                return Refusal(text: "sand cannot read the memory size of image \(base.config.vm.source.resolvedSource) yet", key: "memory size")
            }
            mb = MemoryLimit.counted(size)
            if let live = await hostLive?.ceiling(warm: false), live.outsideMb != nil {
                let view = await memory.view()
                let room = view.freeMb - (view.budgetMb - live.mb)
                guard mb <= room else {
                    return Refusal(text: "the builder needs \(MemoryText.describe(mb)) of memory, and what is in use outside sand's guests leaves \(MemoryText.describe(max(0, room)))", key: "live")
                }
            }
        }
        let cores = memory.coreBudget == nil ? 0 : guestDetector.cpuCount(for: base.config.vm) ?? 0
        guard await memory.takeOnDemand(vm, mb: mb, cores: cores) else {
            let view = await memory.view()
            if mb > view.freeMb {
                return Refusal(text: "the builder needs \(MemoryText.describe(mb)) of memory, and \(MemoryText.describe(max(0, view.freeMb))) of the host.memory budget is free", key: "memory")
            }
            return Refusal(text: "the builder needs \(cores) cores, and \(max(0, view.freeCores)) of the cores host.cores leaves for guests are free", key: "cores")
        }
        return nil
    }

    private func takeDisk(_ vm: String, space: ToolCacheBuilds.Space?) async -> Refusal? {
        guard let space else {
            guard let hostDisk else {
                return nil
            }
            let verdict = await hostDisk.admitBoot(vm, warm: true)
            return verdict == .fits ? nil : Refusal(text: hostDisk.describe(verdict), key: "disk", every: Self.diskRepeat)
        }
        if let hostDisk {
            switch await hostDisk.admitBuild(
                vm, memoryBytes: Int(space.memoryBytes), imageBytes: Int(space.imageBytes), folder: space.folder, newImagePrefix: space.newImagePrefix,
                spareBytes: Int(space.spareBytes)
            ) {
            case .fits:
                return nil
            case let .floor(volume, free, _):
                return Refusal(text: Self.short(free: Int64(free), volume: volume, space: space), key: "disk", every: Self.diskRepeat)
            case let .budget(taken, holdings):
                let use = DiskText.describe(hostDisk.limit.useBytes ?? 0)
                return Refusal(text: "sand takes \(DiskText.describe(taken)) of its host.disk.use \(use) (\(holdings.parts)), and it needs \(ToolCacheBuildCycle.gigabytes(space.holdBytes)) more; raise host.disk.use or free space sand holds", key: "disk", every: Self.diskRepeat)
            }
        }
        guard space.fits else {
            return Refusal(text: Self.short(free: space.freeBytes ?? 0, volume: space.volume, space: space), key: "disk", every: Self.diskRepeat)
        }
        return nil
    }

    private static func short(free: Int64, volume: String, space: ToolCacheBuilds.Space) -> String {
        let need = ToolCacheBuildCycle.gigabytes(space.needBytes)
        let hold = ToolCacheBuildCycle.gigabytes(space.holdBytes)
        let spare = ToolCacheBuildCycle.gigabytes(space.spareBytes)
        return "\(ToolCacheBuildCycle.gigabytes(free)) free on \(volume), and it needs \(need): \(hold) for the image it writes and the builder's memory, and \(spare) that stays free, the larger of host.disk.reserve and 10 GB"
    }

    // On its own, a VM sand did not start is counted when a take finds it, and looked for again on each pass while one
    // is counted, so the slot it held comes back once it ends.
    private func recountForeign(now: ContinuousClock.Instant) async {
        guard countsForeign, lastForeignCheck.map({ now - $0 >= Self.tickInterval }) ?? true,
              await slots.holders().contains(where: { if case .foreign = $0 { true } else { false } }) else {
            return
        }
        lastForeignCheck = now
        await countForeign()
    }

    private func countForeign() async {
        guard let listed = try? await tart.list() else {
            return
        }
        let running = listed.filter { $0.running && guestDetector.guest(vmNamed: $0.name) != .linux }.map(\.name)
        await slots.setForeign(Set(running))
    }

    private func release(_ vm: String) async {
        await slots.release(.builder(vm))
        await memory?.release(.onDemand(vm))
        await hostDisk?.forget(vm)
    }

    private func finished(_ vm: String) async {
        await release(vm)
        underWay = nil
        wake()
    }

    // MARK: Lines

    // Once for each reason, until the reason changes; a figure that drifts, such as free disk, once an hour.
    private func say(_ subject: String, _ refusal: Refusal, now: ContinuousClock.Instant) {
        if let last = said[subject], last.key == refusal.key, refusal.every.map({ now - last.at < $0 }) ?? true {
            logger.debug("\(subject) waits: \(refusal.text)")
            return
        }
        said[subject] = (refusal.key, now)
        logger.info("\(subject) waits: \(refusal.text)")
    }

    // At once, then every 5 minutes, for each job that waits for the slot the build holds. The build is never ended for
    // a job, so it runs at most what is left of its limit.
    private func sayJobsWaiting(_ jobs: [QueuedJob], build: (name: String, limit: TimeInterval, since: ContinuousClock.Instant), now: ContinuousClock.Instant) {
        let left = max(1, Int(((build.limit - ToolCacheBuildCycle.seconds(now - build.since)) / 60).rounded(.up)))
        var lines: [Int: ContinuousClock.Instant] = [:]
        for job in jobs {
            if let last = jobLines[job.id], now - last < Self.waitingJobRepeat {
                lines[job.id] = last
                continue
            }
            lines[job.id] = now
            logger.info("a queued job of \(Self.describe(job)) waits for the macOS slot of the tool cache build of \(build.name), which sand does not end for a job and cannot suspend now (\(Self.notProven)); it runs at most \(left)m more")
        }
        jobLines = lines
    }

    static func describe(_ job: QueuedJob) -> String {
        DoctorJobs.printable("\(job.repository) (\(job.labels.joined(separator: ", ")))")
    }
}
