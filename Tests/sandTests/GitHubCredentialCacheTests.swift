import Foundation
import Testing
@testable import sand

private struct FixedAuth: GitHubAuthenticating {
    let appId: Int

    var app: GitHubApp {
        .appId(appId)
    }

    func token(now: Date) throws -> String {
        "jwt-\(appId)"
    }
}

private final class RecordingGitHubAPI: URLSessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [String: (status: Int, body: String)] = [:]
    private var log: [String] = []

    func respond(_ method: String, _ url: String, status: Int = 200, body: String) {
        lock.withLock { responses["\(method) \(url)"] = (status, body) }
    }

    var requests: [String] {
        lock.withLock { log }
    }

    func clear() {
        lock.withLock { log.removeAll() }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let key = "\(request.httpMethod ?? "GET") \(url.absoluteString)"
        let response = lock.withLock {
            log.append(key)
            return responses[key]
        }
        guard let response else {
            throw NSError(domain: "unexpected request \(key)", code: 1)
        }
        await Task.yield()
        return (Data(response.body.utf8), HTTPURLResponse(url: url, statusCode: response.status, httpVersion: nil, headerFields: nil)!)
    }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_700_000_000)

    var now: Date {
        lock.withLock { current }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

@Suite(.removesTemporaryFolders)
struct GitHubCredentialCacheTests {
    private static let api = "https://api.github.com"
    private static let lookup = "GET \(api)/orgs/org/installation"
    private static let mint = "POST \(api)/app/installations/1/access_tokens"
    private static let register = "POST \(api)/orgs/org/actions/runners/registration-token"

    private let session = RecordingGitHubAPI()
    private let clock = FakeClock()

    private func expiry(in seconds: TimeInterval) -> String {
        clock.now.addingTimeInterval(seconds).formatted(.iso8601)
    }

    private func respondToOrg(expiresIn seconds: TimeInterval? = 3600, apiURL: String = api, appId: Int = 1) {
        let expiresAt = seconds.map { ",\"expires_at\":\"\(expiry(in: $0))\"" } ?? ""
        session.respond("GET", "\(apiURL)/orgs/org/installation", body: "{\"id\":\(appId)}")
        session.respond("POST", "\(apiURL)/app/installations/\(appId)/access_tokens", status: 201, body: "{\"token\":\"access-\(appId)\"\(expiresAt)}")
        session.respond("POST", "\(apiURL)/orgs/org/actions/runners/registration-token", status: 201, body: "{\"token\":\"runner\"}")
    }

    private func service(
        _ cache: GitHubCredentialCache,
        repository: String? = nil,
        host: GitHubHost = .dotCom,
        appId: Int = 1
    ) -> GitHubService {
        GitHubService(auth: FixedAuth(appId: appId), session: session, organization: "org", repository: repository, host: host, credentials: cache)
    }

    private func makeCache() -> GitHubCredentialCache {
        GitHubCredentialCache(now: { [clock] in clock.now })
    }

    @Test func entriesSharingAnAppAndOrganizationShareOneToken() async throws {
        respondToOrg()
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        _ = try await service(cache).runnerRegistrationToken()
        #expect(session.requests == [Self.lookup, Self.mint, Self.register, Self.register])
    }

    @Test func theTokenOfAnInstallationIsSharedAcrossRepositories() async throws {
        for repository in ["a", "b"] {
            session.respond("GET", "\(Self.api)/repos/org/\(repository)/installation", body: "{\"id\":1}")
            session.respond("POST", "\(Self.api)/repos/org/\(repository)/actions/runners/registration-token", status: 201, body: "{\"token\":\"runner\"}")
        }
        session.respond("POST", "\(Self.api)/app/installations/1/access_tokens", status: 201, body: "{\"token\":\"access\",\"expires_at\":\"\(expiry(in: 3600))\"}")
        let cache = makeCache()
        _ = try await service(cache, repository: "a").runnerRegistrationToken()
        _ = try await service(cache, repository: "b").runnerRegistrationToken()
        #expect(session.requests == [
            "GET \(Self.api)/repos/org/a/installation",
            Self.mint,
            "POST \(Self.api)/repos/org/a/actions/runners/registration-token",
            "GET \(Self.api)/repos/org/b/installation",
            "POST \(Self.api)/repos/org/b/actions/runners/registration-token"
        ])
    }

    @Test func differentServersAndAppsDoNotShareCredentials() async throws {
        let ghes = try GitHubHost(serverUrl: "https://ghes.example.com")
        let cache = makeCache()
        respondToOrg()
        _ = try await service(cache).runnerRegistrationToken()
        respondToOrg(apiURL: ghes.apiURL)
        _ = try await service(cache, host: ghes).runnerRegistrationToken()
        respondToOrg(appId: 2)
        _ = try await service(cache, appId: 2).runnerRegistrationToken()
        let mints = session.requests.filter { $0.hasPrefix("POST") && $0.hasSuffix("/access_tokens") }
        #expect(mints == [
            Self.mint,
            "POST https://ghes.example.com/api/v3/app/installations/1/access_tokens",
            "POST \(Self.api)/app/installations/2/access_tokens"
        ])
    }

    @Test func anAppNamedByClientIdIsNotTheAppWithThatNumber() async throws {
        let cache = makeCache()
        let byNumber = GitHubCredentialCache.Installation(apiURL: Self.api, app: .appId(1), id: 1)
        let byClientId = GitHubCredentialCache.Installation(apiURL: Self.api, app: .clientId("1"), id: 1)
        let expiresAt = clock.now.addingTimeInterval(3600)

        let first = try await cache.accessToken(for: byNumber) { .init(value: "number", expiresAt: expiresAt) }
        let second = try await cache.accessToken(for: byClientId) { .init(value: "client", expiresAt: expiresAt) }

        #expect([first, second] == ["number", "client"])
    }

    @Test func aTokenIsMintedAgainShortlyBeforeItExpires() async throws {
        respondToOrg(expiresIn: 3600)
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        clock.advance(3600 - GitHubCredentialCache.refreshMargin - 1)
        _ = try await service(cache).runnerRegistrationToken()
        clock.advance(2)
        _ = try await service(cache).runnerRegistrationToken()
        #expect(session.requests == [Self.lookup, Self.mint, Self.register, Self.register, Self.mint, Self.register])
    }

    @Test func aTokenWithoutAnExpiryIsNotCached() async throws {
        respondToOrg(expiresIn: nil)
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        _ = try await service(cache).runnerRegistrationToken()
        #expect(session.requests == [Self.lookup, Self.mint, Self.register, Self.mint, Self.register])
    }

    @Test func a401DropsTheCachedToken() async throws {
        respondToOrg()
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        session.respond("POST", "\(Self.api)/orgs/org/actions/runners/registration-token", status: 401, body: "{}")
        await #expect(throws: GitHubServiceError.self) {
            _ = try await service(cache).runnerRegistrationToken()
        }
        respondToOrg()
        session.clear()
        _ = try await service(cache).runnerRegistrationToken()
        #expect(session.requests == [Self.mint, Self.register])
    }

    @Test func a404FromTheTokenRequestDropsTheInstallationID() async throws {
        respondToOrg()
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        clock.advance(3600)
        session.respond("POST", "\(Self.api)/app/installations/1/access_tokens", status: 404, body: "{}")
        await #expect(throws: GitHubServiceError.self) {
            _ = try await service(cache).runnerRegistrationToken()
        }
        respondToOrg()
        session.clear()
        _ = try await service(cache).runnerRegistrationToken()
        #expect(session.requests == [Self.lookup, Self.mint, Self.register])
    }

    @Test func concurrentEntriesWaitForOneLookupAndOneToken() async throws {
        respondToOrg()
        let cache = makeCache()
        let first = service(cache)
        let second = service(cache)
        async let a = first.runnerRegistrationToken()
        async let b = second.runnerRegistrationToken()
        _ = try await (a, b)
        #expect(session.requests.filter { $0 == Self.lookup }.count == 1)
        #expect(session.requests.filter { $0 == Self.mint }.count == 1)
        #expect(session.requests.filter { $0 == Self.register }.count == 2)
    }

    @Test func deletingARunnerUsesTheCachedToken() async throws {
        respondToOrg()
        session.respond("GET", "\(Self.api)/orgs/org/actions/runners?name=r1", body: "{\"runners\":[{\"id\":7,\"name\":\"r1\"}]}")
        session.respond("DELETE", "\(Self.api)/orgs/org/actions/runners/7", status: 204, body: "")
        let cache = makeCache()
        _ = try await service(cache).runnerRegistrationToken()
        session.clear()
        #expect(try await service(cache).deleteRunner(named: "r1"))
        #expect(session.requests == ["GET \(Self.api)/orgs/org/actions/runners?name=r1", "DELETE \(Self.api)/orgs/org/actions/runners/7"])
    }
}
