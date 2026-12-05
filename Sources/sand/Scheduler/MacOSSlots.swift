import Foundation

// One count of the macOS VMs this process runs, since Apple's limit is per Mac. Kept VMs count first, then warm
// entries in config order; an on-demand boot takes only a slot that nobody holds, reserves, waits for or uses unknown to sand.
actor MacOSSlots {
    static let capacity = ConfigValidator.macOSGuestsPerHost

    enum Holder: Sendable, Hashable {
        case warm(String)
        case onDemand(String)
        case kept(String)
        case foreign(String)
        // A tool cache build in a slot nobody else held, named after its builder VM.
        case builder(String)

        var name: String {
            switch self {
            case let .warm(name), let .onDemand(name), let .kept(name), let .foreign(name), let .builder(name):
                return name
            }
        }
    }

    private let capacity: Int
    private var held: [Holder] = []
    private var pendingWarm: [String] = []
    private let reservationOrder: [String]
    private var adoptedKept: Set<String> = []
    private var foreign: [String] = []
    // The builder VM a warm runner runs in its own slot, so the VM is never counted as foreign.
    private var builders: [String: String] = [:]
    private var waiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var changeContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(capacity: Int = MacOSSlots.capacity, warmReservations: [String]) {
        self.capacity = capacity
        for name in warmReservations where !pendingWarm.contains(name) {
            pendingWarm.append(name)
        }
        reservationOrder = pendingWarm
    }

    func acquireWarm(_ name: String, guest: GuestOS?, logger: Logger) async throws -> Bool {
        if guest == .linux {
            pendingWarm.removeAll { $0 == name }
            if held.contains(.warm(name)) {
                release(.warm(name))
            } else {
                grantWaiting()
            }
            return false
        }
        if held.contains(.warm(name)) {
            return true
        }
        if !pendingWarm.contains(name) {
            pendingWarm.append(name)
        }
        if canGrant(name) {
            grant(name)
            return true
        }
        try Task.checkCancellation()
        logger.info("waiting for a macOS slot: \(blockers(of: name))")
        let start = ContinuousClock.now
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[name] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(name) }
        }
        // A release can grant the slot after the wait was cancelled but before its cancellation handler ran.
        if Task.isCancelled {
            release(.warm(name))
            throw CancellationError()
        }
        logger.info("got a macOS slot after \(DoctorJobs.describe(start.duration(to: .now)))")
        return true
    }

    func release(_ holder: Holder) {
        switch holder {
        case let .foreign(name):
            foreign.removeAll { $0 == name }
        case let .warm(name):
            pendingWarm.removeAll { $0 == name }
            held.removeAll { $0 == holder }
            waiters.removeValue(forKey: name)?.resume(throwing: CancellationError())
        case let .kept(name):
            held.removeAll { $0 == holder }
            if adoptedKept.remove(name) != nil, !pendingWarm.contains(name) {
                restoreReservation(name)
            }
        case .onDemand, .builder:
            held.removeAll { $0 == holder }
        }
        grantWaiting()
        for continuation in changeContinuations.values {
            continuation.yield()
        }
    }

    func takeOnDemand(_ name: String) -> Bool {
        if held.contains(.onDemand(name)) {
            return true
        }
        guard freeForOnDemand() > 0 else {
            return false
        }
        held.append(.onDemand(name))
        return true
    }

    // A tool cache build takes only a slot that nobody holds, reserves, waits for or uses unknown to sand, as an
    // on-demand boot does.
    func takeBuilder(_ vm: String) -> Bool {
        if held.contains(.builder(vm)) {
            return true
        }
        guard freeForOnDemand() > 0 else {
            return false
        }
        held.append(.builder(vm))
        return true
    }

    func setBuilder(_ vm: String?, in holder: String) {
        builders[holder] = vm
    }

    // Every VM name a slot here stands for, builders in warm slots included.
    func heldNames() -> Set<String> {
        Set(held.map(\.name)).union(builders.values)
    }

    // A leftover VM of a warm entry that runs at start. It takes the entry's own warm slot when the entry's place in
    // config order lets it have one, and the next VM boots under that slot, so one slot never stands for two VMs.
    // Otherwise it is held as kept, and the entry's reservation waits until the kept slot is released.
    func adoptLeftover(_ name: String) -> Holder {
        if held.contains(.warm(name)) {
            return .warm(name)
        }
        if pendingWarm.contains(name) ? canGrant(name) : held.count + pendingWarm.count < capacity {
            grant(name)
            return .warm(name)
        }
        if pendingWarm.contains(name) {
            pendingWarm.removeAll { $0 == name }
        }
        adoptedKept.insert(name)
        foreign.removeAll { $0 == name }
        if !held.contains(.kept(name)) {
            held.append(.kept(name))
        }
        return .kept(name)
    }

    func addKept(_ name: String) {
        guard !held.contains(.kept(name)) else {
            return
        }
        foreign.removeAll { $0 == name }
        held.append(.kept(name))
    }

    func setForeign(_ names: Set<String>) {
        foreign = names.subtracting(heldNames()).sorted()
    }

    // Whether a warm entry holds its slot or gets one once on-demand and kept VMs end, without waiting for another warm
    // entry to end.
    func isInLine(_ name: String) -> Bool {
        if held.contains(.warm(name)) {
            return true
        }
        let warmHeld = held.filter { if case .warm = $0 { true } else { false } }.count
        return (pendingWarm.firstIndex(of: name) ?? pendingWarm.count) < capacity - warmHeld
    }

    func freeForOnDemand() -> Int {
        max(0, capacity - held.count - pendingWarm.count - foreign.count)
    }

    func holders() -> [Holder] {
        held + foreign.map(Holder.foreign)
    }

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        changeContinuations[id] = continuation
        continuation.onTermination = { _ in
            Task { await self.removeChanges(id) }
        }
        return stream
    }

    // A warm entry holds a reservation while it is among the first pending entries that fit in the free slots.
    private func canGrant(_ name: String) -> Bool {
        guard let index = pendingWarm.firstIndex(of: name) else {
            return false
        }
        return index < capacity - held.count
    }

    private func grant(_ name: String) {
        pendingWarm.removeAll { $0 == name }
        held.append(.warm(name))
    }

    private func restoreReservation(_ name: String) {
        guard let rank = reservationOrder.firstIndex(of: name) else {
            return
        }
        let index = pendingWarm.firstIndex { reservationOrder.firstIndex(of: $0).map { $0 > rank } ?? true } ?? pendingWarm.endIndex
        pendingWarm.insert(name, at: index)
    }

    private func grantWaiting() {
        while let name = pendingWarm.first(where: { waiters[$0] != nil && canGrant($0) }) {
            grant(name)
            waiters.removeValue(forKey: name)?.resume()
        }
    }

    private func cancelWaiter(_ name: String) {
        waiters.removeValue(forKey: name)?.resume(throwing: CancellationError())
    }

    private func removeChanges(_ id: UUID) {
        changeContinuations.removeValue(forKey: id)
    }

    private func blockers(of name: String) -> String {
        let holding = held.map(\.name)
        let reserved = pendingWarm.prefix { $0 != name }
        var parts: [String] = []
        if !holding.isEmpty {
            parts.append("held by \(holding.joined(separator: ", "))")
        }
        if !reserved.isEmpty {
            parts.append("reserved for \(reserved.joined(separator: ", "))")
        }
        return parts.joined(separator: "; ")
    }
}
