import Darwin
import Foundation
import Synchronization

// Which command fills an image: sand run, or sand prepare, a kill of which is no failed build.
enum ToolCacheWriter: String, Codable, Sendable {
    case run
    case prepare
}

// <stem>.build.json beside the image: the build that fills a .new- image, written at each step boundary. Tart holds
// no lock on a builder's disk, so the record is the claim on that image while no sand process holds its guard, and a
// build stopped part way is picked up from it.
struct ToolCacheBuildRecord: Codable, Sendable, Equatable {
    var fingerprint: String
    var writer: ToolCacheWriter? = nil
    // What the image holds; a build is picked up only onto an image filled with the same list.
    var contentKey: String
    var builderVM: String
    var base: String
    var baseImageKey: String?
    var platform: String
    var majors: [Int]
    var newImage: String
    var stepsDone: [String] = []
    var stepRunning: String?
    var stepPid: Int32?
    // False while the running step has no process group of its own, which stopping it for a suspend needs.
    var stepOwnGroup: Bool?
    var stepSeconds: [String: Int] = [:]
    // The report lines of each finished step, which a build picked up uses in place of steps it does not run again.
    var stepReports: [String: String] = [:]
    var suspends = 0
    var guestAddress: String?
    var addressChanges = 0
    var startedAt: Date
    var downloadSeconds: Double
    // From the empty image on, without time suspended.
    var runningSeconds: Double = 0
    var suspendedSeconds: Double = 0
    var buildTimeout: Int
    var hostOSBuild: String?
    var tartVersion: String?

    static let prepare = "prepare"

    // A builder copies the share onto its own disk in its prepare step, and only after that step may it be suspended.
    var suspendable: Bool {
        stepsDone.contains(Self.prepare) && stepOwnGroup != false
    }

    static func read(_ path: String) -> ToolCacheBuildRecord? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }
        return try? OnDemandStateStore.decoder().decode(ToolCacheBuildRecord.self, from: data)
    }

    func write(to path: String, calls: StateFileCalls = .system) throws {
        let data = try OnDemandStateStore.encoder().encode(self)
        try StateFile.replace(path, with: data, in: URL(fileURLWithPath: path).deletingLastPathComponent(), calls: calls, fileMode: 0o644, prepareDirectory: false)
    }

    static func remove(_ path: String) {
        if unlink(path) == 0 {
            syncFolder(URL(fileURLWithPath: path).deletingLastPathComponent())
        }
    }
}

// The record of the build in progress, which its steps update and its end reads, whichever task ends it.
final class ToolCacheBuildRecordWriter: Sendable {
    let path: String
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let state: Mutex<(record: ToolCacheBuildRecord?, since: ContinuousClock.Instant, before: Double)>

    init(path: String, clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.path = path
        self.clock = clock
        state = Mutex((nil, clock(), 0))
    }

    var record: ToolCacheBuildRecord? {
        state.withLock { $0.record }
    }

    // The clock of this run starts now, on top of the running time an earlier run of the record left.
    func begin(_ record: ToolCacheBuildRecord) throws {
        let now = clock()
        try state.withLock {
            $0 = (record, now, record.runningSeconds)
            try save(&$0)
        }
    }

    func update(_ change: (inout ToolCacheBuildRecord) -> Void) throws {
        try state.withLock {
            guard var record = $0.record else {
                return
            }
            change(&record)
            $0.record = record
            try save(&$0)
        }
    }

    // The build is over, or starts again from an empty image: the record goes.
    func clear() {
        state.withLock { $0.record = nil }
        ToolCacheBuildRecord.remove(path)
    }

    // Seconds from the empty image to now, as the lock file takes them.
    var runningSeconds: Double {
        let now = clock()
        return state.withLock { $0.before + ToolCacheBuildCycle.seconds(now - $0.since) }
    }

    private func save(_ state: inout (record: ToolCacheBuildRecord?, since: ContinuousClock.Instant, before: Double)) throws {
        state.record?.runningSeconds = state.before + ToolCacheBuildCycle.seconds(clock() - state.since)
        try state.record?.write(to: path)
    }
}
