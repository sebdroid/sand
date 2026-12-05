import Foundation
import Security
import Testing
@testable import sand

private func secKey(_ key: GeneratedRSAKey) throws -> SecKey {
    try RSAPrivateKeyPEM.secKey(from: Data(key.pem.utf8))
}

private final class KeyCheckingSession: URLSessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var accepted: SecKey
    private var paths: [String] = []
    private let installationTokenStatus: Int

    init(accepting publicKey: SecKey, installationTokenStatus: Int = 201) {
        self.accepted = publicKey
        self.installationTokenStatus = installationTokenStatus
    }

    var requestedPaths: [String] {
        lock.withLock { paths }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let accepted = lock.withLock {
            paths.append(url.path)
            return self.accepted
        }
        let token = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("Bearer ".count))
        let (status, body): (Int, String)
        switch url.path {
        case "/orgs/org/installation":
            (status, body) = try jwtVerifies(token, with: accepted) ? (200, #"{"id":1}"#) : (401, #"{"message":"bad credentials"}"#)
        case "/app/installations/1/access_tokens":
            (status, body) = try jwtVerifies(token, with: accepted) ? (201, #"{"token":"access"}"#) : (401, #"{"message":"bad credentials"}"#)
        default:
            (status, body) = (installationTokenStatus, installationTokenStatus < 300 ? #"{"token":"runner"}"# : #"{"message":"bad credentials"}"#)
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private final class FakeKeySource: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<SecKey, GitHubAppKeyError>]
    private var calls = 0
    private let delay: Duration

    init(_ results: [Result<SecKey, GitHubAppKeyError>], delay: Duration = .zero) {
        self.results = results
        self.delay = delay
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func load() async throws(GitHubAppKeyError) -> SecKey {
        try? await Task.sleep(for: delay)
        let result = lock.withLock {
            calls += 1
            return results.count > 1 ? results.removeFirst() : results[0]
        }
        return try result.get()
    }
}

private final class ReloadLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [(LogLevel, String)] = []

    var all: [(LogLevel, String)] {
        lock.withLock { lines }
    }

    func append(_ level: LogLevel, _ message: String) {
        lock.withLock { lines.append((level, message)) }
    }
}

private func holder(initial: SecKey, source: FakeKeySource, interval: Duration = .seconds(300)) -> GitHubAppKeyHolder {
    GitHubAppKeyHolder(source: .command(["/bin/echo"]), key: initial, setting: "provisioner.config.privateKeyCommand", minimumReloadInterval: interval) { _ async throws(GitHubAppKeyError) in
        try await source.load()
    }
}

private func service(_ holder: GitHubAppKeyHolder, _ session: KeyCheckingSession, log: ReloadLogLines? = nil) -> GitHubService {
    var record: (@Sendable (LogLevel, String) -> Void)?
    if let log {
        record = { level, message in log.append(level, message) }
    }
    return GitHubService(auth: GitHubAuth(app: .appId(1), key: holder), session: session, organization: "org", repository: nil, host: .dotCom, log: record)
}

private func isUnauthorized(_ error: Error) -> Bool {
    if case GitHubServiceError.httpError(status: 401, _, _) = error {
        return true
    }
    return false
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(2))) struct GitHubKeyReloadTests {
    @Test func rejectedAppTokenLoadsTheKeyAgainAndRetriesOnce() async throws {
        let old = try generateRSAKey()
        let new = try generateRSAKey()
        let source = FakeKeySource([.success(try secKey(new))])
        let session = KeyCheckingSession(accepting: new.publicKey)
        let log = ReloadLogLines()
        let token = try await service(holder(initial: try secKey(old), source: source), session, log: log).runnerRegistrationToken()
        #expect(token == "runner")
        #expect(source.callCount == 1)
        #expect(session.requestedPaths == [
            "/orgs/org/installation",
            "/orgs/org/installation",
            "/app/installations/1/access_tokens",
            "/orgs/org/actions/runners/registration-token"
        ])
        #expect(log.all.map(\.0) == [.info])
        #expect(log.all.first?.1 == "GitHub rejected the App token (401); loaded a new key from provisioner.config.privateKeyCommand")
    }

    @Test func concurrentRejectionsShareOneReload() async throws {
        let old = try generateRSAKey()
        let new = try generateRSAKey()
        let source = FakeKeySource([.success(try secKey(new))], delay: .milliseconds(200))
        let shared = holder(initial: try secKey(old), source: source)
        let session = KeyCheckingSession(accepting: new.publicKey)
        let log = ReloadLogLines()
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask { try await service(shared, session, log: log).runnerRegistrationToken() }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(tokens == Array(repeating: "runner", count: 5))
        #expect(source.callCount == 1)
        #expect(log.all.filter { $0.0 == .info }.count == 1)
    }

    @Test func sameKeyReturnsTheOriginalError() async throws {
        let key = try generateRSAKey()
        let other = try generateRSAKey()
        let source = FakeKeySource([.success(try secKey(key))])
        let log = ReloadLogLines()
        let github = service(holder(initial: try secKey(key), source: source), KeyCheckingSession(accepting: other.publicKey), log: log)
        let error = await #expect(throws: GitHubServiceError.self) { try await github.runnerRegistrationToken() }
        #expect(error.map(isUnauthorized) == true)
        #expect(source.callCount == 1)
        #expect(log.all.map(\.0) == [.warning])
        #expect(log.all.first?.1 == "GitHub rejected the App token (401); provisioner.config.privateKeyCommand gave the same key, so the key is not the cause")
    }

    @Test func failedReloadKeepsTheCurrentKeyAndLogsOneWarning() async throws {
        let old = try generateRSAKey()
        let other = try generateRSAKey()
        let initial = try secKey(old)
        let source = FakeKeySource([.failure(.exited(program: "/usr/local/bin/aws", status: 255, stderrBytes: 80))])
        let keys = holder(initial: initial, source: source)
        let log = ReloadLogLines()
        let github = service(keys, KeyCheckingSession(accepting: other.publicKey), log: log)
        let error = await #expect(throws: GitHubServiceError.self) { try await github.runnerRegistrationToken() }
        #expect(error.map(isUnauthorized) == true)
        #expect(keys.current === initial)
        #expect(keys.currentGeneration == 0)
        #expect(log.all.map(\.0) == [.warning])
        #expect(log.all.first?.1 == "GitHub rejected the App token (401) and loading the key again failed, so sand keeps the current key: provisioner.config.privateKeyCommand: /usr/local/bin/aws exited with status 255 (it wrote 80 bytes to standard error, not shown)")
    }

    @Test func keyIsLoadedAgainAtMostOnceEveryFiveMinutes() async throws {
        let key = try generateRSAKey()
        let other = try generateRSAKey()
        let source = FakeKeySource([.success(try secKey(key))])
        let github = service(holder(initial: try secKey(key), source: source), KeyCheckingSession(accepting: other.publicKey))
        for _ in 0..<3 {
            await #expect(throws: GitHubServiceError.self) { try await github.runnerRegistrationToken() }
        }
        #expect(source.callCount == 1)

        let shortFloor = holder(initial: try secKey(key), source: source, interval: .zero)
        let again = service(shortFloor, KeyCheckingSession(accepting: other.publicKey))
        for _ in 0..<2 {
            await #expect(throws: GitHubServiceError.self) { try await again.runnerRegistrationToken() }
        }
        #expect(source.callCount == 3)
    }

    @Test func rejectionAfterAnotherRunnerReplacedTheKeyRetriesWithoutLoading() async throws {
        let old = try generateRSAKey()
        let new = try generateRSAKey()
        let source = FakeKeySource([.success(try secKey(new))])
        let keys = holder(initial: try secKey(old), source: source)
        let rejected = keys.currentGeneration
        #expect(await keys.reload(rejectedGeneration: rejected).outcome == .replaced)
        let late = await keys.reload(rejectedGeneration: rejected)
        #expect(late == GitHubAppKeyReloadResult(outcome: .replaced, ranHere: false, setting: "provisioner.config.privateKeyCommand"))
        #expect(late.logLine == nil)
        #expect(source.callCount == 1)
    }

    @Test func rejectedInstallationTokenDoesNotLoadTheKey() async throws {
        let key = try generateRSAKey()
        let source = FakeKeySource([.failure(.emptyOutput(program: "/bin/echo"))])
        let github = service(holder(initial: try secKey(key), source: source), KeyCheckingSession(accepting: key.publicKey, installationTokenStatus: 401))
        let error = await #expect(throws: GitHubServiceError.self) { try await github.runnerRegistrationToken() }
        #expect(error.map(isUnauthorized) == true)
        #expect(source.callCount == 0)
    }

    @Test func fileSourceReadsTheFileAgain() async throws {
        let old = try generateRSAKey()
        let new = try generateRSAKey()
        let url = try writeTempFile(contents: old.pem, suffix: ".pem")
        let keys = try await GitHubAppKeyHolder.load(.file(url.path))
        try new.pem.write(to: url, atomically: true, encoding: .utf8)
        let github = service(keys, KeyCheckingSession(accepting: new.publicKey))
        #expect(try await github.runnerRegistrationToken() == "runner")
        #expect(keys.currentGeneration == 1)
    }

    @Test func shutdownStopsAReloadInFlightAndStartsNoOther() async throws {
        let groups = KeyCommandGroups(guardsSignals: false)
        let runner = PrivateKeyCommand(killGrace: 1, groups: groups)
        let marker = try TemporaryFolders.make("reload").appendingPathComponent("started").path
        let command = ["/bin/sh", "-c", ": > \"$1\"; exec /bin/sleep 600", "sh", marker]
        let keys = GitHubAppKeyHolder(source: .command(command), key: try secKey(generateRSAKey()), minimumReloadInterval: .zero) { source async throws(GitHubAppKeyError) in
            guard case let .command(command) = source else {
                throw .emptyOutput(program: "")
            }
            return try await GitHubAppKeyLoader.loadCommand(command, runner: runner)
        }
        let reload = Task { await keys.reload(rejectedGeneration: 0) }
        try await waitUntil("the key command to start", every: .milliseconds(10)) { FileManager.default.fileExists(atPath: marker) }
        let started = ContinuousClock.now
        groups.cancelAll()
        #expect(await reload.value.outcome == .failed(.cancelled(program: "/bin/sh")))
        #expect(ContinuousClock.now - started < .seconds(60))
        await #expect(throws: GitHubAppKeyError.cancelled(program: "/bin/echo")) {
            _ = try await GitHubAppKeyLoader.loadCommand(["/bin/echo", "x"], runner: runner)
        }
    }
}
