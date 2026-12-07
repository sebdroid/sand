import Foundation

// Where a TrackedRunner keeps its record: the on-demand state file, or one file per warm registration.
protocol RunnerRecordStore: Sendable {
    @discardableResult
    func put(_ record: OnDemandRecord) async -> Bool
    @discardableResult
    func remove(vm: String) async -> Bool
    func discard(vm: String) async
}

// The state file's contents in memory. Every change writes the whole file; a change whose write failed stays in
// memory, so the next write or `flush` carries it.
actor OnDemandRecords: RunnerRecordStore {
    private let store: OnDemandStateStore
    private let logger: Logger
    private(set) var state: OnDemandState
    private(set) var canRecord = true

    init(store: OnDemandStateStore, state: OnDemandState, logger: Logger) {
        self.store = store
        self.state = state
        self.logger = logger
    }

    func record(vm: String) -> OnDemandRecord? {
        state.runners.first { $0.vm == vm }
    }

    @discardableResult
    func put(_ record: OnDemandRecord) -> Bool {
        if let index = state.runners.firstIndex(where: { $0.vm == record.vm }) {
            state.runners[index] = record
        } else {
            state.runners.append(record)
        }
        return save()
    }

    @discardableResult
    func remove(vm: String) -> Bool {
        state.runners.removeAll { $0.vm == vm }
        return save()
    }

    // For a record whose first write failed: no Tart call was made for it, so nothing needs it in the file.
    func discard(vm: String) {
        state.runners.removeAll { $0.vm == vm }
    }

    @discardableResult
    func setPacing(bootDelays: [RecordedBootDelay], backoffs: [RecordedBackoff]) -> Bool {
        guard bootDelays != state.bootDelays || backoffs != state.backoffs else {
            return canRecord
        }
        state.bootDelays = bootDelays
        state.backoffs = backoffs
        return save()
    }

    @discardableResult
    func flush() -> Bool {
        canRecord || save()
    }

    private func save() -> Bool {
        do {
            try store.write(state)
            canRecord = true
            return true
        } catch {
            if canRecord {
                logger.error("\(String(describing: error)); booting no on-demand VM until it can be written")
            }
            canRecord = false
            return false
        }
    }
}
