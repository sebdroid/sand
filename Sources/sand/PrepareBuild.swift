import Foundation

// sand prepare's build phase. Only while no sand run serves on this Mac: a facts boot of each served image whose macOS
// version sand does not know, then every tool cache image the config needs that is missing or due, one at a time,
// github first and then by name. A backoff does not hold a build back, since the operator asked for it, and a failure
// is still recorded for the next sand run.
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
        ToolCacheBuilds.targets(vms: served, guest: guest, token: { _ in nil })
    }

    // Only the Apps of runners whose VMs take a cache that prepare may build and whose actions sand fetches from those
    // runners' own servers: every cache with actions.add, and a cache with steps only for runners on a server other than
    // github.com, where a step's action may live. Without them api.github.com is asked with no token, which skips
    // actions on other servers.
    func keyUses(images: Set<String>? = nil) -> [GitHubAppKeys.Use] {
        let wanted = plainTargets.filter { images?.contains($0.image) ?? true }
        let adding = Set(wanted.filter { !$0.spec.actionsAdd.isEmpty }.map(\.image))
        let stepping = Set(wanted.filter { !$0.spec.steps.isEmpty }.map(\.image))
        let sources = Set(served.filter { entry in
            let ownServer = (try? GitHubHost(serverUrl: entry.github?.serverUrl)).map { $0.apiURL != GitHubHost.dotCom.apiURL } ?? false
            return entry.vm.resolvedToolCaches.contains { $0.builds && (adding.contains($0.image) || (ownServer && stepping.contains($0.image))) }
        }.compactMap { $0.github?.privateKeySource })
        return GitHubAppKeys.uses(in: config).filter { sources.contains($0.source) }
    }

    func run() async throws -> Summary {
        var summary = Summary()
        guard !plainTargets.isEmpty else {
            return summary
        }
        let pending = ToolCacheBuilds.pending(config: config, only: only, guest: guest, facts: environment.facts, detector: environment.guestDetector, now: environment.now())
        let due = Set(pending.map(\.image))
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
            stateDirectory: stateDirectory, mode: .prepare
        ) else {
            return summary
        }
        await builds.cleanForPrepare()
        var order: [(image: String, spec: ToolCacheBuildSpec)] = []
        for image in await builds.images {
            if let spec = await builds.spec(image) {
                order.append((image, spec))
            }
        }
        order.sort { a, b in
            let builtIn = Config.ToolCacheCatalog.builtIn
            return a.spec.name == builtIn ? b.spec.name != builtIn : b.spec.name != builtIn && a.spec.name < b.spec.name
        }
        let bases = ToolCacheBuildPlacer.bases(
            routes: (try? ScheduledRoute.routes(config: config, only: only, guest: guest)) ?? [], warm: RunPlan(config: config, only: only, guest: guest).warm.map(\.config)
        )

        var last: String?
        var booted = Set<String>()
        for (image, _) in order {
            for unknown in await builds.unknownSources(image) {
                let source = unknown.resolvedSource
                guard booted.insert(source).inserted, let base = bases.first(where: { $0.config.vm.source.resolvedSource == source && guest($0.config.vm) != .linux }) else {
                    continue
                }
                if let stop = await refusalBeforeStart(environment, after: last) {
                    say(stop)
                    summary.left += leave(order[...], due: due, reason: Self.stopped)
                    return summary
                }
                serving.update { $0.factsBoot = source }
                await ImageFactsBoot(environment: environment, root: root).run(base: base.config)
                serving.update { $0.factsBoot = nil }
                if Task.isCancelled {
                    return summary
                }
            }
        }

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
                if let stop = await refusalBeforeStart(environment, after: last) {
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
                    say("\(title) (macOS \(ToolCacheBuildCycle.majorsText(lock.majors ?? []))) built in \(running) of its \(ToolCacheBuildSpec.durationText(spec.buildTimeout)) limit, \(ToolCacheBuildCycle.used(lock)) used")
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

    // The images from here on that are missing or due, each named with why it is left. Returns how many.
    private func leave(_ remaining: ArraySlice<(image: String, spec: ToolCacheBuildSpec)>, due: Set<String>, reason: String) -> Int {
        let left = remaining.filter { due.contains($0.image) }
        for entry in left {
            say("tool cache \(entry.spec.name) \(ToolCacheFiles(image: entry.image).stem) left: \(reason)")
        }
        return left.count
    }

    private func sayFailed(_ title: String, image: String) {
        let attempt = ToolCacheAttempt.read(ToolCacheGuard.directory(root: root, image: image))
        say("\(title) failed at \(attempt?.step ?? "build"): \(attempt?.reason ?? "no reason was recorded")")
    }

    // A sand run that serves builds what prepare leaves, unless its warm runners hold both macOS slots.
    private func sayServing(_ pending: [ToolCacheBuilds.Pending]) {
        let never = Set(ToolCacheBuilds.unbuildable(config: config, only: only, guest: guest, facts: environment.facts, detector: environment.guestDetector, now: environment.now()).map(\.name))
        var named = Set<String>()
        for entry in pending where named.insert(entry.name).inserted {
            if never.contains(entry.name) {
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

    // Before each facts boot and build: a run that waits to serve stops prepare, and so does a Mac whose macOS VMs leave
    // no room for a builder.
    private func refusalBeforeStart(_ environment: ToolCacheBuildEnvironment, after last: String?) async -> String? {
        if let waiting = waitingRun(after: last) {
            return waiting
        }
        return await macOSPlaceRefusal(environment)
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
        let names = running.count > 2 ? running.dropLast().joined(separator: ", ") + " and " + running.last! : running.joined(separator: " and ")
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
        for source in await builds.baseSources(image) {
            for base in bases where base.config.vm.source.resolvedSource == source && guest(base.config.vm) != .linux
                && base.config.vm.resolvedToolCaches.contains(where: { $0.builds && $0.image == image }) {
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
