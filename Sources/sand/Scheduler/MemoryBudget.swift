import Foundation

struct MemoryNeverFits: Error, Equatable {
    let needMb: Int
    let budgetMb: Int
}

struct CoresNeverFit: Error, Equatable {
    let need: Int
    let budget: Int
}

// The ledger as the picker and the log lines see it, in MiB.
struct MemoryView: Sendable, Equatable {
    struct Holding: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case warm, reserved, onDemand, kept, foreign
        }

        let name: String
        let mb: Int
        let kind: Kind
        var cores = 0
    }

    let budgetMb: Int
    // What an on-demand boot may take: the budget less everything held, reserved or used unknown to sand.
    let freeMb: Int
    // Warm entries that hold or reserve memory.
    let warmMb: Int
    let foreignMb: Int
    let holders: [Holding]
    // Served warm entries whose size is known only once their image is pulled.
    let warmSizeUnknown: [String]
    // nil while host.cores sets no limit.
    var coreBudget: Int? = nil
    var freeCores = 0
    var warmCores = 0
    var foreignCores = 0
}

// The memory given to every VM this process runs, in the shape of MacOSSlots. Kept VMs count first, then warm
// entries in config order; an on-demand boot takes only memory that nobody holds, reserves or uses unknown to sand.
actor MemoryBudget {
    // Whether warm entries over the budget wait in config order; false lets them take their memory at once.
    static let admitsWarm = true

    enum Holder: Sendable, Hashable {
        case warm(String)
        case onDemand(String)
        case kept(String)
        case foreign(String)

        var name: String {
            switch self {
            case let .warm(name), let .onDemand(name), let .kept(name), let .foreign(name):
                return name
            }
        }
    }

    private struct Waiter {
        let mb: Int
        var cores = 0
        let continuation: CheckedContinuation<Void, Error>
    }

    nonisolated let budgetMb: Int
    // false when only cores are limited: memory is then counted against no budget.
    nonisolated let limitsMemory: Bool
    nonisolated let coreBudget: Int?
    private let admitsWarm: Bool
    private var heldCores: [Holder: Int] = [:]
    private var pendingCores: [String: Int] = [:]
    private var foreignCores: [String: Int] = [:]
    private var held: [(holder: Holder, mb: Int)] = []
    private var pending: [(name: String, mb: Int?)] = []
    private var order: [String] = []
    private var adoptedKept: [String: Int?] = [:]
    private var foreign: [String: Int] = [:]
    private var waiters: [String: Waiter] = [:]

    init(budgetMb: Int?, coreBudget: Int? = nil, warmReservations: [(name: String, mb: Int?)], warmCores: [String: Int] = [:], admitsWarm: Bool = MemoryBudget.admitsWarm) {
        self.budgetMb = budgetMb ?? HostAmount.largest
        limitsMemory = budgetMb != nil
        self.coreBudget = coreBudget
        self.admitsWarm = admitsWarm
        for reservation in warmReservations where !order.contains(reservation.name) {
            order.append(reservation.name)
            pending.append(reservation)
            pendingCores[reservation.name] = warmCores[reservation.name]
        }
    }

    // Grants the warm entry `mb`, or changes what it holds to `mb` when it holds memory already, and waits in config
    // order while that does not fit. A smaller size gives memory back at once.
    func acquireWarm(_ name: String, mb: Int, cores: Int = 0, logger: Logger) async throws {
        try checkNeverFits(mb: mb, cores: cores)
        let old = heldMb(of: .warm(name))
        if old == mb, heldCores[.warm(name)] ?? 0 == cores {
            return
        }
        if old == nil {
            reserve(name, mb: mb, cores: cores)
        }
        if fits(name, mb: mb, cores: cores) {
            grant(name, mb: mb, cores: cores)
            return
        }
        try Task.checkCancellation()
        let free = MemoryText.free(budgetMb - heldTotal - reservedBefore(name), of: budgetMb)
        if let coreBudget, fitsMemory(name, mb: mb) {
            let freeCores = max(0, coreBudget - coresHeldTotal - coresReservedBefore(name))
            let holding = heldCores.filter { $0.key != .warm(name) && $0.value > 0 }.map { "\($0.key.name) \($0.value)" }.sorted()
            let held = holding.isEmpty ? "" : " (held by \(holding.joined(separator: ", ")))"
            logger.info("waiting for cores: \(name) needs \(cores) cores; \(freeCores) of the \(coreBudget) cores for guests are free\(held)")
        } else if let old {
            logger.info("waiting for memory: the image of \(name) now gives its guest \(MemoryText.describe(mb)) instead of \(MemoryText.describe(old)); \(free) for guests is free\(blockers(of: name))")
        } else {
            logger.info("waiting for memory: \(name) needs \(MemoryText.describe(mb)); \(free) for guests is free\(blockers(of: name))")
        }
        let start = ContinuousClock.now
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[name] = Waiter(mb: mb, cores: cores, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(name) }
        }
        // A release can grant the memory after the wait was cancelled but before its cancellation handler ran.
        if Task.isCancelled {
            release(.warm(name))
            throw CancellationError()
        }
        logger.info("got memory after \(DoctorJobs.describe(start.duration(to: .now)))")
    }

    // A warm entry's size once its image is pulled, before it waits for a macOS slot, so on-demand boots no longer
    // wait for its size and cannot take its memory meanwhile.
    func setWarmSize(_ name: String, mb: Int, cores: Int = 0) throws {
        try checkNeverFits(mb: mb, cores: cores)
        if heldMb(of: .warm(name)) == nil {
            reserve(name, mb: mb, cores: cores)
        }
    }

    private func checkNeverFits(mb: Int, cores: Int) throws {
        guard admitsWarm else {
            return
        }
        if mb > budgetMb {
            throw MemoryNeverFits(needMb: mb, budgetMb: budgetMb)
        }
        if let coreBudget, cores > coreBudget {
            throw CoresNeverFit(need: cores, budget: coreBudget)
        }
    }

    // A warm entry whose image cannot be pulled stops holding on-demand boots back until a pull succeeds. Returns
    // whether it did hold them back.
    func forgetUnknownSize(_ name: String) -> Bool {
        guard pending.contains(where: { $0.name == name && $0.mb == nil }) else {
            return false
        }
        pending.removeAll { $0.name == name }
        pendingCores[name] = nil
        return true
    }

    // Whether the warm entry fits beside what is held and reserved before it, at a ceiling below the budget. Its own
    // reservation is left out, so nothing is counted twice.
    func fitsNow(_ name: String, mb: Int, ceilingMb: Int) -> Bool {
        heldTotal - (heldMb(of: .warm(name)) ?? 0) + reservedBefore(name) + mb <= ceilingMb
    }

    var holdsCores: Bool {
        coreBudget != nil
    }

    func heldBy(othersThan name: String) -> Int {
        heldTotal - (heldMb(of: .warm(name)) ?? 0) + reservedBefore(name)
    }

    func takeOnDemand(_ name: String, mb: Int, cores: Int = 0) -> Bool {
        if held.contains(where: { $0.holder == .onDemand(name) }) {
            return true
        }
        guard hasRoom(mb: mb, cores: cores) else {
            return false
        }
        held.append((.onDemand(name), mb))
        heldCores[.onDemand(name)] = cores
        return true
    }

    // A leftover VM of a warm entry that runs at start, at its own size. It takes the entry's own memory when the
    // entry's place in config order lets it, and the next VM boots under it. Otherwise it is held as kept, and the
    // entry's reservation waits until the kept memory is released.
    func adoptLeftover(_ name: String, mb: Int, cores: Int = 0) -> Holder {
        if heldMb(of: .warm(name)) != nil {
            return .warm(name)
        }
        let reservation = pending.first { $0.name == name }
        let coresFit = coreBudget.map { coresHeldTotal + pendingCoresTotal + cores <= $0 } ?? true
        let fitsNow = reservation != nil ? fits(name, mb: mb, cores: cores) : !admitsWarm || heldTotal + pendingKnownMb + mb <= budgetMb && coresFit
        if fitsNow {
            grant(name, mb: mb, cores: cores)
            return .warm(name)
        }
        if let reservation {
            pending.removeAll { $0.name == name }
            adoptedKept[name] = reservation.mb
        }
        foreign[name] = nil
        if heldMb(of: .kept(name)) == nil {
            held.append((.kept(name), mb))
            heldCores[.kept(name)] = cores
        }
        return .kept(name)
    }

    func addKept(_ name: String, mb: Int, cores: Int = 0) {
        guard heldMb(of: .kept(name)) == nil else {
            return
        }
        foreign[name] = nil
        foreignCores[name] = nil
        held.append((.kept(name), mb))
        heldCores[.kept(name)] = cores
    }

    // Running VMs sand did not start, with their sizes. They hold back on-demand boots only.
    func setForeign(_ sizes: [String: Int], cores: [String: Int] = [:]) {
        let heldNames = Set(held.map(\.holder.name))
        foreign = sizes.filter { !heldNames.contains(ToolCacheBuildSpec.placeName(of: $0.key)) }
        foreignCores = cores.filter { foreign[$0.key] != nil }
    }

    func release(_ holder: Holder) {
        switch holder {
        case let .foreign(name):
            foreign[name] = nil
            foreignCores[name] = nil
        case let .warm(name):
            pending.removeAll { $0.name == name }
            pendingCores[name] = nil
            held.removeAll { $0.holder == holder }
            heldCores[holder] = nil
            waiters.removeValue(forKey: name)?.continuation.resume(throwing: CancellationError())
        case let .kept(name):
            held.removeAll { $0.holder == holder }
            heldCores[holder] = nil
            if let size = adoptedKept.removeValue(forKey: name), !pending.contains(where: { $0.name == name }) {
                reserve(name, mb: size)
            }
        case .onDemand:
            held.removeAll { $0.holder == holder }
            heldCores[holder] = nil
        }
        grantWaiting()
    }

    // Whether an on-demand take of this size would fit now.
    func hasRoom(mb: Int, cores: Int = 0) -> Bool {
        mb <= freeForOnDemand && (coreBudget.map { cores <= $0 - coresHeldTotal - pendingCoresTotal - foreignCoresTotal } ?? true)
    }

    func view() -> MemoryView {
        let warmHeld = held.filter { if case .warm = $0.holder { true } else { false } }.map(\.mb).reduce(0, +)
        let holders = held.map { entry -> MemoryView.Holding in
            let kind: MemoryView.Holding.Kind = switch entry.holder {
            case .warm: .warm
            case .onDemand: .onDemand
            case .kept: .kept
            case .foreign: .foreign
            }
            return .init(name: entry.holder.name, mb: entry.mb, kind: kind, cores: heldCores[entry.holder] ?? 0)
        } + pending.compactMap { reservation in
            reservation.mb.map { .init(name: reservation.name, mb: $0, kind: .reserved, cores: pendingCores[reservation.name] ?? 0) }
        } + order.compactMap { name in
            let mb = growth(of: name)
            return mb > 0 ? .init(name: name, mb: mb, kind: .reserved) : nil
        } + foreign.sorted { $0.key < $1.key }.map { .init(name: $0.key, mb: $0.value, kind: .foreign, cores: foreignCores[$0.key] ?? 0) }
        let warmCores = heldCores.filter { if case .warm = $0.key { true } else { false } }.values.reduce(0, +) + pendingCoresTotal
        var view = MemoryView(
            budgetMb: budgetMb,
            freeMb: freeForOnDemand,
            warmMb: warmHeld + pendingKnownMb + growingMb,
            foreignMb: foreignMb,
            holders: holders,
            warmSizeUnknown: pending.filter { $0.mb == nil }.map(\.name)
        )
        view.coreBudget = coreBudget
        view.freeCores = coreBudget.map { $0 - coresHeldTotal - pendingCoresTotal - foreignCoresTotal } ?? 0
        view.warmCores = warmCores
        view.foreignCores = foreignCoresTotal
        return view
    }

    var hasForeign: Bool {
        !foreign.isEmpty
    }

    private var heldTotal: Int {
        held.map(\.mb).reduce(0, +)
    }

    private var coresHeldTotal: Int {
        heldCores.values.reduce(0, +)
    }

    private var pendingCoresTotal: Int {
        pending.compactMap { pendingCores[$0.name] }.reduce(0, +)
    }

    private var foreignCoresTotal: Int {
        foreignCores.values.reduce(0, +)
    }

    private func coresReservedBefore(_ name: String) -> Int {
        pending.filter { $0.name != name && rank($0.name) < rank(name) }.compactMap { pendingCores[$0.name] }.reduce(0, +)
    }

    private var pendingKnownMb: Int {
        pending.compactMap(\.mb).reduce(0, +)
    }

    // What warm entries whose image grew wait for beyond what they hold.
    private var growingMb: Int {
        order.map(growth(of:)).reduce(0, +)
    }

    private func growth(of name: String) -> Int {
        guard let waiter = waiters[name], let held = heldMb(of: .warm(name)) else {
            return 0
        }
        return max(0, waiter.mb - held)
    }

    private var foreignMb: Int {
        foreign.values.reduce(0, +)
    }

    private var freeForOnDemand: Int {
        budgetMb - heldTotal - pendingKnownMb - growingMb - foreignMb
    }

    private func heldMb(of holder: Holder) -> Int? {
        held.first { $0.holder == holder }?.mb
    }

    private func rank(_ name: String) -> Int {
        order.firstIndex(of: name) ?? order.count
    }

    // Known sizes of the warm entries waiting before this one in config order, and what the earlier ones' grown
    // images wait for.
    private func reservedBefore(_ name: String) -> Int {
        let pendingBefore = pending.filter { $0.name != name && rank($0.name) < rank(name) }.compactMap(\.mb).reduce(0, +)
        return pendingBefore + order.filter { $0 != name && rank($0) < rank(name) }.map(growth(of:)).reduce(0, +)
    }

    // Foreign VMs never hold a warm entry back.
    private func fits(_ name: String, mb: Int, cores: Int = 0) -> Bool {
        guard admitsWarm else {
            return true
        }
        let coresFit = coreBudget.map { coresHeldTotal - (heldCores[.warm(name)] ?? 0) + coresReservedBefore(name) + cores <= $0 } ?? true
        return fitsMemory(name, mb: mb) && coresFit
    }

    private func fitsMemory(_ name: String, mb: Int) -> Bool {
        heldTotal - (heldMb(of: .warm(name)) ?? 0) + reservedBefore(name) + mb <= budgetMb
    }

    private func reserve(_ name: String, mb: Int?, cores: Int? = nil) {
        if !order.contains(name) {
            order.append(name)
        }
        pending.removeAll { $0.name == name }
        let index = pending.firstIndex { rank($0.name) > rank(name) } ?? pending.endIndex
        pending.insert((name, mb), at: index)
        if let cores {
            pendingCores[name] = cores
        }
    }

    private func grant(_ name: String, mb: Int, cores: Int? = nil) {
        pending.removeAll { $0.name == name }
        if let cores {
            heldCores[.warm(name)] = cores
        } else if let reserved = pendingCores[name] {
            heldCores[.warm(name)] = reserved
        }
        pendingCores[name] = nil
        if let index = held.firstIndex(where: { $0.holder == .warm(name) }) {
            held[index].mb = mb
        } else {
            held.append((.warm(name), mb))
        }
        grantWaiting()
    }

    private func grantWaiting() {
        while let name = order.first(where: { name in waiters[name].map { fits(name, mb: $0.mb, cores: $0.cores) } ?? false }),
              let waiter = waiters.removeValue(forKey: name) {
            grant(name, mb: waiter.mb, cores: waiter.cores)
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(_ name: String) {
        waiters.removeValue(forKey: name)?.continuation.resume(throwing: CancellationError())
    }

    private func blockers(of name: String) -> String {
        let holding = held.filter { $0.holder != .warm(name) }.map { "\($0.holder.name) \(MemoryText.describe($0.mb))" }
        let reserved = pending.filter { $0.name != name && rank($0.name) < rank(name) }.compactMap { reservation in
            reservation.mb.map { "\(reservation.name) \(MemoryText.describe($0))" }
        }
        var parts: [String] = []
        if !holding.isEmpty {
            parts.append("held by \(holding.joined(separator: ", "))")
        }
        if !reserved.isEmpty {
            parts.append("reserved for \(reserved.joined(separator: ", "))")
        }
        return parts.isEmpty ? "" : " (\(parts.joined(separator: "; ")))"
    }
}
