import Darwin
import Foundation
import Security

enum GitHubAppKeySource: Hashable, Sendable {
    case file(String)
    case command([String])

    var setting: String {
        switch self {
        case .file:
            return "privateKeyPath"
        case .command:
            return "privateKeyCommand"
        }
    }

    var location: String {
        switch self {
        case let .file(path):
            return path
        case let .command(command):
            let program = command.first ?? ""
            return (try? PrivateKeyCommand.resolve(program)) ?? program
        }
    }
}

enum GitHubAppKeyError: Error, Equatable, CustomStringConvertible {
    case unreadableFile(path: String, reason: String)
    case notAKey(subject: String, reason: String)
    case programNotFound(name: String, searchPath: String?)
    case notExecutable(path: String)
    case spawnFailed(program: String, reason: String)
    case exited(program: String, status: Int32, stderrBytes: Int)
    case signaled(program: String, signal: Int32)
    case timedOut(program: String, seconds: TimeInterval)
    case emptyOutput(program: String)
    case outputTooLarge(program: String, limit: Int)
    case cancelled(program: String)

    var description: String {
        switch self {
        case let .unreadableFile(path, reason):
            return "could not read \(path): \(reason)"
        case let .notAKey(subject, reason):
            return "\(subject) is not an RSA private key: \(reason)"
        case let .programNotFound(name, searchPath?):
            return "program not found: \(name) (searched PATH \(searchPath))"
        case let .programNotFound(name, nil):
            return "program not found: \(name)"
        case let .notExecutable(path):
            return "\(path) is not executable"
        case let .spawnFailed(program, reason):
            return "could not start \(program): \(reason)"
        case let .exited(program, status, stderrBytes):
            let stderr = stderrBytes == 0
                ? "it wrote nothing to standard error"
                : "it wrote \(stderrBytes) bytes to standard error, not shown"
            return "\(program) exited with status \(status) (\(stderr))"
        case let .signaled(program, signal):
            return "\(program) was stopped by signal \(signal)"
        case let .timedOut(program, seconds):
            let limit = seconds.rounded() == seconds ? String(Int(seconds)) : String(seconds)
            return "\(program) did not finish within \(limit)s and was stopped"
        case let .emptyOutput(program):
            return "\(program) printed nothing on standard output"
        case let .outputTooLarge(program, limit):
            return "\(program) printed more than \(limit) bytes on standard output and was stopped"
        case let .cancelled(program):
            return "\(program) was stopped because sand is shutting down"
        }
    }
}

enum GitHubAppKeyLoader {
    static func load(_ source: GitHubAppKeySource) async throws(GitHubAppKeyError) -> SecKey {
        switch source {
        case let .file(path):
            return try loadFile(path)
        case let .command(command):
            return try await loadCommand(command)
        }
    }

    static func loadCommand(_ command: [String], runner: PrivateKeyCommand = PrivateKeyCommand()) async throws(GitHubAppKeyError) -> SecKey {
        let program = try PrivateKeyCommand.resolve(command.first ?? "")
        var output = try await runner.run(program: program, arguments: Array(command.dropFirst()))
        defer { output.zeroize() }
        return try secKey(fromOutput: output, program: program)
    }

    // security find-generic-password -w prints a multi-line value as hex, and binary secrets usually come back as base64.
    static func secKey(fromOutput output: [UInt8], program: String) throws(GitHubAppKeyError) -> SecKey {
        let subject = "the output of \(program)"
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || (0x09...0x0D).contains($0) }
        guard let first = output.firstIndex(where: { !isSpace($0) }), let last = output.lastIndex(where: { !isSpace($0) }) else {
            throw .emptyOutput(program: program)
        }
        var text = Data(output[first...last])
        defer { text.zeroize() }
        if containsBeginMarker(text) {
            return try secKey(fromPEM: text, subject: subject)
        }
        // Filled within its reserved capacity, so no partial copy is left behind in a freed buffer.
        var compact = Data(capacity: text.count)
        defer { compact.zeroize() }
        for byte in text where !isSpace(byte) {
            compact.append(byte)
        }
        var decoded = hexDecoded(compact) ?? Data(base64Encoded: compact) ?? Data()
        defer { decoded.zeroize() }
        guard containsBeginMarker(decoded) else {
            throw .notAKey(subject: subject, reason: "no PEM BEGIN line found")
        }
        return try secKey(fromPEM: decoded, subject: subject)
    }

    private static func containsBeginMarker(_ data: Data) -> Bool {
        data.range(of: Data("-----BEGIN ".utf8)) != nil
    }

    private static func hexDecoded(_ digits: Data) -> Data? {
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else {
            return nil
        }
        var result = Data(capacity: digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            guard let high = hexValue(digits[index]), let low = hexValue(digits[index + 1]) else {
                result.zeroize()
                return nil
            }
            result.append(high << 4 | low)
            index += 2
        }
        return result
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 0x30...0x39: return digit - 0x30
        case 0x41...0x46: return digit - 0x41 + 10
        case 0x61...0x66: return digit - 0x61 + 10
        default: return nil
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

enum GitHubAppKeyReload: Equatable, Sendable {
    case replaced
    case unchanged
    case failed(GitHubAppKeyError)
    case tooSoon
}

struct GitHubAppKeyReloadResult: Equatable, Sendable {
    let outcome: GitHubAppKeyReload
    let ranHere: Bool
    let setting: String

    // Only the caller that ran the reload logs it, so concurrent rejections give one line.
    var logLine: (level: LogLevel, message: String)? {
        let rejected = "GitHub rejected the App token (401)"
        switch outcome {
        case .replaced where ranHere:
            return (.info, "\(rejected); loaded a new key from \(GitHubAppKeys.settingPrefix).\(setting)")
        case .unchanged where ranHere:
            return (.warning, "\(rejected); \(GitHubAppKeys.settingPrefix).\(setting) gave the same key, so the key is not the cause")
        case let .failed(error) where ranHere:
            return (.warning, "\(rejected) and loading the key again failed, so sand keeps the current key: \(GitHubAppKeys.settingPrefix).\(setting): \(error)")
        case .tooSoon:
            return (.debug, "\(rejected); the key was loaded again less than 5 minutes ago, so sand does not load it now")
        default:
            return nil
        }
    }
}

final class GitHubAppKeyHolder: @unchecked Sendable {
    typealias Loader = @Sendable (GitHubAppKeySource) async throws(GitHubAppKeyError) -> SecKey

    static let minimumReloadInterval: Duration = .seconds(300)

    let source: GitHubAppKeySource
    private let loader: Loader
    private let minimumReloadInterval: Duration
    private let lock = NSLock()
    private var key: SecKey
    private var generation = 0
    private var reloading: Task<GitHubAppKeyReload, Never>?
    private var lastReload: ContinuousClock.Instant?

    init(
        source: GitHubAppKeySource,
        key: SecKey,
        minimumReloadInterval: Duration = GitHubAppKeyHolder.minimumReloadInterval,
        loader: @escaping Loader = { source async throws(GitHubAppKeyError) in try await GitHubAppKeyLoader.load(source) }
    ) {
        self.source = source
        self.key = key
        self.minimumReloadInterval = minimumReloadInterval
        self.loader = loader
    }

    static func load(_ source: GitHubAppKeySource) async throws(GitHubAppKeyError) -> GitHubAppKeyHolder {
        GitHubAppKeyHolder(source: source, key: try await GitHubAppKeyLoader.load(source))
    }

    var current: SecKey {
        lock.withLock { key }
    }

    var currentGeneration: Int {
        lock.withLock { generation }
    }

    func reload(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult {
        enum Step {
            case done(GitHubAppKeyReload)
            case wait(Task<GitHubAppKeyReload, Never>, ranHere: Bool)
        }
        let step: Step = lock.withLock {
            if generation != rejectedGeneration {
                return .done(.replaced)
            }
            if let reloading {
                return .wait(reloading, ranHere: false)
            }
            let now = ContinuousClock.now
            if let lastReload, now - lastReload < minimumReloadInterval {
                return .done(.tooSoon)
            }
            let task = Task { await self.loadAgain() }
            reloading = task
            lastReload = now
            return .wait(task, ranHere: true)
        }
        switch step {
        case let .done(outcome):
            return GitHubAppKeyReloadResult(outcome: outcome, ranHere: false, setting: source.setting)
        case let .wait(task, ranHere):
            return GitHubAppKeyReloadResult(outcome: await task.value, ranHere: ranHere, setting: source.setting)
        }
    }

    private func loadAgain() async -> GitHubAppKeyReload {
        let old = current
        let outcome: GitHubAppKeyReload
        do {
            let new = try await loader(source)
            if Self.samePublicKey(old, new) {
                outcome = .unchanged
            } else {
                lock.withLock {
                    key = new
                    generation += 1
                }
                outcome = .replaced
            }
        } catch {
            outcome = .failed(error)
        }
        lock.withLock { reloading = nil }
        return outcome
    }

    private static func samePublicKey(_ lhs: SecKey, _ rhs: SecKey) -> Bool {
        guard let lhsPublic = SecKeyCopyPublicKey(lhs), let rhsPublic = SecKeyCopyPublicKey(rhs),
              let lhsData = SecKeyCopyExternalRepresentation(lhsPublic, nil) as Data?,
              let rhsData = SecKeyCopyExternalRepresentation(rhsPublic, nil) as Data? else {
            return false
        }
        return lhsData == rhsData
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
