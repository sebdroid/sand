import Foundation
import Synchronization
@testable import sand

// A Mac whose memory in use outside sand's guests is whatever the test sets, or unreadable while it is nil.
final class FakeHostReading: HostReading {
    private let state: Mutex<(outsideMb: Int?, processes: [VMProcess])>
    private let reads = Mutex(0)

    init(outsideMb: Int?, processes: [VMProcess] = []) {
        state = Mutex((outsideMb, processes))
    }

    // How many times the statistics were read, so a test can let a wait read several times before it checks.
    var readCount: Int {
        reads.withLock { $0 }
    }

    func set(outsideMb: Int?) {
        state.withLock { $0.outsideMb = outsideMb }
    }

    func pages() -> HostPages? {
        reads.withLock { $0 += 1 }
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

// A process table whose VM processes the test sets.
final class FakeProcessTable: VMProcessTable {
    private struct Entry {
        var start: ProcessStart
        var paths: [String]?
        var footprintBytes: UInt64
    }

    private let state = Mutex<(entries: [Int32: Entry], openPathReads: Int)>(([:], 0))

    func set(pid: Int32, start: UInt64, paths: [String]?, footprintMb: UInt64) {
        state.withLock { $0.entries[pid] = Entry(start: ProcessStart(seconds: start, microseconds: 0), paths: paths, footprintBytes: footprintMb << 20) }
    }

    var openPathReads: Int {
        state.withLock { $0.openPathReads }
    }

    func vmPids() -> [Int32] {
        state.withLock { $0.entries.keys.sorted() }
    }

    func startTime(_ pid: Int32) -> ProcessStart? {
        state.withLock { $0.entries[pid]?.start }
    }

    func footprint(_ pid: Int32) -> UInt64? {
        state.withLock { $0.entries[pid]?.footprintBytes }
    }

    func openPaths(_ pid: Int32) -> [String]? {
        state.withLock { state in
            state.openPathReads += 1
            return state.entries[pid]?.paths
        }
    }
}

// A disk whose free space the test sets. Paths under `otherVolume` sit on a second volume with its own free space.
final class FakeDiskReading: DiskReading {
    private struct State {
        var freeBytes: Int
        var totalBytes: Int
        var otherVolume: (path: String, freeBytes: Int)?
        var allocated: [String: Int] = [:]
        var privateSizes: [String: Int] = [:]
        var freeReads = 0
    }

    private let state: Mutex<State>

    init(freeBytes: Int, totalBytes: Int = 500_000_000_000) {
        state = Mutex(State(freeBytes: freeBytes, totalBytes: totalBytes))
    }

    func set(freeBytes: Int) {
        state.withLock { $0.freeBytes = freeBytes }
    }

    func setOtherVolume(_ path: String, freeBytes: Int) {
        state.withLock { $0.otherVolume = (path, freeBytes) }
    }

    func setAllocated(_ bytes: Int, under url: URL) {
        state.withLock { $0.allocated[url.standardizedFileURL.path] = bytes }
    }

    func setPrivate(_ bytes: Int, under url: URL) {
        state.withLock { $0.privateSizes[url.standardizedFileURL.path] = bytes }
    }

    private func onOther(_ url: URL) -> (path: String, freeBytes: Int)? {
        state.withLock { state in state.otherVolume.flatMap { url.path.hasPrefix($0.path) ? $0 : nil } }
    }

    // How many times free space was read, so a test can let a wait read several times before it checks.
    var freeReads: Int {
        state.withLock { $0.freeReads }
    }

    func freeBytes(at url: URL) -> Int? {
        state.withLock { $0.freeReads += 1 }
        return onOther(url)?.freeBytes ?? state.withLock { $0.freeBytes }
    }

    func totalBytes(at url: URL) -> Int? {
        state.withLock { $0.totalBytes }
    }

    func volumePath(of url: URL) -> String? {
        onOther(url)?.path ?? "/System/Volumes/Data"
    }

    func device(of url: URL) -> Int? {
        onOther(url) == nil ? 1 : 2
    }

    func allocatedBytes(under url: URL) -> Int {
        let path = url.standardizedFileURL.path
        return state.withLock { $0.allocated.filter { $0.key == path || $0.key.hasPrefix(path + "/") }.values.reduce(0, +) }
    }

    func privateBytes(under url: URL) -> Int {
        state.withLock { $0.privateSizes[url.standardizedFileURL.path] ?? 0 }
    }
}
