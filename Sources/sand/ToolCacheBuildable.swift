import Foundation

extension ToolCacheBuilds {
    // A cache sand builds for warm runners that no build can reach while this config serves: for macOS because its
    // warm macOS VMs hold both slots, for Ubuntu because its warm VMs leave a builder no memory or no cores in the host
    // budget. A build never takes a warm runner's place.
    struct Unbuildable: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            // Every served warm runner that holds the place, macOS ones for the slots and all for the host budget.
            case noImage(warm: [String], vms: Int)
            case rebuild(reasons: [String], builtAt: Date, configChanged: Bool)
        }

        let name: String
        let stem: String
        let kind: Kind
        var platform: ToolCachePlatform = .macOS
        // What a Linux builder lacks beside the warm VMs; nil for macOS, where it is a slot.
        var shortfall: BuilderShortfall? = nil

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
            switch (kind, shortfall) {
            case let (.noImage(warm, vms), nil):
                return "tool cache \(name) has no image for macOS and cannot be built while sand serves this config: the warm macOS runners (\(ConfigValidator.list(warm)), \(vms) VMs) hold both macOS slots, and a build never takes a warm runner's slot. VMs boot without \(name) and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count by one."
            case let (.noImage(warm, vms), .some(shortfall)):
                return "tool cache \(name) has no image for \(platform.title) and cannot be built while sand serves this config: its builder needs \(shortfall.need), but the warm runners (\(ConfigValidator.list(warm)), \(vms) VMs) hold \(shortfall.held), and a build never takes a warm runner's room. VMs boot without \(name) and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count."
            case let (.rebuild(reasons, builtAt, _), shortfall):
                let place = shortfall.map { "its warm runners leave its builder no \($0.resource) in the host budget" } ?? "its warm macOS runners hold both macOS slots"
                return "tool cache \(name) (\(stem)) is due for a rebuild (\(reasons.joined(separator: ", "))) and cannot be rebuilt while sand serves this config: \(place). VMs keep its current image, built \(ToolCacheDoctor.date(builtAt)). Run sand prepare while sand is stopped to rebuild it."
            }
        }
    }

    // What the warm VMs leave a builder short of in the host budget, which an on-demand VM of it would miss the same way.
    enum BuilderShortfall: Sendable, Equatable {
        case memory(needMb: Int, warmMb: Int, budgetMb: Int)
        case cores(need: Int, warm: Int, budget: Int)

        var resource: String {
            switch self {
            case .memory: "memory"
            case .cores: "cores"
            }
        }

        // Whether the builder would fit with no warm VM beside it, as under sand prepare.
        var fitsAlone: Bool {
            switch self {
            case let .memory(need, _, budget): need <= budget
            case let .cores(need, _, budget): need <= budget
            }
        }

        var need: String {
            switch self {
            case .memory(let need, _, _): "\(MemoryText.describe(need)) of memory"
            case .cores(let need, _, _): "\(need) cores"
            }
        }

        var held: String {
            switch self {
            case let .memory(_, warm, budget): "\(MemoryText.part(warm, of: budget)) of memory for guests"
            case let .cores(_, warm, budget): "\(warm) of the \(budget) cores for guests"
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
        // The images a builder of it may boot from.
        var sources: [String] = []
    }

    // Worked out offline, from the config, each image and its lock file, and the facts files. A served macOS version
    // the lock file does not list may add versions, so it counts as a reason a rebuild is due; GitHub's list is not read.
    // An image sand did not build, or one replaced by hand, is never pending.
    static func pending(
        config: Config, only: [String], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector, now: Date
    ) -> [Pending] {
        return targets(vms: servedVMs(config: config, only: only, guest: guest).map { ($0, nil) }, guest: guest, facts: facts, detector: detector, token: { _ in nil }).compactMap { target in
            let image = target.spec.image
            let name = target.spec.name
            let stem = ToolCacheFiles(image: image).stem
            guard let identity = toolCacheFileIdentity(image) else {
                return Pending(name: name, stem: stem, image: image, rebuild: nil, platform: target.spec.platform, sources: target.sources.map(\.resolvedSource))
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
            return reasons.isEmpty ? nil : Pending(name: name, stem: stem, image: image, rebuild: .init(reasons: reasons, builtAt: lock.builtAt, configChanged: changed), platform: target.spec.platform, sources: target.sources.map(\.resolvedSource))
        }
    }

    // The pending images that warm runners take while no build can reach them, so that sand validate, sand run and
    // sand doctor agree: a macOS image while the warm macOS runners hold both slots, an Ubuntu image while the warm VMs
    // leave every builder it may boot from no memory or no cores in the host budget. A builder that would not fit even
    // alone is left out, since stopping sand would not build it either.
    static func unbuildable(
        config: Config, only: [String], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector, host: HostFacts, now: Date
    ) -> [Unbuildable] {
        let warm = warmGroups(config: config, only: only, guest: guest)
        let macOS = warm.filter { guest($0.vm) != .linux }
        let macOSVMs = macOS.reduce(0) { $0 + $1.count }
        let candidates = servedVMs(config: config, only: only, guest: guest)
        return pending(config: config, only: only, guest: guest, facts: facts, detector: detector, now: now).compactMap { pending in
            let platform = pending.platform
            let takers = (platform == .macOS ? macOS : warm).filter { group in
                guard self.platform(of: group.vm, guest: guest(group.vm), facts: facts, detector: detector) == platform else {
                    return false
                }
                return group.vm.resolvedToolCaches.contains { cache in
                    guard cache.builds, cache.image(for: platform) == pending.image else {
                        return false
                    }
                    guard platform == .macOS, group.vm.toolCaches == nil, cache.name == Config.ToolCacheCatalog.builtIn else {
                        return true
                    }
                    return ImageFactsStore.key(for: group.vm.source, detector: detector).flatMap { facts?.load($0) }?.implicitGithubRefusal == nil
                }
            }
            guard !takers.isEmpty else {
                return nil
            }
            var shortfall: BuilderShortfall?
            if platform == .macOS {
                guard macOSVMs >= MacOSSlots.capacity else {
                    return nil
                }
            } else {
                let builders = candidates.filter { vm in
                    pending.sources.contains(vm.source.resolvedSource) && guest(vm) == .linux
                        && vm.resolvedToolCaches.contains { $0.builds && $0.image(for: platform) == pending.image }
                }
                let shortfalls = builders.map { builderShortfall(config: config, only: only, detector: detector, host: host, builder: $0) }
                guard !shortfalls.contains(where: { $0 == nil }), let found = shortfalls.compactMap({ $0 }).first(where: \.fitsAlone) else {
                    return nil
                }
                shortfall = found
            }
            let holders = shortfall == nil ? macOS : warm
            let kind: Unbuildable.Kind = pending.rebuild.map { .rebuild(reasons: $0.reasons, builtAt: $0.builtAt, configChanged: $0.configChanged) }
                ?? .noImage(warm: holders.map(\.name), vms: holders.reduce(0) { $0 + $1.count })
            return Unbuildable(name: pending.name, stem: pending.stem, kind: kind, platform: platform, shortfall: shortfall)
        }
    }

    // The VMs of the served warm runners and on-demand routes.
    private static func servedVMs(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> [Config.VM] {
        RunPlan(config: config, only: only, guest: guest).warm.map(\.config.vm)
            + config.routes(guest: guest).filter { $0.isOnDemand && Config.serves($0.name, only: only) }.compactMap { MemoryPlan.vm(of: $0, config: config) }
    }

    // What the warm VMs of the config leave a builder of this VM short of in the host budget, memory before cores, as an
    // on-demand VM of it would never fit beside them; nil when it fits.
    static func builderShortfall(config: Config, only: [String], detector: GuestOSDetector, host: HostFacts, builder: Config.VM) -> BuilderShortfall? {
        if let limit = config.memoryLimit(on: host), case .known(let mb, _) = detector.memoryMb(for: builder) {
            let plan = MemoryPlan(config: config, detector: detector, limit: limit, only: only)
            let need = MemoryLimit.counted(mb)
            if need > plan.budgetMb - plan.warmMb {
                return .memory(needMb: need, warmMb: plan.warmMb, budgetMb: plan.budgetMb)
            }
        }
        if let cores = config.coreLimit(on: host), let need = detector.cpuCount(for: builder) {
            let warm = CorePlan(config: config, detector: detector, host: host, only: only).warmCores
            if need > cores.budget - warm {
                return .cores(need: need, warm: warm, budget: cores.budget)
            }
        }
        return nil
    }

    // How many of the served warm VMs count as macOS, which together may hold both slots.
    static func warmMacOSVMs(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> Int {
        warmGroups(config: config, only: only, guest: guest).filter { guest($0.vm) != .linux }.reduce(0) { $0 + $1.count }
    }

    // The served warm runners with their VM counts. Those whose guest is not Linux count as macOS, as
    // ConfigValidator.validateMacOSGuests counts them: those known to boot macOS and those whose guest sand cannot tell yet.
    private static func warmGroups(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> [(name: String, count: Int, vm: Config.VM)] {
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
        return runners + routes + scripts
    }
}
