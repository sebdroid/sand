import Darwin
import Foundation
import Security

enum GitHubAppKeySource: Hashable, Sendable {
    case file(String)

    var setting: String {
        switch self {
        case .file:
            return "privateKeyPath"
        }
    }
}

enum GitHubAppKeyError: Error, Equatable, CustomStringConvertible {
    case unreadableFile(path: String, reason: String)
    case notAKey(subject: String, reason: String)

    var description: String {
        switch self {
        case let .unreadableFile(path, reason):
            return "could not read \(path): \(reason)"
        case let .notAKey(subject, reason):
            return "\(subject) is not an RSA private key: \(reason)"
        }
    }
}

enum GitHubAppKeyLoader {
    static func load(_ source: GitHubAppKeySource) async throws(GitHubAppKeyError) -> SecKey {
        switch source {
        case let .file(path):
            return try loadFile(path)
        }
    }

    static func loadFile(_ path: String) throws(GitHubAppKeyError) -> SecKey {
        var contents: Data
        do {
            contents = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw .unreadableFile(path: path, reason: readFailureReason(error))
        }
        defer { contents.zeroize() }
        return try secKey(fromPEM: contents, subject: path)
    }

    static func secKey(fromPEM pem: Data, subject: String) throws(GitHubAppKeyError) -> SecKey {
        do {
            return try RSAPrivateKeyPEM.secKey(from: pem)
        } catch let GitHubAuthError.invalidPrivateKey(reason) {
            throw .notAKey(subject: subject, reason: reason)
        } catch {
            throw .notAKey(subject: subject, reason: String(describing: error))
        }
    }

    private static func readFailureReason(_ error: Error) -> String {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        return nsError.localizedDescription
    }
}

final class GitHubAppKeyHolder: @unchecked Sendable {
    let source: GitHubAppKeySource
    private let lock = NSLock()
    private var key: SecKey

    init(source: GitHubAppKeySource, key: SecKey) {
        self.source = source
        self.key = key
    }

    static func load(_ source: GitHubAppKeySource) async throws(GitHubAppKeyError) -> GitHubAppKeyHolder {
        GitHubAppKeyHolder(source: source, key: try await GitHubAppKeyLoader.load(source))
    }

    var current: SecKey {
        lock.withLock { key }
    }
}

struct GitHubAppKeys: Sendable {
    static let settingPrefix = "provisioner.config"

    struct Use: Equatable, Sendable {
        let source: GitHubAppKeySource
        var runners: [String]
    }

    struct LoadFailure: Error, CustomStringConvertible {
        let description: String
    }

    private let holders: [GitHubAppKeySource: GitHubAppKeyHolder]

    static func uses(in runners: [Config.RunnerConfig]) -> [Use] {
        var uses: [Use] = []
        for runner in runners where runner.provisioner.type == .github {
            guard let source = runner.provisioner.github?.privateKeySource else {
                continue
            }
            if let index = uses.firstIndex(where: { $0.source == source }) {
                uses[index].runners.append(runner.name)
            } else {
                uses.append(Use(source: source, runners: [runner.name]))
            }
        }
        return uses
    }

    static func failureLine(for use: Use, _ error: GitHubAppKeyError) -> String {
        var line = "runner \(use.runners.first ?? "<unnamed>"): \(settingPrefix).\(use.source.setting): \(error)"
        if use.runners.count > 1 {
            line += " (also used by \(use.runners.dropFirst().joined(separator: ", ")))"
        }
        return line
    }

    static func load(_ runners: [Config.RunnerConfig]) async throws(LoadFailure) -> GitHubAppKeys {
        var holders: [GitHubAppKeySource: GitHubAppKeyHolder] = [:]
        for use in uses(in: runners) {
            do {
                holders[use.source] = try await GitHubAppKeyHolder.load(use.source)
            } catch {
                throw LoadFailure(description: failureLine(for: use, error))
            }
        }
        return GitHubAppKeys(holders: holders)
    }

    func holder(for github: GitHubProvisionerConfig) -> GitHubAppKeyHolder? {
        github.privateKeySource.flatMap { holders[$0] }
    }
}

extension Data {
    mutating func zeroize() {
        let count = self.count
        guard count > 0 else {
            return
        }
        withUnsafeMutableBytes { buffer in
            _ = memset_s(buffer.baseAddress, count, 0, count)
        }
    }
}

extension Array where Element == UInt8 {
    mutating func zeroize() {
        let count = self.count
        guard count > 0 else {
            return
        }
        withUnsafeMutableBytes { buffer in
            _ = memset_s(buffer.baseAddress, count, 0, count)
        }
    }
}
