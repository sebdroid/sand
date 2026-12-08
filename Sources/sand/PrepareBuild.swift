import Foundation

// sand prepare's build phase. Only while no sand run serves on this Mac: a facts boot of each served image whose facts
// sand does not know, macOS and Linux, then every tool cache image the config needs that is missing or due, one at a
// time, github first and then by name, and within a cache macOS first and then each Ubuntu by its version. A backoff
// does not hold a build back, since the operator asked for it, and a failure is still recorded for the next sand run.
struct PrepareBuild: Sendable {
    struct Summary: Sendable, Equatable {
        var built = 0
        var upToDate = 0
        var failed = 0
        // Left because a sand run serves or waits to serve, the macOS slots are full, or an image is missing.
        var left = 0

        var exitCode: Int32 {
            failed > 0 ? 1 : left > 0 ? 75 : 0
        }

        var line: String {
            "prepare complete: \(built) built, \(upToDate) up to date, \(failed) failed\(left > 0 ? ", \(left) left" : "")"
        }
    }

    static let slot = "while no sand run serves"

    let config: Config
    let only: [String]
    let stateDirectory: URL
    let environment: ToolCacheBuildEnvironment
    // What the host budget is worked out on, as sand run reads it.
    var host = HostFacts.thisMac
    var loadKeys: @Sendable ([GitHubAppKeys.Use]) async throws -> GitHubAppKeys = { try await RunSetup.loadKeys($0) }
    let logger: Logger

    private var root: URL {
        ToolCacheGuard.root(stateDirectory: stateDirectory)
    }

    private var guest: @Sendable (Config.VM) -> GuestOS? {
        let detector = environment.guestDetector
        return { detector.guest(for: $0) }
    }

    private func say(_ line: String) {
        logger.info("prepare: \(line)")
    }

    // The served VMs that take tool caches, with the GitHub settings their runners sign with: the on-demand routes'
    // first, then the warm runners.
    private var served: [(vm: Config.VM, github: Config.Provisioner.GitHub?)] {
        let routes = ((try? ScheduledRoute.routes(config: config, only: only, guest: guest)) ?? []).filter { $0.served && $0.onDemand }
        let warm = RunPlan(config: config, only: only, guest: guest).warm
        return routes.map { ($0.runnerConfig.vm, $0.runnerConfig.provisioner.github) } + warm.map { ($0.config.vm, $0.config.provisioner.github) }
    }

    private var plainTargets: [ToolCacheBuildTarget] {
        ToolCacheBuilds.targets(vms: served, guest: guest, facts: environment.facts, detector: environment.guestDetector, token: { _ in nil })
    }

    private var unknownLinux: [Config.VMSource] {
        ToolCacheBuilds.unknownLinux(vms: served, warm: [], guest: guest, facts: environment.facts, detector: environment.guestDetector).map(\.source)
    }

    // The served images whose version label sand does not know, which a facts boot reads even with no cache to build.
    private var unknownVersions: [Config.VMSource] {
        ToolCacheBuilds.unknownVersions(config: config, only: only, guest: guest, facts: environment.facts, detector: environment.guestDetector)
    }

    // Only the Apps of runners whose VMs take a cache that prepare may build and whose actions sand fetches from those
    // runners' own servers: every cache with actions.add, and a cache with steps only for runners on a server other than
    // github.com, where a step's action may live. Without them api.github.com is asked with no token, which skips
    // actions on other servers. A Linux VM whose image's facts are not known yet counts with every cache it takes, since
    // its images are missing.
    func keyUses(images: Set<String>? = nil) -> [GitHubAppKeys.Use] {
        let wanted = plainTargets.filter { images?.contains($0.image) ?? true }
        let adding = Set(wanted.filter { !$0.spec.actionsAdd.isEmpty }.map(\.image))
        let stepping = Set(wanted.filter { !$0.spec.steps.isEmpty }.map(\.image))
        let unknown = Set(unknownLinux.map(\.resolvedSource))
        let sources = Set(served.filter { entry in
            let ownServer = (try? GitHubHost(serverUrl: entry.github?.serverUrl)).map { $0.apiURL != GitHubHost.dotCom.apiURL } ?? false
            let caches = entry.vm.resolvedToolCaches.filter(\.builds)
            if unknown.contains(entry.vm.source.resolvedSource) {
                return caches.contains { !($0.definition.actions?.add ?? []).isEmpty || (ownServer && !($0.definition.steps ?? []).isEmpty) }
            }
            guard let platform = ToolCacheBuilds.platform(of: entry.vm, guest: guest(entry.vm), facts: environment.facts, detector: environment.guestDetector) else {
                return false
            }
            return caches.compactMap { $0.image(for: platform) }.contains { adding.contains($0) || (ownServer && stepping.contains($0)) }
        }.compactMap { $0.github?.privateKeySource })
        return GitHubAppKeys.uses(in: config).filter { sources.contains($0.source) }
    }

    func run() async throws -> Summary {
        var summary = Summary()
        let versions = unknownVersions
        guard !plainTargets.isEmpty || !unknownLinux.isEmpty || !versions.isEmpty else {
            return summary
        }
        let pending = ToolCacheBuilds.pending(config: config, only: only, guest: guest, facts: environment.facts, detector: environment.guestDetector, now: environment.now())
        var due = Set(pending.map(\.image))
        let serving: ServeLock
        switch ServeLock.exclusive(root: root, now: environment.now()) {
        case .held(let held):
            serving = held
        case .busy(let other?):
            if !due.isEmpty {
                say("sand prepare (pid \(other.pid)) is already building tool caches on this Mac, so this one builds nothing")
            }
            summary.left = due.count
            return summary
        case .busy(nil):
            sayServing(pending)
            if !versions.isEmpty {
                say("a sand run serves on this Mac, so prepare boots nothing to read which system \(ConfigValidator.prose(versions.map(\.resolvedSource))) \(versions.count == 1 ? "runs" : "run"); sand run reads it when a VM of the image boots, or with a short system check boot for a queued job that asks for the version label")
            }
            summary.left = due.count
            return summary
        case .failed(let reason):
            logger.error("prepare: \(reason); it builds no tool cache")
            summary.failed = 1
            return summary
        }
        defer { serving.release() }

        // Keys are loaded only when an image that is missing or due fetches actions with them.
        let uses = keyUses(images: due)
        let keys = uses.isEmpty ? GitHubAppKeys() : try await loadKeys(uses)
        var environment = environment
        environment.writer = .prepare
        guard let builds = RunSetup.makeToolCacheBuilds(
            config: config, only: only, guest: guest, keys: keys, credentials: GitHubCredentialCache(), environment: environment,
            stateDirectory: stateDirectory, host: host, mode: .prepare
        ) else {
            return summary
        }
        await builds.cleanForPrepare()
        let bases = ToolCacheBuildPlacer.bases(
            routes: (try? ScheduledRoute.routes(config: config, only: only, guest: guest)) ?? [], warm: RunPlan(config: config, only: only, guest: guest).warm.map(\.config)
        )

        var last: String?
        var booted = Set<String>()
        var unknown = await builds.unknownLinuxSources
        for image in await builds.images {
            unknown += await builds.unknownSources(image)
        }
        unknown += versions
        for source in unknown.map(\.resolvedSource) {
            guard booted.insert(source).inserted, let base = bases.first(where: { $0.config.vm.source.resolvedSource == source }) else {
                continue
            }
            if let stop = await refusalBeforeStart(environment, for: guest(base.config.vm) ?? .macos, builder: base.config.vm, after: last) {
                say(stop)
                summary.left += leave(await order(builds), due: due, reason: Self.stopped)
                return summary
            }
            serving.update { $0.factsBoot = source }
            await ImageFactsBoot(environment: environment, root: root).run(base: base.config)
            serving.update { $0.factsBoot = nil }
            if Task.isCancelled {
                return summary
            }
        }
        // A Linux image is known only once a facts boot or a VM said which Ubuntu it runs.
        await builds.refreshTargets()
        let order = await order(builds)
        due.formUnion(order.filter { toolCacheFileIdentity($0.image) == nil }.map(\.image))

        for (index, (image, spec)) in order.enumerated() {
            let title = "tool cache \(spec.name) \(ToolCacheFiles(image: image).stem)"
            if let stop = waitingRun(after: last) {
                say(stop)
                summary.left += leave(order[index...], due: due, reason: Self.stopped)
                return summary
            }
            serving.update {
                $0.cache = spec.name
                $0.image = image
                $0.since = environment.now()
            }
            let phase = await builds.prepareNow(image)
            switch phase {
            case .ready:
                guard let base = await base(for: image, builds: builds, bases: bases, environment: environment) else {
                    await builds.abandon(image)
                    say("\(title) left: no image it may be built on is on this Mac")
                    summary.left += 1
                    continue
                }
                if let stop = await refusalBeforeStart(environment, for: spec.platform.guest, builder: base.config.vm, after: last) {
                    await builds.abandon(image)
                    say(stop)
                    summary.left += leave(order[index...], due: due.union([image]), reason: Self.stopped)
                    return summary
                }
                guard let claim = await builds.claim(image: image, by: ToolCacheBuildSpec.builderVM(image: image)) else {
                    say("\(title) left: its build could not start")
                    summary.left += 1
                    continue
                }
                await builds.build(claim, base: base.config, slot: Self.slot)
                last = title
                if Task.isCancelled {
                    return summary
                }
                if case .idle = await builds.phase(image), case .lock(let lock) = ToolCacheLock.read(ToolCacheFiles(image: image).lockFile) {
                    let running = DoctorJobs.describe(.seconds(Int(lock.runningSeconds ?? 0)))
                    let served = spec.platform == .macOS ? "macOS \(ToolCacheBuildCycle.majorsText(lock.majors ?? []))" : spec.platform.title
                    say("\(title) (\(served)) built in \(running) of its \(ToolCacheBuildSpec.durationText(spec.buildTimeout)) limit, \(ToolCacheBuildCycle.used(lock)) used")
                    summary.built += 1
                } else {
                    sayFailed(title, image: image)
                    summary.failed += 1
                }
            case .idle:
                let built: String = if case .lock(let lock) = ToolCacheLock.read(ToolCacheFiles(image: image).lockFile) { ToolCacheDoctor.date(lock.builtAt) } else { "before" }
                say("\(title) up to date (built \(built))")
                summary.upToDate += 1
            case .operatorImage, .replacedByHand:
                say("\(title) is used as it is: sand did not build it, or it was replaced by hand")
                summary.upToDate += 1
            case .elsewhere(let pid):
                say("\(title) left: pid \(pid.map(String.init) ?? "unknown") builds it")
                summary.left += 1
            case .otherProcess(let pid):
                say("\(title) left: another sand (pid \(pid)) built it with other settings and still runs")
                summary.left += 1
            case .due:
                if Task.isCancelled {
                    return summary
                }
                say("\(title) left: its build could not start")
                summary.left += 1
            default:
                sayFailed(title, image: image)
                summary.failed += 1
            }
        }
        return summary
    }

    static let stopped = "prepare stopped before it"

    // github first, then by name, and within a cache macOS first and then each Ubuntu by its version. Each image is one
    // cache and platform, so the order is total.
    private func order(_ builds: ToolCacheBuilds) async -> [(image: String, spec: ToolCacheBuildSpec)] {
        var order: [(image: String, spec: ToolCacheBuildSpec)] = []
        for image in await builds.images {
            if let spec = await builds.spec(image) {
                order.append((image, spec))
            }
        }
        let builtIn = Config.ToolCacheCatalog.builtIn
        return order.sorted { a, b in
            if a.spec.name != b.spec.name {
                return a.spec.name == builtIn ? true : b.spec.name == builtIn ? false : a.spec.name < b.spec.name
            }
            return a.spec.platform < b.spec.platform
        }
    }

    // The images from here on that are missing or due, each named with why it is left. Returns how many.
    private func leave<Remaining: Collection>(_ remaining: Remaining, due: Set<String>, reason: String) -> Int where Remaining.Element == (image: String, spec: ToolCacheBuildSpec) {
        let left = remaining.filter { due.contains($0.image) }
        for entry in left {
            say("tool cache \(entry.spec.name) \(ToolCacheFiles(image: entry.image).stem) left: \(reason)")
        }
        return left.count
    }

    private func sayFailed(_ title: String, image: String) {
        let attempt = ToolCacheAttempt.read(ToolCacheGuard.directory(root: root, image: image))
        say("\(title) \(ToolCacheBuildFailure.failed(attempt?.step ?? "build")): \(attempt?.reason ?? "no reason was recorded")")
    }

    // A sand run that serves builds what prepare leaves, unless its warm runners hold the place a build needs.
    private func sayServing(_ pending: [ToolCacheBuilds.Pending]) {
        let unbuildable = ToolCacheBuilds.unbuildable(config: config, only: only, guest: guest, facts: environment.facts, detector: environment.guestDetector, host: host, now: environment.now())
        let never = Set(unbuildable.map { "\($0.name) \($0.stem)" })
        var named = Set<String>()
        for entry in pending where named.insert("\(entry.name) \(entry.platform.guest)").inserted {
            if entry.platform != .macOS, never.contains("\(entry.name) \(entry.stem)") {
                say("a sand run serves on this Mac and its warm runners leave the builder of \(entry.name) for \(entry.platform.title) no room in the host budget, so it is never built while it runs; stop it, run sand prepare, then start it again")
            } else if entry.platform != .macOS {
                say("a sand run serves on this Mac, so prepare builds nothing; it builds \(entry.name) for \(entry.platform.title) itself at an idle moment with room in the host budget")
            } else if never.contains("\(entry.name) \(entry.stem)") {
                say("a sand run serves on this Mac and its warm runners hold both macOS slots, so \(entry.name) is never built while it runs; stop it, run sand prepare, then start it again")
            } else {
                say("a sand run serves on this Mac, so prepare builds nothing; it builds \(entry.name) itself at an idle moment with a free macOS slot")
            }
        }
    }

    // A run that waits to serve stops prepare before its next image.
    private func waitingRun(after last: String?) -> String? {
        guard ServeLock.runWaits(root: root) else {
            return nil
        }
        return "a sand run is waiting to serve, so prepare stops \(last.map { "after \($0)" } ?? "before it builds anything"); stop sand and run sand prepare again to build the rest"
    }

    // Before each facts boot and build: a run that waits to serve stops prepare, and so does a Mac whose VMs leave no
    // place for the VM it boots: one of Apple's two for macOS, its memory and cores in the host budget for Linux.
    private func refusalBeforeStart(_ environment: ToolCacheBuildEnvironment, for guest: GuestOS, builder: Config.VM, after last: String?) async -> String? {
        if let waiting = waitingRun(after: last) {
            return waiting
        }
        return guest == .macos ? await macOSPlaceRefusal(environment) : await budgetRefusal(environment, builder: builder)
    }

    // Every VM that runs on this Mac counts against the host budget, whoever started it, and a suspended one does not.
    private func budgetRefusal(_ environment: ToolCacheBuildEnvironment, builder: Config.VM) async -> String? {
        guard let listed = try? await environment.tart.list() else {
            return nil
        }
        let detector = environment.guestDetector
        let running = listed.filter(\.running).map(\.name).sorted()
        func refusal(left: String, of budget: String, need: String) -> String {
            let leaving = running.isEmpty ? "\(budget) is \(left)" : "the VMs that run on this Mac (\(Self.names(running))) leave \(left) of \(budget)"
            return "\(leaving), and a VM of \(builder.source.resolvedSource) needs \(need), so no builder can boot; \(running.isEmpty ? "raise the limit" : "stop one") and run sand prepare again"
        }
        if let limit = config.memoryLimit(on: host), case .known(let mb, _) = detector.memoryMb(for: builder) {
            let need = MemoryLimit.counted(mb)
            let left = limit.budgetMb - running.reduce(0) { $0 + MemoryLimit.counted(detector.memoryMb(vmNamed: $1) ?? 0) }
            if need > left {
                return refusal(left: MemoryText.describe(max(0, left)), of: "the host.memory budget", need: MemoryText.describe(need))
            }
        }
        if let cores = config.coreLimit(on: host), let need = detector.cpuCount(for: builder) {
            let left = cores.budget - running.reduce(0) { $0 + (detector.cpuCount(vmNamed: $1) ?? 0) }
            if need > left {
                return refusal(left: "\(max(0, left)) cores", of: "what host.cores leaves for guests", need: "\(need)")
            }
        }
        return nil
    }

    private static func names(_ vms: [String]) -> String {
        vms.count > 2 ? vms.dropLast().joined(separator: ", ") + " and " + vms.last! : vms.joined(separator: " and ")
    }

    // A builder needs at most one other macOS VM running, since Apple allows two. A suspended VM does not run, and one
    // sand knows to boot Linux does not count.
    private func macOSPlaceRefusal(_ environment: ToolCacheBuildEnvironment) async -> String? {
        guard let listed = try? await environment.tart.list() else {
            return nil
        }
        let running = listed.filter { $0.running && environment.guestDetector.guest(vmNamed: $0.name) != .linux }.map(\.name).sorted()
        guard running.count >= MacOSSlots.capacity else {
            return nil
        }
        let names = Self.names(running)
        if Set(running).isSubset(of: ownVMs()) {
            return "\(names) are VMs a stopped sand run left running, so no builder can boot; sand destroy removes them, or the next sand run takes them over"
        }
        return "\(running.count) macOS VMs run on this Mac (\(names)), so no builder can boot; stop one and run sand prepare again"
    }

    // The VMs sand runs keep records of, warm and on demand.
    private func ownVMs() -> Set<String> {
        let warm = WarmRecords.scan(directory: WarmRecords.directory(stateDirectory: stateDirectory)).vms
        let onDemand = ((try? OnDemandStateStore.readWithoutLock(directory: stateDirectory)) ?? nil)?.runners.map(\.vm) ?? []
        return warm.union(onDemand)
    }

    // The first image the build may boot its builder from that is on this Mac: prepare pulls nothing in the middle.
    private func base(for image: String, builds: ToolCacheBuilds, bases: [ToolCacheBuildPlacer.Base], environment: ToolCacheBuildEnvironment) async -> ToolCacheBuildPlacer.Base? {
        guard let platform = await builds.spec(image)?.platform else {
            return nil
        }
        for source in await builds.baseSources(image) {
            for base in bases where base.config.vm.source.resolvedSource == source && (guest(base.config.vm) ?? .macos) == platform.guest
                && base.config.vm.resolvedToolCaches.contains(where: { $0.builds && $0.image(for: platform) == image }) {
                if base.config.vm.source.type == .local {
                    return base
                }
                if (try? await environment.tart.hasOCI(source: source)) == true {
                    return base
                }
            }
        }
        return nil
    }
}
