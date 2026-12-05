import Synchronization

// The VMs whose tart run this process started and that have not stopped, and the leftover VMs an earlier sand left
// that a warm slot keeps for their jobs, for the line sand logs when it quits without cleanup. A count per name,
// since a restarted VM keeps its name while the old tart run is still ending.
final class RunningVMs: Sendable {
    static let shared = RunningVMs()

    private let running = Mutex<[String: Int]>([:])
    private let leftovers = Mutex<Set<String>>([])

    var names: [String] {
        let started = running.withLock { Set($0.keys) }
        return started.union(leftovers.withLock { $0 }).sorted()
    }

    func keepLeftover(_ name: String) {
        leftovers.withLock { _ = $0.insert(name) }
    }

    func leftoverGone(_ name: String) {
        leftovers.withLock { _ = $0.remove(name) }
    }

    func started(_ name: String) {
        running.withLock { $0[name, default: 0] += 1 }
    }

    func stopped(_ name: String) {
        running.withLock { running in
            let left = running[name, default: 1] - 1
            running[name] = left > 0 ? left : nil
        }
    }
}
