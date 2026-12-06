import Foundation
import Synchronization
@testable import sand

// A Mac whose memory in use outside sand's guests is whatever the test sets, or unreadable while it is nil.
final class FakeHostReading: HostReading {
    private let state: Mutex<(outsideMb: Int?, processes: [VMProcess])>

    init(outsideMb: Int?, processes: [VMProcess] = []) {
        state = Mutex((outsideMb, processes))
    }

    func set(outsideMb: Int?) {
        state.withLock { $0.outsideMb = outsideMb }
    }

    func pages() -> HostPages? {
        let (outsideMb, processes) = state.withLock { ($0.outsideMb, $0.processes) }
        guard let outsideMb else {
            return nil
        }
        let guests = processes.filter { $0.home != .elsewhere }.map(\.footprintBytes).reduce(0, +)
        return HostPages(internalPages: (UInt64(outsideMb) << 20 + guests) / 16384, purgeablePages: 0, wiredPages: 0, compressorPages: 0, pageSize: 16384)
    }

    func vmProcesses(tartHome: URL) -> [VMProcess] {
        state.withLock { $0.processes }
    }
}
