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
        // A Linux builder's ID and VERSION_ID, such as ubuntu 24.04.
        var os: String? = nil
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
        var minimumOS: String?
        var calledForBy: [Int]?
        var seconds: Int?
    }

    // A tool-cache entry on the image, which guests link only when their macOS is at least its minimum.
    struct Entry: Codable, Sendable, Equatable {
        var entry: String
        var minimumOS: String?
        // tools when sand's own tools step made it, steps when a step or the script did.
        var madeBy: String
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

    // In KB.
    struct Sizes: Codable, Sendable, Equatable {
        var hostedtoolcache: Int64?
        var frameworks: Int64?
        var actionarchivecache: Int64?
        var volume: Int64?

        var usedBytes: Int64 {
            (volume ?? ((hostedtoolcache ?? 0) + (frameworks ?? 0) + (actionarchivecache ?? 0))) * 1_024
        }
    }

    // One setup action as it ran, with tokens and masked values shown as ***.
    struct Step: Codable, Sendable, Equatable {
        var number: Int
        var uses: String
        var ref: String
        var sha: String
        var archiveSHA256: String
        var using: String
        var node: String?
        var runner: String
        var inputs: [String: ToolCacheStepCheck.Input]
        var outputs: [String: String]
        var additions: ToolCacheStepReport.Additions
        var seconds: Int?
        var result: String
        var lastLine: String?
    }

    // Exactly what jobs get, with ${volume} at the platform's mount point.
    struct Exported: Codable, Sendable, Equatable {
        var volume: String
        var env: [String: String]
        var commands: [String: String]
        var toolCache: [String]
    }

    struct Suggested: Codable, Sendable, Equatable {
        var env: [String: String]
    }

    struct Executables: Codable, Sendable, Equatable {
        var step: Int
        var folder: String
        var names: [String]
        var more: Int?
    }

    struct NotSuggested: Codable, Sendable, Equatable {
        var step: Int
        var kind: String
        var name: String?
        var path: String?
        var reason: String
    }

    struct Checked: Codable, Sendable, Equatable {
        var value: String
        var resolved: String
        var exists: Bool
        var inside: Bool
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
    var platform: String?
    // The ext4 volume's UUID in a Linux image, by which a guest finds the disk to mount.
    var uuid: String?
    // The served macOS majors the union was worked out for, and per major the toolset file its plan came from.
    var majors: [Int]?
    var toolsets: [String: String]?
    // An Ubuntu image's one toolset file.
    var toolset: String?
    var toolCache: [Entry]?
    // How long the build took: the downloads before any slot, then from the empty image to the rename without time
    // suspended, against the limit that applied.
    var startedAt: Date?
    var downloadSeconds: Double?
    var runningSeconds: Double?
    var suspendedSeconds: Double?
    var suspends: Int?
    var addressChanges: Int?
    var buildTimeout: Int?
    var steps: [Step]?
    var exported: Exported?
    var suggested: Suggested?
    var executables: [Executables]?
    var notSuggested: [NotSuggested]?
    var checked: [Checked]?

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

    // Every minimum this build read, of the versions it installed and of those it left out, so the next build of the
    // same versions reads none of them again.
    var knownMinimums: [String: String] {
        var known: [String: String] = [:]
        for tool in tools {
            if let minimum = tool.minimumOS {
                known[ToolCachePlan.minimumKey(tool.tool, tool.version)] = minimum
            }
        }
        for skip in skipped {
            let words = skip.what.split(separator: " ")
            if let minimum = skip.minimumOS, words.count == 2, let tool = ToolCacheBuildSpec.Tool.named(String(words[0])) {
                known[ToolCachePlan.minimumKey(tool, String(words[1]))] = minimum
            }
        }
        return known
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
    // For a build stopped part way for a reason that may come again at every build: what the operator can do.
    var hint: String? = nil
    var failures: Int = 0
    var retryAt: Date?
    // With 4 failures at one step for one content key, only a change of either tries again.
    var contentKey: String?
    var parked = false
    // Set just before the rename, so a kill between the lock file and the rename can be finished at the next start.
    var newImage: String?
    var newInode: UInt64?
    // None in a file written before prepare built, which was sand run's.
    var writer: ToolCacheWriter? = nil
    // The sand that wrote it. A failure another sand recorded, or one from before attempts named theirs, may be what
    // this one fixed, so it neither holds this one back nor counts toward its backoff.
    var sandVersion: String? = nil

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
