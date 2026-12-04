import Foundation

// Tart relinks a tag and deletes the old digest right after a pull, and nothing in Tart stops a clone
// that is still copying from that digest, so a pull and a clone of the same image must never overlap.
actor ImageRefreshCoordinator {
    typealias Refresh = Config.VMSource.Refresh

    private static let maxRetryAfterFailure = 300

    private let refreshes: [String: Refresh]
    private let now: @Sendable () -> ContinuousClock.Instant
    private var nextRefresh: [String: ContinuousClock.Instant] = [:]
    private var held: Set<String> = []
    private var waiters: [String: [(id: UUID, continuation: CheckedContinuation<Void, Error>)]] = [:]

    init?(sources: [Config.VMSource], now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        var refreshes: [String: Refresh] = [:]
        for source in sources where source.type == .oci {
            guard let refresh = source.refreshPolicy else {
                continue
            }
            let key = Tart.normalizeOCI(source.resolvedSource)
            refreshes[key] = refreshes[key]?.moreFrequent(refresh) ?? refresh
        }
        refreshes = refreshes.filter { $0.value != .never }
        guard !refreshes.isEmpty else {
            return nil
        }
        self.refreshes = refreshes
        self.now = now
    }

    nonisolated func refreshes(_ source: Config.VMSource) -> Bool {
        source.type == .oci && refreshes[Tart.normalizeOCI(source.resolvedSource)] != nil
    }

    func prepare(tart: Tart, source: String, logger: Logger) async throws {
        let key = Tart.normalizeOCI(source)
        guard let refresh = refreshes[key] else {
            try await tart.prepare(source: source)
            return
        }
        try await acquire(key)
        defer {
            release(key)
        }
        switch refresh {
        case .never:
            try await tart.prepare(source: source)
        case .always:
            if let error = try await pull(tart: tart, source: source, logger: logger) {
                logger.warning("refresh image \(source) failed: \(String(describing: error)); using cached image, retry on next VM creation")
            }
        case let .every(interval):
            if let due = nextRefresh[key], now() < due {
                try await tart.prepare(source: source)
                return
            }
            if let error = try await pull(tart: tart, source: source, logger: logger) {
                let retry = min(interval.seconds, Self.maxRetryAfterFailure)
                nextRefresh[key] = now() + .seconds(retry)
                logger.warning("refresh image \(source) failed: \(String(describing: error)); using cached image, retry after \(retry)s")
            } else {
                nextRefresh[key] = now() + .seconds(interval.seconds)
            }
        }
    }

    func clone(tart: Tart, source: String, name: String) async throws {
        let key = Tart.normalizeOCI(source)
        guard refreshes[key] != nil else {
            try await tart.clone(source: source, name: name)
            return
        }
        try await acquire(key)
        defer {
            release(key)
        }
        try await tart.clone(source: source, name: name)
    }

    func queuedCount(for source: String) -> Int {
        waiters[Tart.normalizeOCI(source)]?.count ?? 0
    }

    /// Returns the pull error when the pull failed but the image is still cached.
    private func pull(tart: Tart, source: String, logger: Logger) async throws -> Error? {
        logger.info("refresh image \(source)")
        do {
            try await tart.pull(source: source)
            return nil
        } catch {
            try Task.checkCancellation()
            guard try await tart.hasOCI(source: source) else {
                throw error
            }
            return error
        }
    }

    private func acquire(_ key: String) async throws {
        try Task.checkCancellation()
        if held.insert(key).inserted {
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[key, default: []].append((id: id, continuation: continuation))
            }
        }, onCancel: {
            Task {
                await self.cancelWaiter(key: key, id: id)
            }
        })
    }

    private func release(_ key: String) {
        guard var queue = waiters[key], !queue.isEmpty else {
            held.remove(key)
            return
        }
        let next = queue.removeFirst()
        waiters[key] = queue.isEmpty ? nil : queue
        next.continuation.resume()
    }

    private func cancelWaiter(key: String, id: UUID) {
        guard var queue = waiters[key], let index = queue.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }
}
