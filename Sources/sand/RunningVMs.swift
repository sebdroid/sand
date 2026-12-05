import Synchronization

// The VMs whose tart run this process started and that have not stopped, for the line sand logs when it quits
// without cleanup. A count per name, since a restarted VM keeps its name while the old tart run is still ending.
final class RunningVMs: Sendable {
    static let shared = RunningVMs()

    private let running = Mutex<[String: Int]>([:])

    var names: [String] {
        running.withLock { $0.keys.sorted() }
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
