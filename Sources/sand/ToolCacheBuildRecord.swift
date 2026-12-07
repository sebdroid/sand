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
    // Set once the builder that ran the steps and the script has ended: the builder that seals the image, which a
    // build stopped after that point boots again instead of starting from an empty image.
    var sealerVM: String?
    // The image as a sealing builder that did not start left it, which a later sealing takes only unchanged.
    var sealImage: ToolCacheDisk.Stamp?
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
    var suspended = false
    var suspendedAt: Date?
    var suspends = 0
    var guestClockSetSeconds: [Double] = []
    var guestAddress: String?
    var addressChanges = 0
    // The interface of the builder's default route at its boot, which the macOS fallback renewal names.
    var guestInterface: String?
    // The share a suspended builder has mounted, which a resume mounts again: its folder on the Mac, the value of its
    // share-check file, and where the prepare step found it in the guest.
    var share: String?
    var shareCheck: String?
    var sharePath: String?
    // The SHA-256 of the token the steps were given, never the token, and of the empty text when they got none: a
    // builder resumed after sand restarted scans for the token only while host.caches.dotComTokenPath still holds
    // that one.
    var stepsTokenSHA256: String?
    // A Linux image: the UUID its volume is formatted with, and the random value and size of the empty file sand made,
    // by which the builder proves the disk before it writes to it.
    var uuid: String?
    var diskMark: String?
    var diskBytes: Int64?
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

    // Owner only, as the share is: where host keys are not pinned, the check value is what tells a resumed builder apart.
    func write(to path: String, calls: StateFileCalls = .system) throws {
        let data = try OnDemandStateStore.encoder().encode(self)
        try StateFile.replace(path, with: data, in: URL(fileURLWithPath: path).deletingLastPathComponent(), calls: calls, fileMode: 0o600, prepareDirectory: false)
    }

    static func remove(_ path: String) {
        if unlink(path) == 0 {
            syncFolder(URL(fileURLWithPath: path).deletingLastPathComponent())
        }
    }
}

// The record of the build in progress, which its steps update and its end reads, whichever task ends it.
final class ToolCacheBuildRecordWriter: Sendable {
    typealias State = (record: ToolCacheBuildRecord?, since: ContinuousClock.Instant?, before: Double)

    let path: String
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let state: Mutex<State>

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

    // While the builder is suspended its running time stands still.
    func pause() {
        let now = clock()
        state.withLock {
            if let since = $0.since {
                $0.before += ToolCacheBuildCycle.seconds(now - since)
                $0.since = nil
            }
        }
    }

    func resume() {
        let now = clock()
        state.withLock {
            if $0.since == nil {
                $0.since = now
            }
        }
    }

    // Seconds from the empty image to now, as the lock file takes them.
    var runningSeconds: Double {
        let now = clock()
        return state.withLock { Self.running($0, now: now) }
    }

    private static func running(_ state: State, now: ContinuousClock.Instant) -> Double {
        state.before + (state.since.map { ToolCacheBuildCycle.seconds(now - $0) } ?? 0)
    }

    private func save(_ state: inout State) throws {
        let running = Self.running(state, now: clock())
        state.record?.runningSeconds = running
        try state.record?.write(to: path)
    }
}
