import Foundation

// What sand reads of the Mac it runs on, in whole MiB.
struct HostFacts: Sendable, Equatable {
    let physicalMb: Int
    // Performance and efficiency cores together, since a guest's cores run on both.
    var cores = 8

    static var thisMac: HostFacts {
        HostFacts(physicalMb: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576), cores: ProcessInfo.processInfo.activeProcessorCount)
    }

    // Clamped far beyond any Mac, so a mistyped size in a config cannot overflow a sum.
    static func mb(gb: Int) -> Int {
        let limit = 1 << 40
        return max(-limit, min(gb, limit)) * 1024
    }
}

// Which boots also leave what is in use outside sand's guests: every boot, on-demand boots only, or none.
enum LiveCheck: String, Sendable, Equatable, CaseIterable {
    case all, onDemand, off
}

// host.memory resolved for one Mac, in whole MiB: the most sand's guests may be given together.
struct MemoryLimit: Sendable, Equatable {
    static let defaultReserveMb = 2048
    // Every VM counts at this much of what it is given, a margin over the host memory a VM takes beyond its guest's:
    // a macOS guest's process held within about 35 MiB of its size in testing.
    static let vmFactor = 1.05

    let physicalMb: Int
    let useMb: Int?
    let reserveMb: Int
    let liveCheck: LiveCheck

    init(physicalMb: Int, useMb: Int? = nil, reserveMb: Int = MemoryLimit.defaultReserveMb, liveCheck: LiveCheck = .all) {
        self.physicalMb = physicalMb
        self.useMb = useMb
        self.reserveMb = reserveMb
        self.liveCheck = liveCheck
    }

    // A value the validator refuses counts as not written.
    init(_ memory: HostConfig.Memory?, on mac: HostFacts) {
        let amount = { (text: String?) in text.flatMap { try? HostAmount.parse($0, as: .memory).get() } }
        self.init(
            physicalMb: mac.physicalMb,
            useMb: amount(memory?.use).map { $0.resolved(unit: 1 << 20, of: mac.physicalMb) },
            reserveMb: amount(memory?.reserve).map { $0.resolved(unit: 1 << 20, of: mac.physicalMb) } ?? Self.defaultReserveMb,
            liveCheck: memory?.liveCheck.flatMap(LiveCheck.init(rawValue:)) ?? .all
        )
    }

    var budgetMb: Int {
        max(0, min(useMb ?? Int.max, physicalMb - reserveMb))
    }

    // The memory for guests while `outsideMb` is in use outside them. The reserve comes on top, since macOS can start
    // background work at any time.
    func ceilingMb(outsideMb: Int?) -> Int {
        guard let outsideMb else {
            return budgetMb
        }
        return max(0, min(useMb ?? Int.max, physicalMb - max(0, outsideMb) - reserveMb))
    }

    // What a VM given `mb` counts as in every sum.
    static func counted(_ mb: Int) -> Int {
        Int((Double(max(0, mb)) * vmFactor).rounded(.up))
    }

    var usesLimit: Bool {
        useMb.map { $0 < physicalMb - reserveMb } ?? false
    }

    var reserveText: String {
        "host.memory.reserve \(MemoryText.describe(reserveMb))"
    }

    // 22 GB (24 GB on this Mac less host.memory.reserve 2 GB), or 15 GB (host.memory.use).
    var budgetText: String {
        "\(MemoryText.describe(budgetMb)) (\(usesLimit ? "host.memory.use" : "\(MemoryText.describe(physicalMb)) on this Mac less \(reserveText)"))"
    }

    // Why the memory for guests is what it is: (24 GB less host.memory.reserve 2 GB), or (host.memory.use).
    var source: String {
        usesLimit ? "(host.memory.use)" : "(\(MemoryText.describe(physicalMb)) less \(reserveText))"
    }
}

// host.cores resolved for one Mac: the most cores sand's VMs are given together, counted only when a key is set,
// since cores shared with other work slow a job down but never make it fail.
struct CoreLimit: Sendable, Equatable {
    let cores: Int
    let use: Int?
    let reserve: Int?

    var budget: Int {
        max(0, min(use ?? Int.max, cores - (reserve ?? 0)))
    }

    // nil when neither key is set or a value is one the validator refuses.
    init?(_ config: HostConfig.Cores?, on mac: HostFacts) {
        let amount = { (text: String?) in text.flatMap { try? HostAmount.parse($0, as: .cores).get().resolved(of: mac.cores) } }
        let use = amount(config?.use)
        let reserve = amount(config?.reserve)
        guard use != nil || reserve != nil else {
            return nil
        }
        self.init(cores: mac.cores, use: use, reserve: reserve)
    }

    init(cores: Int, use: Int? = nil, reserve: Int? = nil) {
        self.cores = cores
        self.use = use
        self.reserve = reserve
    }

    // 6 cores for guests (8 on this Mac less host.cores.reserve 2), or (host.cores.use 6).
    var source: String {
        if let use, use <= cores - (reserve ?? 0) {
            return "(host.cores.use \(use))"
        }
        return "(\(cores) on this Mac less host.cores.reserve \(reserve ?? 0))"
    }
}

extension Config {
    // nil while host.cores is unlimited or sets no limit.
    func coreLimit(on mac: HostFacts) -> CoreLimit? {
        guard case let .limited(cores) = host?.cores else {
            return nil
        }
        return CoreLimit(cores, on: mac)
    }

    // nil while host.memory is unlimited.
    func memoryLimit(on mac: HostFacts) -> MemoryLimit? {
        if case .unlimited = host?.memory {
            return nil
        }
        return MemoryLimit(host?.memory?.limits, on: mac)
    }

    var limitsMemory: Bool {
        host?.memory != .unlimited
    }
}

// Memory in GB of 1024 MiB, as vm.hardware.ramGb counts it, to a tenth.
enum MemoryText {
    // 8 GB, 8.4 GB.
    static func describe(_ mb: Int) -> String {
        "\(number(mb)) GB"
    }

    // 4 GB of the 24 GB, never below 0 GB.
    static func free(_ mb: Int, of total: Int) -> String {
        "\(describe(max(0, mb))) of the \(describe(total))"
    }

    // 16 of the 24 GB, 16.8 of the 22 GB.
    static func part(_ mb: Int, of total: Int) -> String {
        "\(number(mb)) of the \(describe(total))"
    }

    private static func number(_ mb: Int) -> String {
        let tenths = (abs(mb) * 10 + 512) / 1024
        let sign = mb < 0 && tenths > 0 ? "-" : ""
        return tenths % 10 == 0 ? "\(sign)\(tenths / 10)" : "\(sign)\(tenths / 10).\(tenths % 10)"
    }
}

// What a config gives its guests on one Mac, worked out from the config and the sizes Tart has on this Mac, for the
// start line, sand validate and sand doctor.
struct MemoryPlan {
    struct Entry {
        // A runner type or runners entry name; for a warm VM, the VM's name.
        let name: String
        // What sand doctor lists it under: a warm VM of a runner type under its type.
        let group: String
        let label: String
        let size: MemorySize
        let image: String
        let macOS: Bool
        // How many VMs of the route can run at once on demand, from its caps alone.
        var count: Int
    }

    let limit: MemoryLimit
    let warm: [Entry]
    let onDemand: [Entry]

    init(config: Config, detector: GuestOSDetector, limit: MemoryLimit, only: [String] = []) {
        self.limit = limit
        let guest = { (vm: Config.VM) in detector.guest(for: vm) }
        let routes = config.routes(guest: guest)
        let types = config.resolvedRunnerTypes
        warm = RunPlan(config: config, only: only, guest: guest).memoryReservers(guest: guest).map { warm in
            let vm = warm.config.vm
            let group = warm.routeIndex.map { routes[$0].name } ?? warm.config.name
            return Entry(name: warm.config.name, group: group, label: "warm VM \(warm.config.name)", size: detector.memoryMb(for: vm), image: vm.source.resolvedSource, macOS: guest(vm) != .linux, count: 1)
        }
        var routeLeft: [Int: Int] = [:]
        var typeLeft: [Int: Int] = [:]
        var serverLeft: [Int: Int] = [:]
        for (index, route) in routes.enumerated() where Config.serves(route.name, only: only) {
            routeLeft[index] = route.maxRunners.map { $0 - route.warm }
            if case let .runnerType(type, server, _) = route.source {
                if let cap = route.typeMaxRunners {
                    typeLeft[type] = (typeLeft[type] ?? cap) - route.warm
                }
                if let cap = route.serverMaxRunners {
                    serverLeft[server] = (serverLeft[server] ?? cap) - route.warm
                }
            }
        }
        var entries: [(index: Int, entry: Entry)] = []
        for (index, route) in routes.enumerated() where Config.serves(route.name, only: only) && route.isOnDemand {
            let vm: Config.VM?
            let label: String
            switch route.source {
            case let .runnerType(type, _, _):
                vm = types[type].vm
                label = "type \(route.name)"
            case let .runner(runner):
                vm = config.runners[runner].vm
                label = "runners entry \(route.name)"
            }
            guard let vm else {
                continue
            }
            entries.append((index, Entry(name: route.name, group: route.name, label: label, size: detector.memoryMb(for: vm), image: vm.source.resolvedSource, macOS: route.guest != .linux, count: 0)))
        }
        // The largest first, as an upper bound on what the caps and the two macOS slots let run at once. A route that
        // never fits beside the warm VMs runs nothing.
        var slotsLeft = ConfigValidator.macOSGuestsPerHost - warm.filter(\.macOS).count
        let room = limit.budgetMb - warm.compactMap(\.size.countedMb).reduce(0, +)
        for position in entries.indices.sorted(by: { (entries[$0].entry.size.countedMb ?? 0) > (entries[$1].entry.size.countedMb ?? 0) }) {
            let (index, entry) = entries[position]
            if let mb = entry.size.countedMb, mb > room {
                continue
            }
            let route = routes[index]
            var bounds = [routeLeft[index]]
            if case let .runnerType(type, server, _) = route.source {
                bounds += [typeLeft[type], serverLeft[server]]
            }
            let capped = bounds.compactMap { $0 }
            var count = capped.isEmpty ? (entry.macOS ? Int.max : 0) : max(0, capped.min() ?? 0)
            if entry.macOS {
                count = min(count, max(0, slotsLeft))
                slotsLeft -= count
            }
            routeLeft[index] = routeLeft[index].map { $0 - count }
            if case let .runnerType(type, server, _) = route.source {
                typeLeft[type] = typeLeft[type].map { $0 - count }
                serverLeft[server] = serverLeft[server].map { $0 - count }
            }
            entries[position].entry.count = count
        }
        onDemand = entries.map(\.entry)
    }

    var budgetMb: Int {
        limit.budgetMb
    }

    static func vm(of route: RunnerRoute, config: Config) -> Config.VM? {
        switch route.source {
        case let .runnerType(type, _, _):
            return config.resolvedRunnerTypes[type].vm
        case let .runner(index):
            return config.runners[index].vm
        }
    }

    var warmMb: Int {
        warm.compactMap(\.size.countedMb).reduce(0, +)
    }

    // An upper bound on the memory the config can give its guests at once: the warm VMs plus each on-demand route
    // at what its caps allow.
    var mostAtOnce: Int {
        warmMb + onDemand.map { ($0.size.countedMb ?? 0) * $0.count }.reduce(0, +)
    }

    // The lines sand run logs at start, with what is in use outside sand's guests when the live check reads it.
    func startLines(outsideMb: Int? = nil) -> [(level: LogLevel, text: String)] {
        var line = "memory for guests: \(limit.budgetText)"
        if !warm.isEmpty {
            line += "; warm VMs hold \(MemoryText.describe(warmMb)), \(MemoryText.describe(max(0, budgetMb - warmMb))) left for on-demand VMs"
        }
        switch limit.liveCheck {
        case .off:
            line += "; host.memory.liveCheck is off, so sand counts only what its guests are given"
        case .all, .onDemand:
            if let outsideMb {
                line += "; in use outside sand's guests now: \(MemoryText.describe(outsideMb)), so guests get \(MemoryText.describe(limit.ceilingMb(outsideMb: outsideMb))) now"
            }
            if limit.liveCheck == .onDemand {
                line += "; warm VMs boot without checking it"
            }
        }
        var lines: [(LogLevel, String)] = [(.info, line)]
        for entry in warm where entry.size == .notPulled {
            lines.append((.info, "the size of warm VM \(entry.name) is known once its image is pulled; on-demand VMs wait until then, or set vm.hardware.ramGb on it to count it from the start"))
        }
        return lines
    }

    static let unlimitedLine = "host.memory is unlimited, so sand does not add up the memory of its VMs"

    // Warnings only, since the Mac that checks may not be the host.
    var issues: [ConfigValidationIssue] {
        var messages: [String] = []
        let budget = MemoryText.describe(budgetMb)
        let warmKnown = warm.filter { $0.size.mb != nil }
        if warmMb > budgetMb {
            var held = 0
            var waiting: [String] = []
            for entry in warmKnown {
                let mb = entry.size.countedMb ?? 0
                if waiting.isEmpty, held + mb <= budgetMb {
                    held += mb
                } else {
                    waiting.append(entry.name)
                }
            }
            let verb = waiting.count == 1 ? "waits" : "wait"
            messages.append("warm VMs (\(warmKnown.map(\.name).joined(separator: ", "))) are given \(MemoryText.describe(warmMb)), more than the \(budget) for guests on this Mac \(limit.source); sand run boots them in config order while they fit, and \(ConfigValidator.list(waiting)) \(verb) for memory.")
        }
        var seen = Set<String>()
        let routes = onDemand.filter { seen.insert($0.label).inserted }
        var crowded: [String] = []
        for entry in routes {
            guard let mb = entry.size.countedMb else {
                continue
            }
            if mb > budgetMb {
                messages.append("\(entry.label) needs \(MemoryText.describe(mb)), more than the \(budget) for guests on this Mac; its jobs stay queued.")
            } else if mb > budgetMb - warmMb {
                crowded.append("\(entry.name) (\(MemoryText.describe(mb)))")
            }
        }
        // Warm VMs over the budget are told of above.
        if !crowded.isEmpty, warmMb <= budgetMb {
            messages.append("warm VMs hold \(MemoryText.part(warmMb, of: budgetMb)) for guests on this Mac, so the on-demand runners of \(ConfigValidator.list(crowded)) never boot.")
        }
        for entry in warm + routes {
            switch entry.size {
            case .known:
                continue
            case .notPulled:
                messages.append("the memory size of \(entry.label) is known only once \(entry.image) is pulled; set vm.hardware.ramGb to count it from the start.")
            case .unreadable(let path):
                messages.append("cannot read the memory size of \(entry.label) from Tart's config.json (\(path)); set vm.hardware.ramGb on it, or host.memory: unlimited.")
            }
        }
        return messages.map { .init(severity: .warning, message: $0) }
    }

    // sand doctor's memory block.
    var doctorLines: [String] {
        var lines = ["- memory: \(MemoryText.describe(limit.physicalMb)) on this Mac, \(limit.usesLimit ? "host.memory.use" : limit.reserveText), \(budget) for guests"]
        var names: [String] = []
        var rows: [String: (size: MemorySize, image: String, warm: Int, onDemand: Int)] = [:]
        for entry in warm.map({ ($0, true) }) + onDemand.map({ ($0, false) }) {
            let name = entry.0.group
            if rows[name] == nil {
                names.append(name)
                rows[name] = (entry.0.size, entry.0.image, 0, 0)
            }
            if entry.1 {
                rows[name]?.warm += 1
            } else {
                rows[name]?.onDemand += entry.0.count
            }
        }
        for name in names {
            guard let row = rows[name] else {
                continue
            }
            switch row.size {
            case .known(let mb, let origin):
                var parts = ["\(MemoryText.describe(mb)) (\(origin == .ramGb ? "vm.hardware.ramGb" : "image"))"]
                if row.warm > 0 {
                    parts.append("\(row.warm) warm")
                }
                if row.onDemand > 0 {
                    parts.append("on demand up to \(row.onDemand)")
                }
                lines.append("  \(name): \(parts.joined(separator: ", "))")
            case .notPulled:
                lines.append("  \(name): size known once \(row.image) is pulled")
            case .unreadable(let path):
                lines.append("  \(name): size unreadable in \(path)")
            }
        }
        let left = max(0, budgetMb - warmMb)
        let fits = onDemand.compactMap { entry -> String? in
            guard let mb = entry.size.countedMb, mb > 0, entry.count > 0 else {
                return nil
            }
            return "\(min(entry.count, left / mb)) \(entry.name) at a time"
        }
        var last = "  warm VMs: \(MemoryText.describe(warmMb)); \(MemoryText.describe(left)) left for on-demand VMs"
        if !fits.isEmpty {
            last += ", " + fits.joined(separator: ", ")
        }
        lines.append(last)
        return lines
    }

    private var budget: String {
        MemoryText.describe(budgetMb)
    }
}
