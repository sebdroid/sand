import Foundation

extension ToolCacheBuilds {
    // A cache sand builds for warm macOS runners that no build can reach while this config serves, because its warm
    // macOS VMs hold both slots and a build never takes a warm runner's slot.
    struct Unbuildable: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            // Every served warm macOS runner, since together they hold both slots.
            case noImage(warm: [String], vms: Int)
            case rebuild(reasons: [String], builtAt: Date, configChanged: Bool)
        }

        let name: String
        let stem: String
        let kind: Kind

        // A changed config is a warning; a newly served macOS version or a refresh that is due is an info line.
        var isWarning: Bool {
            switch kind {
            case .noImage:
                true
            case .rebuild(_, _, let configChanged):
                configChanged
            }
        }

        var text: String {
            switch kind {
            case let .noImage(warm, vms):
                return "tool cache \(name) has no image for macOS and cannot be built while sand serves this config: the warm macOS runners (\(ConfigValidator.list(warm)), \(vms) VMs) hold both macOS slots, and a build never takes a warm runner's slot. VMs boot without \(name) and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count by one."
            case let .rebuild(reasons, builtAt, _):
                return "tool cache \(name) (\(stem)) is due for a rebuild (\(reasons.joined(separator: ", "))) and cannot be rebuilt while sand serves this config: its warm macOS runners hold both macOS slots. VMs keep its current image, built \(ToolCacheDoctor.date(builtAt)). Run sand prepare while sand is stopped to rebuild it."
            }
        }
    }

    // An image the config builds that is missing, or due for a rebuild as far as its files and the facts tell.
    struct Pending: Sendable, Equatable {
        struct Rebuild: Sendable, Equatable {
            let reasons: [String]
            let builtAt: Date
            let configChanged: Bool
        }

        let name: String
        let stem: String
        let image: String
        // nil while there is no image yet.
        let rebuild: Rebuild?
        var platform: ToolCachePlatform = .macOS
    }

    // Worked out offline, from the config, each image and its lock file, and the facts files. A served macOS version
    // the lock file does not list may add versions, so it counts as a reason a rebuild is due; GitHub's list is not read.
    // An image sand did not build, or one replaced by hand, is never pending.
    static func pending(
        config: Config, only: [String], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector, now: Date
    ) -> [Pending] {
        let served = RunPlan(config: config, only: only, guest: guest).warm.map(\.config.vm)
            + config.routes(guest: guest).filter { $0.isOnDemand && Config.serves($0.name, only: only) }.compactMap { MemoryPlan.vm(of: $0, config: config) }
        return targets(vms: served.map { ($0, nil) }, guest: guest, facts: facts, detector: detector, token: { _ in nil }).compactMap { target in
            let image = target.spec.image
            let name = target.spec.name
            let stem = ToolCacheFiles(image: image).stem
            guard let identity = toolCacheFileIdentity(image) else {
                return Pending(name: name, stem: stem, image: image, rebuild: nil, platform: target.spec.platform)
            }
            guard case .lock(let lock) = ToolCacheLock.read(ToolCacheFiles(image: image).lockFile), lock.image.inode == identity.inode else {
                return nil
            }
            var reasons: [String] = []
            let changed = lock.fingerprint != target.spec.fingerprint
            if changed {
                reasons.append("the config changed")
            }
            let recorded = lock.majors ?? []
            let added = target.servedMajors(facts: facts, detector: detector, recorded: recorded).filter { !recorded.contains($0) }
            if !added.isEmpty {
                reasons.append("macOS \(ToolCacheBuildCycle.majorsText(added)) \(added.count > 1 ? "are" : "is") now served")
            }
            if let seconds = target.spec.refresh.seconds, now >= lock.checkedAt.addingTimeInterval(TimeInterval(seconds)) {
                reasons.append("\(ToolCacheBuildSpec.durationText(TimeInterval(seconds))) since it was last checked")
            }
            return reasons.isEmpty ? nil : Pending(name: name, stem: stem, image: image, rebuild: .init(reasons: reasons, builtAt: lock.builtAt, configChanged: changed), platform: target.spec.platform)
        }
    }

    // The pending images that warm macOS runners take while those runners hold both slots, so that sand validate,
    // sand run and sand doctor agree.
    static func unbuildable(
        config: Config, only: [String], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector, now: Date
    ) -> [Unbuildable] {
        let warm = warmMacOS(config: config, only: only, guest: guest)
        let vms = warm.reduce(0) { $0 + $1.count }
        guard vms >= MacOSSlots.capacity else {
            return []
        }
        return pending(config: config, only: only, guest: guest, facts: facts, detector: detector, now: now).compactMap { pending in
            let takers = warm.filter { group in
                group.vm.resolvedToolCaches.contains { cache in
                    guard cache.builds, cache.image == pending.image else {
                        return false
                    }
                    guard group.vm.toolCaches == nil, cache.name == Config.ToolCacheCatalog.builtIn else {
                        return true
                    }
                    return ImageFactsStore.key(for: group.vm.source, detector: detector).flatMap { facts?.load($0) }?.implicitGithubRefusal == nil
                }
            }
            guard !takers.isEmpty else {
                return nil
            }
            guard let rebuild = pending.rebuild else {
                return .init(name: pending.name, stem: pending.stem, kind: .noImage(warm: warm.map(\.name), vms: vms))
            }
            return .init(name: pending.name, stem: pending.stem, kind: .rebuild(reasons: rebuild.reasons, builtAt: rebuild.builtAt, configChanged: rebuild.configChanged))
        }
    }

    // Whether the warm VMs of the config leave a builder of this VM no memory or no cores in the host budget, as an
    // on-demand VM of it would never fit beside them.
    static func warmLeavesNoBudget(config: Config, only: [String], detector: GuestOSDetector, host: HostFacts, builder: Config.VM) -> Bool {
        if let limit = config.memoryLimit(on: host), case .known(let mb, _) = detector.memoryMb(for: builder) {
            let plan = MemoryPlan(config: config, detector: detector, limit: limit, only: only)
            if MemoryLimit.counted(mb) > plan.budgetMb - plan.warmMb {
                return true
            }
        }
        if let cores = config.coreLimit(on: host), let need = detector.cpuCount(for: builder) {
            return need > cores.budget - CorePlan(config: config, detector: detector, host: host, only: only).warmCores
        }
        return false
    }

    // How many of the served warm VMs count as macOS, which together may hold both slots.
    static func warmMacOSVMs(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> Int {
        warmMacOS(config: config, only: only, guest: guest).reduce(0) { $0 + $1.count }
    }

    // The served warm VMs that count as macOS, as ConfigValidator.validateMacOSGuests counts them: those known to boot
    // macOS and those whose guest sand cannot tell yet.
    private static func warmMacOS(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> [(name: String, count: Int, vm: Config.VM)] {
        let types = config.resolvedRunnerTypes
        let runners = config.runners.filter { $0.resolvedWarm > 0 && Config.serves($0.name, only: only) }.map { (name: "runner \($0.name)", count: $0.resolvedWarm, vm: $0.vm) }
        let routes = config.routes(guest: guest).filter { route in
            guard case .runnerType = route.source else {
                return false
            }
            return route.warm > 0 && Config.serves(route.name, only: only)
        }.compactMap { route in
            MemoryPlan.vm(of: route, config: config).map { (name: route.title, count: route.warm, vm: $0) }
        }
        let scripts = config.script.compactMap { entry -> (name: String, count: Int, vm: Config.VM)? in
            guard entry.resolvedWarm > 0, Config.serves(entry.name, only: only), let type = config.scriptRunnerType(entry), let vm = types[type].vm else {
                return nil
            }
            return (entry.label, entry.resolvedWarm, vm)
        }
        return (runners + routes + scripts).filter { guest($0.vm) != .linux }
    }
}
