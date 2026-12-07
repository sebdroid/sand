import Foundation

// The runs a stopAfter allows, shared by every warm loop that counts toward it. A loop claims a run before it boots
// and gives the claim back when the run is not counted, so loops together start exactly as many counted runs as the
// limit, and a loop that finds none left ends at once.
actor RunBudget {
    let limit: Int
    private(set) var finished: Int
    private var inFlight = 0
    private var spentWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    init(limit: Int, finished: Int = 0) {
        self.limit = limit
        self.finished = finished
    }

    // What a reload hands over for a runner type's count, next to the labels of runners entries.
    static func key(runnerType name: String) -> String {
        "runnerType \(name)"
    }

    var hasRoom: Bool {
        finished + inFlight < limit
    }

    func claim() -> Bool {
        guard hasRoom else {
            return false
        }
        inFlight += 1
        resumeIfSpent()
        return true
    }

    func finish(counted: Bool) {
        inFlight = max(0, inFlight - 1)
        if counted {
            finished += 1
        }
        resumeIfSpent()
    }

    // Returns once the loops have claimed or finished every run; throws CancellationError on a stop.
    func waitUntilSpent() async throws {
        guard hasRoom else {
            return
        }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                spentWaiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelSpentWaiter(id) }
        }
    }

    private func cancelSpentWaiter(_ id: UUID) {
        spentWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func resumeIfSpent() {
        guard !hasRoom else {
            return
        }
        let waiters = spentWaiters
        spentWaiters = [:]
        for waiter in waiters.values {
            waiter.resume()
        }
    }
}

// A warm loop with a stopAfter that stopped short at a park only a reload would end.
struct BoundedRunParked: Error {
    let unit: String
    let line: String
    let budget: RunBudget

    // Once every warm loop has ended: nil when the other loops of each parked unit used up its runs anyway.
    static func exit(_ parked: [BoundedRunParked]) async -> CommandFailure? {
        var short: [BoundedRunParked] = []
        for run in parked where !short.contains(where: { $0.unit == run.unit }) {
            if await run.budget.hasRoom {
                short.append(run)
            }
        }
        guard !short.isEmpty else {
            return nil
        }
        let units = short.map(\.unit)
        let reasons = short.map(\.line).joined(separator: "; ")
        let verb = units.count == 1 ? "is" : "are"
        return CommandFailure(
            problems: ["stopAfter: \(ConfigValidator.prose(units)) \(verb) parked until a reload, and every other run has ended, so sand exits 1: \(reasons)"],
            exitCode: EXIT_FAILURE
        )
    }
}
