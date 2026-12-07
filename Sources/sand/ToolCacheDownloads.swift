import CryptoKit
import Darwin
import Foundation

// <name>/downloads: every file a cache's builds install, checked and kept between builds so a retry or a small refresh
// downloads only what changed. The folder is sand's own and private, and a kept file is hashed again before use.
struct ToolCacheDownloads: Sendable {
    // An added action's tarball larger than this is refused.
    static let actionLimit: Int64 = 500_000_000

    struct Item: Sendable, Equatable {
        let url: String
        let fileName: String
        // Published beside the file: ruby-builder's assets and the action-versions release.
        let digest: String?
        // The API root whose token a tarball download needs.
        let tokenRoot: String?
        var maxBytes: Int64? = nil
        // What the last build recorded for this URL, which a kept file must still match.
        var previousSHA256: String? = nil
    }

    struct Verified: Sendable, Equatable {
        let path: String
        let sha256: String
        let bytes: Int64
        let digestChecked: Bool
        let reused: Bool
    }

    let folder: URL
    let fetcher: ToolCacheFetcher
    var token: @Sendable (String) async throws -> String? = { _ in nil }

    static func localName(_ item: Item) -> String {
        prefix(item.url) + item.fileName
    }

    // What the name of every file downloaded from the URL starts with.
    static func prefix(_ url: String) -> String {
        String(ToolCacheBuildSpec.sha256Hex(Data(url.utf8)).prefix(16)) + "-"
    }

    func path(_ item: Item) -> URL {
        folder.appendingPathComponent(Self.localName(item))
    }

    func prepareFolder() throws {
        try StateFile.prepare(folder)
    }

    static func sha256(of url: URL) throws -> (hex: String, bytes: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256Hasher()
        var bytes: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(chunk)
            bytes += Int64(chunk.count)
        }
        return (hasher.finish(), bytes)
    }

    // A kept file is used only when its hash still equals its sidecar, the published digest and the last lock file.
    func kept(_ item: Item) -> Verified? {
        let file = path(item)
        guard let sidecar = try? String(contentsOf: file.appendingPathExtension("sha256"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let (hex, bytes) = try? Self.sha256(of: file), hex == sidecar,
              item.digest.map({ $0 == hex }) ?? true, item.previousSHA256.map({ $0 == hex }) ?? true else {
            return nil
        }
        return Verified(path: file.path, sha256: hex, bytes: bytes, digestChecked: item.digest != nil, reused: true)
    }

    func fetch(_ item: Item) async throws -> Verified {
        if let kept = kept(item) {
            return kept
        }
        let file = path(item)
        let part = file.appendingPathExtension("part")
        unlink(part.path)
        unlink(file.path)
        unlink(file.appendingPathExtension("sha256").path)
        guard let url = URL(string: item.url) else {
            throw ToolCacheFetchError(url: nil, reason: "\(item.fileName) has no valid URL")
        }
        let response: ToolCacheHTTPResponse
        do {
            let token = try await item.tokenRoot.asyncMap { try await self.token($0) } ?? nil
            response = try await fetcher.download(url, token: token, to: part)
        } catch {
            unlink(part.path)
            throw error
        }
        do {
            let (hex, bytes) = try Self.sha256(of: part)
            if let length = response.header("Content-Length").flatMap(Int64.init), length != bytes {
                throw ToolCacheFetchError(url: url, reason: "got \(bytes) bytes of the \(length) announced")
            }
            if let maxBytes = item.maxBytes, bytes > maxBytes {
                throw ToolCacheFetchError(url: url, reason: "is \(bytes) bytes, more than the \(maxBytes) sand accepts")
            }
            if let digest = item.digest, digest != hex {
                throw ToolCacheFetchError(url: url, reason: "its SHA-256 \(hex) is not the published \(digest)")
            }
            try Data((hex + "\n").utf8).write(to: file.appendingPathExtension("sha256"))
            guard rename(part.path, file.path) == 0 else {
                throw ToolCacheFetchError(url: url, reason: "cannot rename the download into place: \(String(cString: strerror(errno)))")
            }
            return Verified(path: file.path, sha256: hex, bytes: bytes, digestChecked: item.digest != nil, reused: false)
        } catch {
            unlink(part.path)
            unlink(file.appendingPathExtension("sha256").path)
            throw error
        }
    }

    // Only the files the new lock file names stay, and those downloaded from the URLs the cache's other images, which
    // share the folder, still need.
    func prune(keeping items: [Item], others: Set<String> = []) {
        let keep = Set(items.flatMap { [Self.localName($0), Self.localName($0) + ".sha256"] })
        let kept = Set(others.map(Self.prefix))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !keep.contains(name) && !kept.contains(String(name.prefix(17))) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else {
            return nil
        }
        return try await transform(value)
    }
}

struct SHA256Hasher {
    private var hasher = SHA256()

    mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    mutating func finish() -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
