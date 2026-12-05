import Darwin
import Foundation

// <image>.lock.json: what one build put on the image, written before the image is renamed into place. An image
// without it is one the operator made, which sand uses as it is and never builds over.
struct ToolCacheLock: Codable, Sendable, Equatable {
    static let currentVersion = 1

    struct Image: Codable, Sendable, Equatable {
        var inode: UInt64
        var bytes: Int64
    }

    struct Writer: Codable, Sendable, Equatable {
        var pid: Int32
        var config: String?
    }

    struct Builder: Codable, Sendable, Equatable {
        var source: String
        var vm: String
        var macOS: String?
        var user: String?
        var uid: Int?
    }

    struct Tool: Codable, Sendable, Equatable {
        var tool: ToolCacheBuildSpec.Tool
        var version: String
        var pattern: String
        var from: String
        var url: String
        var bytes: Int64
        var sha256: String
        var digestChecked: Bool
        // The Homebrew formulas a Ruby build loads by absolute path, which every guest that runs it needs.
        var homebrew: [String]?
    }

    struct Release: Codable, Sendable, Equatable {
        var tag: String
        var url: String
        var bytes: Int64
        var sha256: String
        var digestChecked: Bool
    }

    struct Added: Codable, Sendable, Equatable {
        var action: String
        var sha: String
        var host: String
        var sha256: String
    }

    struct Actions: Codable, Sendable, Equatable {
        var release: Release?
        var removed: [String]
        var added: [Added]
        var skipped: [ToolCachePlan.Skipped]
        var archives: Int?
    }

    struct Python: Codable, Sendable, Equatable {
        var pip: String?
        var certifi: String?
    }

    struct Sizes: Codable, Sendable, Equatable {
        var hostedtoolcache: Int64?
        var frameworks: Int64?
        var actionarchivecache: Int64?
    }

    var version = ToolCacheLock.currentVersion
    var fingerprint: String
    var contentKey: String
    var image: Image
    var builtAt: Date
    var checkedAt: Date
    var builderRevision = ToolCacheBuildSpec.builderRevision
    var writer: Writer
    var builder: Builder
    var defaults: ToolCachePlan.Defaults
    var tools: [Tool]
    var removed: [ToolCachePlan.Removed]
    var skipped: [ToolCachePlan.Skipped]
    var actions: Actions
    var python: Python?
    var script: String?
    var sizes: Sizes?

    enum Read: Sendable, Equatable {
        case missing
        case unreadable(String)
        case lock(ToolCacheLock)
    }

    static func read(_ path: String) -> Read {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable(fileErrorReason(error))
        }
        do {
            let lock = try OnDemandStateStore.decoder().decode(ToolCacheLock.self, from: data)
            guard lock.version == currentVersion else {
                return .unreadable("version \(lock.version); this sand reads version \(currentVersion)")
            }
            return .lock(lock)
        } catch {
            return .unreadable("not a lock file of this sand (\(error.localizedDescription))")
        }
    }

    // The image's folder may be the operator's, so its mode is left as it is.
    func write(to path: String, calls: StateFileCalls = .system) throws {
        let data = try OnDemandStateStore.encoder().encode(self)
        let url = URL(fileURLWithPath: path)
        try StateFile.replace(path, with: data, in: url.deletingLastPathComponent(), calls: calls, fileMode: 0o644, prepareDirectory: false)
    }

    var toolSummary: String {
        let groups = ToolCacheBuildSpec.Tool.allCases.compactMap { tool -> String? in
            let versions = tools.filter { $0.tool == tool }.map(\.version)
            return versions.isEmpty ? nil : "\(tool.title) \(versions.joined(separator: ", "))"
        }
        return groups.isEmpty ? "no tools" : groups.joined(separator: "; ")
    }
}

// The last build of an image that did not finish, kept in sand's own state folder so a restart decides the same way.
struct ToolCacheAttempt: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        case running
        case failed
        case cancelled
    }

    var image: String
    var state: State
    var fingerprint: String
    var startedAt: Date
    var pid: Int32
    var builderVM: String
    var step: String
    var reason: String?
    var failures: Int = 0
    var retryAt: Date?
    // With 4 failures at one step for one content key, only a change of either tries again.
    var contentKey: String?
    var parked = false
    // Set just before the rename, so a kill between the lock file and the rename can be finished at the next start.
    var newImage: String?
    var newInode: UInt64?

    static let fileName = "attempt.json"

    static func read(_ directory: URL) -> ToolCacheAttempt? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else {
            return nil
        }
        return try? OnDemandStateStore.decoder().decode(ToolCacheAttempt.self, from: data)
    }

    func write(_ directory: URL, calls: StateFileCalls = .system) throws {
        let data = try OnDemandStateStore.encoder().encode(self)
        try StateFile.replace(directory.appendingPathComponent(Self.fileName).path, with: data, in: directory, calls: calls)
    }

    static func remove(_ directory: URL, calls: StateFileCalls = .system) throws {
        try StateFile.remove(directory.appendingPathComponent(fileName).path, in: directory, calls: calls)
    }

    // 10 min, 30 min, 1 h, 3 h, then 6 h at most.
    static func backoff(failures: Int) -> TimeInterval {
        let steps: [TimeInterval] = [600, 1_800, 3_600, 10_800, 21_600]
        return steps[min(max(failures, 1), steps.count) - 1]
    }

    static let parkAfter = 4
}

// The inode and size of a file, as the lock file records them.
func toolCacheFileIdentity(_ path: String) -> ToolCacheLock.Image? {
    var info = stat()
    guard stat(path, &info) == 0 else {
        return nil
    }
    return .init(inode: UInt64(info.st_ino), bytes: Int64(info.st_size))
}
