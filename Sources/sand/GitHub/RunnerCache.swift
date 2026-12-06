import CryptoKit
import Foundation

enum RunnerCacheError: LocalizedError {
    case missingDigest(String)
    case downloadFailed(url: String, reason: String)
    case digestMismatch(asset: String, expected: String, actual: String)
    case storeFailed(path: String, reason: String)
    case unpackFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .missingDigest(asset):
            return "the latest runner release publishes no SHA-256 digest for \(asset)"
        case let .downloadFailed(url, reason):
            return "runner download from \(url) failed: \(reason)"
        case let .digestMismatch(asset, expected, actual):
            return "\(asset) has SHA-256 \(actual), expected \(expected)"
        case let .storeFailed(path, reason):
            return "cannot store the runner download at \(path): \(reason)"
        case let .unpackFailed(path, reason):
            return "cannot unpack the runner archive \(path): \(reason)"
        }
    }
}

struct RunnerAsset: Sendable, Equatable {
    let platform: String
    let version: String

    var name: String {
        "actions-runner-\(platform)-\(version).tar.gz"
    }

    var url: URL {
        URL(string: "https://github.com/actions/runner/releases/download/v\(version)/\(name)")!
    }

    static func platform(os: String, arch: String) -> String? {
        let runnerOS: String
        switch os {
        case "Darwin":
            runnerOS = "osx"
        case "Linux":
            runnerOS = "linux"
        default:
            return nil
        }
        let runnerArch: String
        switch arch {
        case "x86_64", "amd64":
            runnerArch = "x64"
        case "arm64", "aarch64":
            runnerArch = "arm64"
        case "armv7l", "armv6l":
            runnerArch = "arm"
        default:
            return nil
        }
        return "\(runnerOS)-\(runnerArch)"
    }
}

struct VerifiedTarball: Sendable, Equatable {
    let path: String
    let platform: String
    let version: String
    let digest: String
}

actor RunnerCache {
    static let keptVersions = 3
    static let staleStagingAge: TimeInterval = 3_600

    private let download: @Sendable (URL) async throws -> URL
    private let unpack: @Sendable (_ archive: String, _ destination: String) async throws -> Void
    private var inFlight: [String: Task<String, Error>] = [:]
    private var unpacking: [String: Task<String, Error>] = [:]
    // One runner cache serves every VM of a run, so it carries what they record about images and trees.
    nonisolated let trees: RunnerTreeFiles?
    nonisolated let facts: ImageFactsStore?

    init(
        download: @escaping @Sendable (URL) async throws -> URL = RunnerCache.download,
        unpack: @escaping @Sendable (_ archive: String, _ destination: String) async throws -> Void = RunnerCache.unpack,
        trees: RunnerTreeFiles? = nil,
        facts: ImageFactsStore? = nil
    ) {
        self.download = download
        self.unpack = unpack
        self.trees = trees
        self.facts = facts
    }

    func verifiedTarball(directory: String, asset: RunnerAsset, digest: String) async throws -> String {
        let path = (directory as NSString).appendingPathComponent(asset.name)
        if let task = inFlight[path] {
            return try await task.value
        }
        let download = download
        let trees = trees
        let task = Task {
            try await Self.fetchVerified(directory: directory, path: path, asset: asset, digest: digest, download: download, trees: trees)
        }
        inFlight[path] = task
        defer {
            inFlight[path] = nil
        }
        return try await task.value
    }

    // Two VMs booting at once share one unpack. A tree exists under its final name only once it is complete, so
    // another sand process that finishes first wins the rename and its tree is used.
    func unpackedTree(directory: String, tarball: VerifiedTarball) async throws -> String {
        let path = (directory as NSString).appendingPathComponent(Self.treeName(platform: tarball.platform, version: tarball.version, digest: tarball.digest))
        if let task = unpacking[path] {
            return try await task.value
        }
        let unpack = unpack
        let trees = trees
        let task = Task {
            try await Self.makeTree(directory: directory, path: path, tarball: tarball, unpack: unpack, keep: await trees?.inUse() ?? [])
        }
        unpacking[path] = task
        defer {
            unpacking[path] = nil
        }
        return try await task.value
    }

    nonisolated static func treeName(platform: String, version: String, digest: String) -> String {
        "actions-runner-\(platform)-\(version).unpacked-\(digest)"
    }

    nonisolated static func newestVerifiedTarball(directory: String, platform: String) -> (path: String, version: String, digest: String)? {
        for (path, version) in tarballs(directory: directory, platform: platform) {
            if let expected = readSidecar(for: path), (try? sha256(ofFileAt: path)) == expected {
                return (path, version, expected)
            }
        }
        return nil
    }

    nonisolated static func sha256(ofFileAt path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer {
            try? handle.close()
        }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @Sendable
    static func download(_ url: URL) async throws -> URL {
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await URLSession.shared.download(from: url)
        } catch let error as URLError where error.code != .cancelled {
            throw RunnerCacheError.downloadFailed(url: url.absoluteString, reason: error.localizedDescription)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: file)
            let reason = (response as? HTTPURLResponse).map { "HTTP \($0.statusCode)" } ?? "no HTTP response"
            throw RunnerCacheError.downloadFailed(url: url.absoluteString, reason: reason)
        }
        return file
    }

    @Sendable
    static func unpack(_ archive: String, _ destination: String) async throws {
        _ = try await SystemProcessRunner().run(
            executable: "/usr/bin/tar",
            arguments: ["-xzf", archive, "-C", destination],
            environment: [:],
            outputLimit: 16_384,
            wait: true
        )
    }

    private static func makeTree(
        directory: String,
        path: String,
        tarball: VerifiedTarball,
        unpack: @Sendable (_ archive: String, _ destination: String) async throws -> Void,
        keep: Set<String>
    ) async throws -> String {
        pruneTrees(directory: directory, platform: tarball.platform, keep: keep)
        if isTree(path) {
            return path
        }
        let fileManager = FileManager.default
        let staging = (directory as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).\(UUID().uuidString)")
        try storing(at: path) {
            try fileManager.createDirectory(atPath: staging, withIntermediateDirectories: false)
        }
        do {
            try await unpack(tarball.path, staging)
            let missing = missingTreeEntries(staging)
            if !missing.isEmpty {
                throw RunnerCacheError.unpackFailed(path: tarball.path, reason: "it has no \(missing.joined(separator: ", "))")
            }
        } catch {
            try? fileManager.removeItem(atPath: staging)
            if error is RunnerCacheError || error is CancellationError {
                throw error
            }
            throw RunnerCacheError.unpackFailed(path: tarball.path, reason: unpackReason(error))
        }
        if !isTree(path), let discarded = discard(path, directory: directory) {
            try? fileManager.removeItem(atPath: discarded)
        }
        guard rename(staging, path) == 0 else {
            let code = errno
            try? fileManager.removeItem(atPath: staging)
            if code == ENOTEMPTY || code == EEXIST, isTree(path) {
                return path
            }
            throw RunnerCacheError.storeFailed(path: path, reason: String(cString: strerror(code)).lowercased())
        }
        return path
    }

    private static func isTree(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return false
        }
        return missingTreeEntries(path).isEmpty
    }

    private static func missingTreeEntries(_ path: String) -> [String] {
        ["bin/Runner.Listener", "run.sh", "externals"].filter {
            !FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent($0))
        }
    }

    // Moves whatever is under a tree's name off it, to a name the sweep removes, and returns where it went.
    private static func discard(_ path: String, directory: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return nil
        }
        let removing = (directory as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).\(UUID().uuidString).removing")
        return rename(path, removing) == 0 ? removing : nil
    }

    private static func unpackReason(_ error: Error) -> String {
        if case let .failed(exitCode, _, stderr, _)? = error as? ProcessRunnerError {
            let line = stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return line.isEmpty ? "tar exited with \(exitCode)" : "tar exited with \(exitCode): \(line)"
        }
        return fileErrorReason(error)
    }

    // A tree is kept while the archive it was made from is cached with the digest in its name, or while a VM still
    // links into it (`keep`). A tree that goes is renamed first, so a crash part way through never leaves a partial tree
    // under a name that is shared.
    static func pruneTrees(directory: String, platform: String, keep: Set<String> = [], now: Date = Date()) {
        let fileManager = FileManager.default
        let prefix = "actions-runner-\(platform)-"
        let marker = ".unpacked-"
        var removals: [String] = []
        for entry in (try? fileManager.contentsOfDirectory(atPath: directory)) ?? [] {
            let path = (directory as NSString).appendingPathComponent(entry)
            if entry.hasPrefix(prefix), let range = entry.range(of: marker) {
                let version = String(entry[entry.index(entry.startIndex, offsetBy: prefix.count)..<range.lowerBound])
                let digest = String(entry[range.upperBound...])
                let archive = (directory as NSString).appendingPathComponent(RunnerAsset(platform: platform, version: version).name)
                if keep.contains(entry) || (fileManager.fileExists(atPath: archive) && readSidecar(for: archive) == digest) {
                    continue
                }
                if let removing = discard(path, directory: directory) {
                    removals.append(removing)
                }
            } else if entry.hasPrefix(".\(prefix)"), entry.contains(marker) {
                if entry.hasSuffix(".removing") {
                    removals.append(path)
                } else if let changed = statusChangeTime(path), now.timeIntervalSince(changed) > staleStagingAge {
                    removals.append(path)
                }
            }
        }
        for path in removals {
            try? fileManager.removeItem(atPath: path)
        }
    }

    // tar sets an unpacked folder's modification time from the archive, which can make a staging folder look old
    // while another process still fills it. Setting a time changes the status change time, which nothing sets back.
    private static func statusChangeTime(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: TimeInterval(info.st_ctimespec.tv_sec) + TimeInterval(info.st_ctimespec.tv_nsec) / 1_000_000_000)
    }

    private static func fetchVerified(
        directory: String,
        path: String,
        asset: RunnerAsset,
        digest: String,
        download: @Sendable (URL) async throws -> URL,
        trees: RunnerTreeFiles?
    ) async throws -> String {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: path), (try? sha256(ofFileAt: path)) == digest {
            if readSidecar(for: path) != digest {
                try storing(at: path) { try writeSidecar(digest, for: path) }
            }
            return path
        }
        let downloaded = try await download(asset.url)
        defer {
            try? fileManager.removeItem(at: downloaded)
        }
        let actual = try storing(at: path) { try sha256(ofFileAt: downloaded.path) }
        guard actual == digest else {
            throw RunnerCacheError.digestMismatch(asset: asset.name, expected: digest, actual: actual)
        }
        let staging = (directory as NSString).appendingPathComponent(".\(asset.name).\(UUID().uuidString)")
        try storing(at: path) {
            try fileManager.moveItem(atPath: downloaded.path, toPath: staging)
            guard rename(staging, path) == 0 else {
                let code = errno
                try? fileManager.removeItem(atPath: staging)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            try writeSidecar(digest, for: path)
        }
        prune(directory: directory, platform: asset.platform, keep: await trees?.inUse() ?? [])
        return path
    }

    private static func storing<T>(at path: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw RunnerCacheError.storeFailed(path: path, reason: fileErrorReason(error))
        }
    }

    private static func prune(directory: String, platform: String, keep: Set<String>) {
        for (path, _) in tarballs(directory: directory, platform: platform).dropFirst(keptVersions) {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".sha256")
        }
        pruneTrees(directory: directory, platform: platform, keep: keep)
    }

    private static func tarballs(directory: String, platform: String) -> [(path: String, version: String)] {
        let prefix = "actions-runner-\(platform)-"
        let suffix = ".tar.gz"
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return entries
            .compactMap { entry -> (path: String, version: String)? in
                guard entry.hasPrefix(prefix), entry.hasSuffix(suffix) else {
                    return nil
                }
                let raw = String(entry.dropFirst(prefix.count).dropLast(suffix.count))
                guard let version = GitHubRunnerVersionResolver.parseTagName(raw) else {
                    return nil
                }
                return ((directory as NSString).appendingPathComponent(entry), version)
            }
            .sorted { GitHubRunnerVersionResolver.isNewer($0.version, than: $1.version) }
    }

    private static func readSidecar(for path: String) -> String? {
        let value = (try? String(contentsOfFile: path + ".sha256", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func writeSidecar(_ digest: String, for path: String) throws {
        try Data(digest.utf8).write(to: URL(fileURLWithPath: path + ".sha256"), options: .atomic)
    }
}
