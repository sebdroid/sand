import Darwin
import Foundation
import Security

enum GitHubAppKeySource: Hashable, Sendable {
    case file(String)
    case command([String])

    // nil unless exactly one of the two is set, which the validator reports.
    init?(path: String?, command: [String]?) {
        switch (path, command) {
        case let (path?, nil):
            self = .file(path)
        case let (nil, command?):
            self = .command(command)
        default:
            return nil
        }
    }

    static func decodeCommand<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, forKey key: Key) throws -> [String]? {
        do {
            return try container.decodeIfPresent([String].self, forKey: key)
        } catch let error as DecodingError {
            guard case .typeMismatch = error, (try? container.decode(String.self, forKey: key)) != nil else {
                throw error
            }
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "must be a list (the program, then each argument), for example [/usr/bin/security, find-generic-password, -s, sand-github-app, -w]. To use a shell, write [/bin/zsh, -c, \"...\"]."
            )
        }
    }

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
            return (.info, "\(rejected); loaded a new key from \(setting)")
        case .unchanged where ranHere:
            return (.warning, "\(rejected); \(setting) gave the same key, so the key is not the cause")
        case let .failed(error) where ranHere:
            return (.warning, "\(rejected) and loading the key again failed, so sand keeps the current key: \(setting): \(error)")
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
    // Where the config names the source, for the log lines of a reload.
    let setting: String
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
        setting: String? = nil,
        minimumReloadInterval: Duration = GitHubAppKeyHolder.minimumReloadInterval,
        loader: @escaping Loader = { source async throws(GitHubAppKeyError) in try await GitHubAppKeyLoader.load(source) }
    ) {
        self.source = source
        self.setting = setting ?? source.setting
        self.key = key
        self.minimumReloadInterval = minimumReloadInterval
        self.loader = loader
    }

    static func load(_ source: GitHubAppKeySource, setting: String? = nil) async throws(GitHubAppKeyError) -> GitHubAppKeyHolder {
        GitHubAppKeyHolder(source: source, key: try await GitHubAppKeyLoader.load(source), setting: setting)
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
            return GitHubAppKeyReloadResult(outcome: outcome, ranHere: false, setting: setting)
        case let .wait(task, ranHere):
            return GitHubAppKeyReloadResult(outcome: await task.value, ranHere: ranHere, setting: setting)
        }
    }

    // A key loaded elsewhere, by a reload's check. A request signed with the old key that GitHub then rejects sees
    // the new generation and is sent again with this key.
    func adopt(_ new: SecKey) -> Bool {
        lock.withLock {
            guard !Self.samePublicKey(key, new) else {
                return false
            }
            key = new
            generation += 1
            return true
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

// The keys sand run loaded, one holder per source, so entries that name the same file or command share one key.
struct GitHubAppKeys: Sendable {
    // An entry that names a key: a runners entry's provisioner.config or a github entry. The label is how the
    // validator names the entry.
    struct Owner: Equatable, Sendable {
        let label: String
        let name: String
        let settingPrefix: String

        static func runner(_ name: String) -> Owner {
            Owner(label: "runner \(name)", name: name, settingPrefix: "provisioner.config.")
        }

        static func server(_ label: String) -> Owner {
            Owner(label: label, name: label, settingPrefix: "")
        }
    }

    struct Use: Equatable, Sendable {
        let source: GitHubAppKeySource
        var owners: [Owner]

        var setting: String {
            "\(owners.first?.settingPrefix ?? "")\(source.setting)"
        }

        var names: [String] {
            owners.map(\.name)
        }
    }

    struct LoadFailure: Error, CustomStringConvertible {
        let description: String
    }

    struct NotLoaded: LocalizedError, CustomStringConvertible {
        let setting: String

        var description: String {
            "the key from \(setting) was not loaded"
        }

        var errorDescription: String? {
            description
        }
    }

    private var holders: [GitHubAppKeySource: GitHubAppKeyHolder] = [:]
    private var owners: [GitHubAppKeySource: [Owner]] = [:]

    // runners entries first, then github entries, each in config order.
    static func uses(in config: Config) -> [Use] {
        let runners = config.runners.filter { $0.provisioner.type == .github }.compactMap { runner in
            runner.provisioner.github?.privateKeySource.map { ($0, Owner.runner(runner.name)) }
        }
        let servers = config.github.indices.compactMap { index in
            config.github[index].privateKeySource.map { ($0, Owner.server(config.githubLabel(index))) }
        }
        var uses: [Use] = []
        for (source, owner) in runners + servers {
            if let index = uses.firstIndex(where: { $0.source == source }) {
                uses[index].owners.append(owner)
            } else {
                uses.append(Use(source: source, owners: [owner]))
            }
        }
        return uses
    }

    static func failureLine(for use: Use, _ error: GitHubAppKeyError) -> String {
        var line = "\(use.owners.first?.label ?? "<unnamed>"): \(use.setting): \(error)"
        if use.owners.count > 1 {
            line += " (also used by \(use.names.dropFirst().joined(separator: ", ")))"
        }
        return line
    }

    static func load(_ uses: [Use]) async throws(LoadFailure) -> GitHubAppKeys {
        var keys = GitHubAppKeys()
        for use in uses where keys.holders[use.source] == nil {
            do {
                keys.holders[use.source] = try await GitHubAppKeyHolder.load(use.source, setting: use.setting)
                keys.owners[use.source] = use.owners
            } catch {
                throw LoadFailure(description: failureLine(for: use, error))
            }
        }
        return keys
    }

    // For keys sand can do without: each one that fails is reported and left out.
    func adding(_ uses: [Use], failed: (String) -> Void) async -> GitHubAppKeys {
        var keys = self
        for use in uses where keys.holders[use.source] == nil {
            do {
                keys.holders[use.source] = try await GitHubAppKeyHolder.load(use.source, setting: use.setting)
                keys.owners[use.source] = use.owners
            } catch {
                failed(Self.failureLine(for: use, error))
            }
        }
        return keys
    }

    // Takes each key `loaded` holds for a source these keys hold too, and returns, for each key that changed, the
    // setting that names it and the entries that use it, which tell apart keys named by the same setting.
    func adopt(_ loaded: GitHubAppKeys) -> [String] {
        holders.compactMap { source, holder in
            guard let new = loaded.holders[source], holder.adopt(new.current) else {
                return nil
            }
            let entries = owners[source] ?? []
            var named = "\(holder.setting) of \(entries.first?.label ?? "<unnamed>")"
            if entries.count > 1 {
                named += " (also used by \(entries.dropFirst().map(\.name).joined(separator: ", ")))"
            }
            return named
        }.sorted()
    }

    func holder(for source: GitHubAppKeySource?) -> GitHubAppKeyHolder? {
        source.flatMap { holders[$0] }
    }

    func holder(for github: GitHubProvisionerConfig) -> GitHubAppKeyHolder? {
        holder(for: github.privateKeySource)
    }

    func auth(app: GitHubApp, source: GitHubAppKeySource?) throws -> GitHubAuth {
        guard let key = holder(for: source) else {
            throw NotLoaded(setting: source?.setting ?? "privateKeyPath or privateKeyCommand")
        }
        return GitHubAuth(app: app, key: key)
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
