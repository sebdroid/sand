import Foundation

// The runs a stopAfter allows, shared by every warm loop that counts toward it. A loop claims a run before it boots
// and gives the claim back when the run is not counted, so loops together start exactly as many counted runs as the
// limit, and a loop that finds none left ends at once.
actor RunBudget {
    let limit: Int
    private(set) var finished: Int
    private var inFlight = 0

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
        return true
    }

    func finish(counted: Bool) {
        inFlight = max(0, inFlight - 1)
        if counted {
            finished += 1
        }
    }
}
