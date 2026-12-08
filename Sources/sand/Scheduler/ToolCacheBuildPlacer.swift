import Foundation

// Starts tool cache builds and facts boots, one at a time, only while the Mac is idle for the platform they boot: a
// macOS builder only in a macOS slot that no VM holds and no warm runner is owed, a Linux one only in room in the host
// budget. The on-demand scheduler hands it what each pass knows of jobs and VMs; a config with no on-demand route runs it
// on its own, every few seconds, with the warm runners' phases.
actor ToolCacheBuildPlacer: RunnerObserver {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    // A VM a builder or a facts boot may boot from: a served route's, or a warm runner's.
    struct Base: Sendable {
        let config: Config.RunnerConfig
        let onDemand: Bool
    }

    // What one pass knows: the jobs a served on-demand macOS route could boot a VM for, those of them left waiting for a
    // macOS slot, a server whose poll is too old to tell, the macOS VMs coming up, and the on-demand images prepared;
    // the same for Linux; and the jobs of either platform left waiting for memory or cores of the host budget.
    struct Demand: Sendable {
        var jobs: [QueuedJob] = []
        var waitingForSlot: [QueuedJob] = []
        var stalePoll: String? = nil
        var booting: [String] = []
        var prepared: Set<String> = []
        var linuxJobs: [QueuedJob] = []
        var waitingForBudget: [QueuedJob] = []
        var linuxStalePoll: String? = nil
        var linuxBooting: [String] = []
        var versionFacts: [String] = []

        func jobs(_ guest: GuestOS) -> [QueuedJob] {
            guest == .linux ? linuxJobs : jobs
        }

        // The jobs left waiting for what a builder of the platform holds: its memory and cores, and for macOS its slot.
        func waiting(_ guest: GuestOS) -> [QueuedJob] {
            guard guest == .macos else {
                return waitingForBudget
            }
            return waitingForSlot + waitingForBudget.filter { job in !waitingForSlot.contains { $0.id == job.id } }
        }
    }

    static let tickInterval: Duration = .seconds(5)
    static let waitingJobRepeat: Duration = .seconds(300)
    static let diskRepeat: Duration = .seconds(3_600)
    static let freesNoSlot = "suspend: frees no macOS slot"
    // How long a key another sand proves is left to it before this one looks again.
    static let probeElsewhereRetry: Duration = .seconds(60)
    static let noSuspension = "suspension is not proven on this Mac"

    private struct Build {
        // The cache's name, and for a Linux build its Ubuntu version, as the lines name the build.
        let name: String
        let guest: GuestOS
        let limit: TimeInterval
        let since: ContinuousClock.Instant
        let base: Base
        let control: ToolCacheSuspendControl?
        var suspendedAt: ContinuousClock.Instant?
        var suspendedFor: Duration = .zero
        var asking = false
        var refused: (reason: String, at: ContinuousClock.Instant)?
        // The last answer refused for a reason that comes and goes, so the next pass asks again without a line.
        var notNow = false
        // How many limit refusals had been seen when the build was suspended.
        var refusalsSeen = 0
    }

    private struct UnderWay {
        let vm: String
        let what: String
        let guest: GuestOS
        var build: Build?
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
    let limitRefusals: MacOSLimitRefusals
    private let logger: Logger
    private var windows: [GuestOS: ToolCacheIdle.Window] = [:]
    private var underWay: UnderWay?
    // A pass suspends while it reads Tart, so a pass asked for meanwhile runs once it ends, with the latest demand.
    private var passing = false
    private var passAgain: Demand?
    private var lastForeignCheck: ContinuousClock.Instant?
    private var warmBooting: [GuestOS: Set<String>] = [:]
    private var wake: @Sendable () -> Void = {}
    // By what waits, the reason last said and when.
    private var said: [String: (key: String, at: ContinuousClock.Instant)] = [:]
    private var jobLines: [Int: ContinuousClock.Instant] = [:]
    private var probedElsewhere: [ToolCacheSuspension.Key: ContinuousClock.Instant] = [:]
    // Stops of suspended builds under way, during which none of them is given a place to resume in.
    private var stoppingSuspended = 0

    init(
        builds: ToolCacheBuilds, bases: [Base], slots: MacOSSlots, memory: MemoryBudget? = nil, hostLive: HostLive? = nil, hostDisk: HostDisk? = nil,
        tart: Tart, guestDetector: GuestOSDetector, clock: DemandClock = .system, sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        countsForeign: Bool = false, linuxWarm: Set<String> = [], limitRefusals: MacOSLimitRefusals = .shared, logger: Logger
    ) {
        self.limitRefusals = limitRefusals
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
        limitRefusals.onRefusedBesideSuspendedBuilder { [weak self] in
            await self?.stopSuspendedBuilds()
        }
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
        let guest: GuestOS = linuxWarm.contains(vm) ? .linux : .macos
        switch phase {
        case .booting, .started:
            warmBooting[guest, default: []].insert(vm)
        case .listening, .busy, .finished:
            warmBooting[guest]?.remove(vm)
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
        var snapshots: [GuestOS: ToolCacheIdle.Snapshot] = [:]
        for guest in [GuestOS.macos, .linux] {
            snapshots[guest] = ToolCacheIdle.Snapshot(
                jobs: demand.jobs(guest).map(Self.describe), stalePoll: guest == .linux ? demand.linuxStalePoll : demand.stalePoll,
                booting: (guest == .linux ? demand.linuxBooting : demand.booting) + (warmBooting[guest] ?? []).sorted(),
                freePlaces: guest == .linux ? await linuxPlaces() : await slots.freeForOnDemand(), underWay: underWay?.what, guest: guest
            )
        }
        if let underWay {
            if let build = underWay.build {
                await tend(build, vm: underWay.vm, snapshot: snapshots[build.guest] ?? .init(freePlaces: 0), demand: demand, now: now)
            } else {
                windows = [:]
                sayJobsWaiting(demand.waiting(underWay.guest), for: underWay.what, guest: underWay.guest, now: now)
            }
            return
        }
        var verdicts: [GuestOS: ToolCacheIdle.Verdict] = [:]
        for (guest, snapshot) in snapshots {
            verdicts[guest] = windows[guest, default: ToolCacheIdle.Window()].verdict(snapshot: snapshot, now: now)
        }
        jobLines = [:]
        await start(verdicts, demand: demand, now: now)
    }

    // A job's VM that Apple's limit refused while a builder of sand's own was suspended: the suspend freed no place, so
    // each suspended build stops part way at once rather than keep the job out until the Mac is idle, and no build is
    // suspended on this Mac again until sand, Tart or macOS changes.
    private func stopSuspendedBuilds() async {
        stoppingSuspended += 1
        // What calls for this is a macOS slot, which a suspended Linux builder does not hold.
        let stopped = await builds.stopSuspended { platform, _ in platform == .macOS }.map(\.name)
        stoppingSuspended -= 1
        guard !stopped.isEmpty else {
            return
        }
        builds.suspension?.store.markUnavailable(platform: .macos, reason: Self.freesNoSlot, now: Date())
        for name in stopped {
            let next = await builds.startsAgain(name).map { "the next build starts again from an empty image, because \($0)" } ?? "its new image and build record stay, so a later idle moment or sand prepare picks it up"
            logger.warning("tool cache build of \(name): its suspended builder kept a job's VM from starting at Apple's limit of running macOS VMs, so sand stopped the build part way and records \(Self.freesNoSlot); \(next)")
        }
    }

    // MARK: A build under way

    // A job that needs the build's place gets it by a suspend when the build can be suspended now, and otherwise waits
    // for the build's end. A suspended build is the one build, and resumes once its platform has been idle for the
    // window.
    private func tend(_ build: Build, vm: String, snapshot: ToolCacheIdle.Snapshot, demand: Demand, now: ContinuousClock.Instant) async {
        if build.suspendedAt != nil {
            await resumeWhenIdle(build, vm: vm, snapshot: snapshot, now: now)
            return
        }
        // A reload suspended it, and was called off: the slot is free, and the build resumes as after a job's suspend.
        if !build.asking, build.control?.isSuspended == true {
            await suspended(vm, guest: build.guest, now: now)
            return
        }
        // A build under way breaks the idleness of both platforms.
        windows = [:]
        let jobs = demand.waiting(build.guest)
        guard !jobs.isEmpty, !build.asking else {
            if jobs.isEmpty {
                jobLines = [:]
                if build.notNow {
                    underWay?.build?.notNow = false
                    build.control?.noRequestWaits()
                }
            }
            return
        }
        guard let control = build.control else {
            sayJobsWaiting(jobs, build: build, reason: Self.noSuspension, now: now)
            return
        }
        guard let reason = control.blocker ?? build.refused.flatMap({ now - $0.at < Self.waitingJobRepeat ? $0.reason : nil }) else {
            underWay?.build?.asking = true
            let what = control.isSealing ? "stops the sealing part way" : "suspends the build"
            for job in jobs where !build.notNow {
                logger.info("a queued job of \(Self.describe(job)) waits for \(Self.place(build.guest)) of the tool cache build of \(build.name) while sand \(what)")
            }
            Task {
                let answer = await control.requestSuspend()
                await self.answered(answer, vm: vm, jobs: jobs)
            }
            return
        }
        sayJobsWaiting(jobs, build: build, reason: reason, now: now)
    }

    private func answered(_ answer: ToolCacheSuspendControl.Answer, vm: String, jobs: [QueuedJob]) async {
        guard underWay?.vm == vm, let build = underWay?.build else {
            return
        }
        let now = clock.instant()
        underWay?.build?.asking = false
        switch answer {
        case .suspended(let running):
            await suspended(vm, guest: build.guest, now: now)
            let job = jobs.first.map { " for a queued job of \(Self.describe($0))" } ?? ""
            let freed = build.guest == .linux ? "its room in the host budget" : "a macOS slot"
            logger.info("tool cache build of \(build.name) suspended after \(DoctorJobs.describe(.seconds(Int(running)))) to free \(freed)\(job); it resumes when the Mac is idle again")
        case .refused(let reason):
            underWay?.build?.refused = (reason, now)
            sayJobsWaiting(jobs, build: build, reason: reason, now: now)
        case .notNow(let reason):
            underWay?.build?.notNow = true
            sayJobsWaiting(jobs, build: build, reason: reason, now: now, notNow: true)
        case .stopped:
            break
        }
    }

    private func suspended(_ vm: String, guest: GuestOS, now: ContinuousClock.Instant) async {
        if guest == .macos {
            await slots.release(.builder(vm))
        }
        await memory?.release(.onDemand(vm))
        underWay?.build?.notNow = false
        underWay?.build?.suspendedAt = now
        underWay?.build?.refusalsSeen = limitRefusals.seen
        windows[guest] = ToolCacheIdle.Window()
        jobLines = [:]
        wake()
    }

    private func resumeWhenIdle(_ build: Build, vm: String, snapshot: ToolCacheIdle.Snapshot, now: ContinuousClock.Instant) async {
        guard stoppingSuspended == 0 else {
            return
        }
        let subject = "tool cache build of \(build.name)"
        if build.guest == .macos, limitRefusals.seen > build.refusalsSeen {
            underWay?.build?.refusalsSeen = limitRefusals.seen
            builds.suspension?.store.markUnavailable(platform: .macos, reason: Self.freesNoSlot, now: Date())
            logger.warning("a macOS VM was refused at Apple's limit in a slot the suspended tool cache build of \(build.name) freed, so sand records \(Self.freesNoSlot) and suspends no more macOS builders on this Mac until sand, Tart or macOS changes")
        }
        var idle = snapshot
        idle.underWay = nil
        switch windows[build.guest, default: ToolCacheIdle.Window()].verdict(snapshot: idle, now: now) {
        case .busy(let reason):
            say(subject, Refusal(text: "to resume, " + reason.text, key: "resume " + reason.key), now: now)
            return
        case .settling:
            say(subject, Refusal(text: "to resume, the Mac has to stay idle for \(DoctorJobs.describe(ToolCacheIdle.window)) first", key: "resume window"), now: now)
            return
        case .idle:
            break
        }
        guard await builds.mayResume else {
            return
        }
        if build.guest == .macos, await !slots.takeBuilder(vm) {
            return
        }
        if let memory, let refusal = await takeMemory(vm, base: build.base, memory: memory) {
            if build.guest == .macos {
                await slots.release(.builder(vm))
            }
            say(subject, Refusal(text: "to resume, " + refusal.text, key: "resume " + refusal.key), now: now)
            return
        }
        said[subject] = nil
        underWay?.build?.suspendedFor += now - (build.suspendedAt ?? now)
        underWay?.build?.suspendedAt = nil
        build.control?.grantResume()
    }

    // Facts boots first, then ready images, each against its own platform's idleness. A place one platform refuses
    // holds back the rest of that platform in this pass, and lets the other try.
    private func start(_ verdicts: [GuestOS: ToolCacheIdle.Verdict], demand: Demand, now: ContinuousClock.Instant) async {
        await builds.endLongSuspensions()
        let waitedFor = ConfigValidator.unique(demand.versionFacts).compactMap { image in bases.first { $0.config.vm.source.resolvedSource == image }?.config.vm.source }
        var facts = await builds.factsWanted
        for source in await builds.versionFactsWanted(waitedFor) where !facts.contains(where: { $0.resolvedSource == source.resolvedSource }) {
            facts.append(source)
        }
        let ready = await builds.readyImages
        guard !facts.isEmpty || !ready.isEmpty else {
            said = [:]
            return
        }
        var refused = Set<GuestOS>()
        for source in facts {
            let subject = "system check boot of image \(source.resolvedSource)"
            let takers = bases.filter { $0.config.vm.source.resolvedSource == source.resolvedSource }
            let guest = takers.first.flatMap { guestDetector.guest(for: $0.config.vm) } ?? .macos
            let verdict = verdicts[guest] ?? .busy(.noPlace)
            guard !refused.contains(guest) else {
                continue
            }
            guard ToolCacheIdle.allowsFactsBoot(verdict) else {
                if case .busy(let reason) = verdict {
                    say(subject, Refusal(text: reason.text, key: reason.key), now: now)
                }
                continue
            }
            guard let base = await firstReady(takers, guest: guest, demand: demand) else {
                say(subject, Refusal(text: "the image is not on this Mac yet", key: "image"), now: now)
                continue
            }
            let vm = ImageFactsBoot.vmName(source)
            if let refusal = await take(vm, base: base, guest: guest, space: nil) {
                say(subject, refusal, now: now)
                refused.insert(guest)
                continue
            }
            said[subject] = nil
            underWay = UnderWay(vm: vm, what: "the system check boot of image \(source.resolvedSource)", guest: guest, build: nil)
            let builds = builds
            let config = base.config
            Task {
                await builds.factsBoot(base: config)
                await self.finished(vm)
            }
            return
        }
        let suspended = await builds.suspendedImages
        for image in suspended.isEmpty ? ready : ready.filter(suspended.contains) {
            guard let spec = await builds.spec(image) else {
                continue
            }
            let guest = spec.platform.guest
            let verdict = verdicts[guest] ?? .busy(.noPlace)
            guard !refused.contains(guest) else {
                continue
            }
            let name = "\(spec.name)\(guest == .linux ? " for \(spec.platform.title)" : "")"
            let subject = "tool cache build of \(name)"
            let first = builds.isFirstBuild(image)
            // A first build may start without the window once suspension is proven, which needs the base's key.
            let mayNeedKey: Bool = if case .settling = verdict { first && builds.suspension != nil } else { false }
            guard ToolCacheIdle.allowsBuild(verdict, firstBuild: first, suspensionProven: false) || mayNeedKey else {
                sayWaits(subject, verdict, now: now)
                continue
            }
            var chosen: Base?
            for source in await builds.baseSources(image) {
                let takers = bases.filter { base in
                    base.config.vm.source.resolvedSource == source && base.config.vm.resolvedToolCaches.contains { $0.builds && $0.image(for: spec.platform) == image }
                }
                if let base = await firstReady(takers, guest: guest, demand: demand) {
                    chosen = base
                    break
                }
            }
            guard let base = chosen else {
                say(subject, Refusal(text: "no image it may be built on is on this Mac yet", key: "image"), now: now)
                continue
            }
            var proven = false
            if let setup = builds.suspension {
                let key = await setup.host.key(platform: guest, softnet: base.config.vm.run.softnet)
                switch setup.store.verdict(for: key) {
                case .proven:
                    proven = true
                case .unavailable:
                    break
                case .unknown:
                    if let at = probedElsewhere[key], now - at < Self.probeElsewhereRetry {
                        say(subject, Refusal(text: "another sand proves suspension on this Mac for \(key.subject) now", key: "probe elsewhere"), now: now)
                        return
                    }
                    await probe(key, base: base, subject: subject, verdict: verdict, now: now)
                    return
                }
            }
            guard ToolCacheIdle.allowsBuild(verdict, firstBuild: first, suspensionProven: proven) else {
                sayWaits(subject, verdict, now: now)
                continue
            }
            let vm = ToolCacheBuildSpec.builderVM(image: image)
            let builderMb: Int = if case .known(let mb, _) = guestDetector.memoryMb(for: base.config.vm) { mb } else { 4_096 }
            if let refusal = await take(vm, base: base, guest: guest, space: await builds.space(image, builderMb: builderMb)) {
                say(subject, refusal, now: now)
                refused.insert(guest)
                continue
            }
            guard let claim = await builds.claim(image: image, by: vm) else {
                await release(vm)
                return
            }
            said[subject] = nil
            underWay = UnderWay(
                vm: vm, what: "the tool cache build of \(name)", guest: guest,
                build: Build(name: name, guest: guest, limit: spec.buildTimeout, since: now, base: base, control: await builds.control(image))
            )
            let builds = builds
            let config = base.config
            Task {
                await builds.build(claim, base: config, slot: guest == .linux ? "in room in the host budget" : "in a free macOS slot")
                await self.finished(vm)
            }
            return
        }
    }

    private func sayWaits(_ subject: String, _ verdict: ToolCacheIdle.Verdict, now: ContinuousClock.Instant) {
        switch verdict {
        case .busy(let reason):
            say(subject, Refusal(text: reason.text, key: reason.key), now: now)
        case .settling:
            say(subject, Refusal(text: "the Mac has to stay idle for \(DoctorJobs.describe(ToolCacheIdle.window)) first", key: "window"), now: now)
        case .idle:
            break
        }
    }

    // Before the first build that would rely on it, suspension is proven on a throwaway clone, placed like a facts
    // boot: a free place, never a warm runner's, in a pass in which the Mac is idle.
    private func probe(_ key: ToolCacheSuspension.Key, base: Base, subject: String, verdict: ToolCacheIdle.Verdict, now: ContinuousClock.Instant) async {
        guard ToolCacheIdle.allowsFactsBoot(verdict) else {
            if case .busy(let reason) = verdict {
                say(subject, Refusal(text: "to prove suspension first, " + reason.text, key: "probe " + reason.key), now: now)
            }
            return
        }
        let vm = ToolCacheSuspension.Probe.vmName(key, source: base.config.vm.source.resolvedSource)
        if let refusal = await take(vm, base: base, guest: key.platform, space: nil) {
            say(subject, refusal, now: now)
            return
        }
        underWay = UnderWay(vm: vm, what: "the suspension probe for \(key.subject)", guest: key.platform, build: nil)
        // Once another sand was found proving this key, the retries say nothing until one runs here.
        if probedElsewhere[key] == nil {
            logger.info("\(subject) waits while sand proves suspension on this Mac for \(key.subject) on a throwaway clone of \(base.config.vm.source.resolvedSource)")
        }
        let builds = builds
        let config = base.config
        Task {
            await builds.probe(base: config, key: key)
            // A probe that recorded nothing while another sand holds its lock was left to that sand.
            let elsewhere = builds.suspension?.store.verdict(for: key) == .unknown && builds.probedElsewhere(base: config, key: key)
            await self.probed(key, elsewhere: elsewhere, vm: vm)
        }
    }

    private func probed(_ key: ToolCacheSuspension.Key, elsewhere: Bool, vm: String) async {
        probedElsewhere[key] = elsewhere ? clock.instant() : nil
        await finished(vm)
    }

    // A builder or a facts boot pulls nothing inside the place it takes. An on-demand image is ready once the scheduler
    // has prepared it; a warm runner's image, which its runner pulls, once Tart lists it.
    private func firstReady(_ candidates: [Base], guest: GuestOS, demand: Demand) async -> Base? {
        for base in candidates where (guestDetector.guest(for: base.config.vm) ?? .macos) == guest {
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

    // The builder boots from the base's VM, so it takes what a VM of it would: a free slot for macOS, its memory and
    // cores in the ledger, room beside what is in use outside sand's guests, and room on disk. A build holds what it
    // writes there until it ends; a facts boot holds a boot's allowance.
    private func take(_ vm: String, base: Base, guest: GuestOS, space: ToolCacheBuilds.Space?) async -> Refusal? {
        if guest == .macos {
            if countsForeign {
                await countForeign()
            }
            guard await slots.takeBuilder(vm) else {
                return Refusal(text: ToolCacheIdle.Reason.noPlace.text, key: "slot")
            }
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

    // What a VM of the base takes in the ledger, or nil while the memory size of its image cannot be read.
    private func size(of base: Base, in memory: MemoryBudget) -> (mb: Int, cores: Int)? {
        var mb = 0
        if memory.limitsMemory {
            guard case .known(let size, _) = guestDetector.memoryMb(for: base.config.vm) else {
                return nil
            }
            mb = MemoryLimit.counted(size)
        }
        return (mb, memory.coreBudget == nil ? 0 : guestDetector.cpuCount(for: base.config.vm) ?? 0)
    }

    // A Linux builder's place: room in the host budget for a VM of the smallest Linux base, so a full budget breaks the
    // window as a full set of macOS slots does. A size sand cannot read yet is left to the take, which says why.
    private func linuxPlaces() async -> Int {
        guard let memory else {
            return 1
        }
        let linux = bases.filter { guestDetector.guest(for: $0.config.vm) == .linux }
        for base in linux {
            guard let size = size(of: base, in: memory) else {
                return 1
            }
            if await memory.hasRoom(mb: size.mb, cores: size.cores) {
                return 1
            }
        }
        return linux.isEmpty ? 1 : 0
    }

    private func takeMemory(_ vm: String, base: Base, memory: MemoryBudget) async -> Refusal? {
        guard let size = size(of: base, in: memory) else {
            return Refusal(text: "sand cannot read the memory size of image \(base.config.vm.source.resolvedSource) yet", key: "memory size")
        }
        let (mb, cores) = size
        if memory.limitsMemory {
            if let live = await hostLive?.ceiling(warm: false), live.outsideMb != nil {
                let view = await memory.view()
                let room = view.freeMb - (view.budgetMb - live.mb)
                guard mb <= room else {
                    return Refusal(text: "the builder needs \(MemoryText.describe(mb)) of memory, and what is in use outside sand's guests leaves \(MemoryText.describe(max(0, room)))", key: "live")
                }
            }
        }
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

    // At once, then every 5 minutes, for each job that waits for the slot the build holds. A build is ended for a job
    // only when a refusal that comes and goes lasts the quiet window; otherwise it runs at most what is left of its
    // limit.
    private func sayJobsWaiting(_ jobs: [QueuedJob], build: Build, reason: String, now: ContinuousClock.Instant, notNow: Bool = false) {
        let running = build.control?.runningSeconds ?? ToolCacheBuildCycle.seconds(now - build.since - build.suspendedFor)
        let left = max(1, Int(((build.limit - running) / 60).rounded(.up)))
        let window = DoctorJobs.describe(ToolCacheBuildCycle.quietWindow)
        sayEach(jobs, now: now) { job in
            let subject = "a queued job of \(Self.describe(job)) waits for \(Self.place(build.guest)) of the tool cache build of \(build.name)"
            if notNow {
                return "\(subject), which cannot suspend now (\(reason)); sand asks again at its next polls, and stops the build part way when no moment to suspend it comes within \(window) of the first refusal"
            }
            return "\(subject), which sand does not end for a job and cannot suspend now (\(reason)); it runs at most \(left)m more"
        }
    }

    // A facts boot or the suspension probe takes minutes and holds its place to the end.
    private func sayJobsWaiting(_ jobs: [QueuedJob], for what: String, guest: GuestOS, now: ContinuousClock.Instant) {
        sayEach(jobs, now: now) { job in
            "a queued job of \(Self.describe(job)) waits for \(Self.place(guest)) of \(what), which sand does not end for a job; it gives \(guest == .linux ? "that room" : "the slot") back when it ends"
        }
    }

    // What a build or a facts boot of the platform holds that a job of the platform waits for.
    static func place(_ guest: GuestOS) -> String {
        guest == .linux ? "the room in the host budget" : "the macOS slot"
    }

    private func sayEach(_ jobs: [QueuedJob], now: ContinuousClock.Instant, _ line: (QueuedJob) -> String) {
        var lines: [Int: ContinuousClock.Instant] = [:]
        for job in jobs {
            if let last = jobLines[job.id], now - last < Self.waitingJobRepeat {
                lines[job.id] = last
                continue
            }
            lines[job.id] = now
            logger.info("\(line(job))")
        }
        jobLines = lines
    }

    static func describe(_ job: QueuedJob) -> String {
        DoctorJobs.printable("\(job.repository) (\(job.labels.joined(separator: ", ")))")
    }
}
