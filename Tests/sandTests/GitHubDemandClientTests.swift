import Foundation
import Testing
@testable import sand

final class DemandFixture: Sendable {
    let session: FakeGitHubSession
    let manual = ManualDemandClock()
    let holds: GitHubHolds
    let credentials: GitHubCredentialCache
    let config: Config

    init(_ yaml: String, session: FakeGitHubSession = FakeGitHubSession()) throws {
        self.session = session
        holds = GitHubHolds(clock: manual.clock)
        credentials = GitHubCredentialCache(now: manual.clock.date)
        config = try Config.load(path: writeTempFile(contents: yaml).path)
    }

    func client(entries: [Int] = [0], session: URLSessionProtocol? = nil) throws -> GitHubDemandClient {
        try GitHubDemandClient(
            config: config,
            entries: entries,
            session: session ?? self.session,
            auth: MockAuth(),
            guest: { $0.guestOverride },
            credentials: credentials,
            holds: holds,
            clock: manual.clock
        )
    }

    var sent: [String] {
        session.requests.map { FakeGitHubSession.key(method: $0.httpMethod ?? "GET", url: $0.url!) }
    }

    func sent(_ key: String) -> [URLRequest] {
        session.requests.filter { FakeGitHubSession.key(method: $0.httpMethod ?? "GET", url: $0.url!) == key }
    }

    func pollingKey(_ installation: Int) -> HoldKey {
        HoldKey(apiURL: "https://api.example.ghe.com", app: .appId(1), installation: installation, counter: .polling)
    }

    func answerInstallation(_ id: Int, for target: String, permissions: String = #"{"actions":"read","organization_self_hosted_runners":"write"}"#) {
        let path = target.contains("/") ? "/repos/\(target)/installation" : "/orgs/\(target)/installation"
        session.answer("GET", path, status: 200, body: #"{"id":\#(id),"permissions":\#(permissions),"suspended_at":null}"#)
    }

    func answerToken(_ installation: Int) {
        session.answer("POST", "/app/installations/\(installation)/access_tokens", status: 201, body: #"{"token":"ghs_secret\#(installation)","expires_at":"2027-01-15T09:00:00Z"}"#)
    }

    func answerRepositories(_ repositories: [(id: Int, fullName: String)], archived: Set<String> = [], headers: [String: String] = [:]) {
        session.answer("GET", "/installation/repositories?per_page=100", status: 200, headers: headers, body: repositoriesJSON(repositories, archived: archived))
    }

    func answerRuns(_ repository: String, _ status: String, _ runs: [String] = [], code: Int = 200, headers: [String: String] = [:], page: Int? = nil) {
        session.answer("GET", runsPath(repository, status, page: page), status: code, headers: headers, body: #"{"total_count":\#(runs.count),"workflow_runs":[\#(runs.joined(separator: ","))]}"#)
    }

    func answerJobs(_ repository: String, run: Int, _ jobs: [String], code: Int = 200, headers: [String: String] = [:]) {
        session.answer("GET", jobsPath(repository, run: run), status: code, headers: headers, body: #"{"total_count":\#(jobs.count),"jobs":[\#(jobs.joined(separator: ","))]}"#)
    }

    func answerNoRuns(_ repository: String) {
        answerRuns(repository, "queued")
        answerRuns(repository, "in_progress")
    }

    func answerGroups(_ organization: String, _ groups: String = defaultGroupJSON) {
        session.answer("GET", "/orgs/\(organization)/actions/runner-groups?per_page=100", status: 200, body: #"{"total_count":1,"runner_groups":[\#(groups)]}"#)
    }
}

func runsPath(_ repository: String, _ status: String, page: Int? = nil) -> String {
    "/repos/\(repository)/actions/runs?status=\(status)&per_page=100&exclude_pull_requests=true" + (page.map { "&page=\($0)" } ?? "")
}

func jobsPath(_ repository: String, run: Int) -> String {
    "/repos/\(repository)/actions/runs/\(run)/jobs?filter=latest&per_page=100"
}

let defaultGroupJSON = #"{"id":1,"name":"Default","visibility":"all","default":true,"inherited":false,"allows_public_repositories":true}"#

func repositoriesJSON(_ repositories: [(id: Int, fullName: String)], archived: Set<String> = []) -> String {
    let items = repositories.map { repository in
        let parts = repository.fullName.split(separator: "/")
        return #"{"id":\#(repository.id),"name":"\#(parts[1])","full_name":"\#(repository.fullName)","owner":{"login":"\#(parts[0])"},"private":true,"archived":\#(archived.contains(repository.fullName))}"#
    }
    return #"{"total_count":\#(repositories.count),"repositories":[\#(items.joined(separator: ","))]}"#
}

func demandConfig(organizations: [String] = ["ios"], repositories: [String] = [], runnerGroup: String? = nil, pollInterval: String = "30s") -> String {
    """
    runnerTypes:
      - name: macos-27
        vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
    github:
      - name: work
        serverUrl: https://example.ghe.com
        appId: 42
        privateKeyPath: /tmp/work.pem
        organizations: [\(organizations.joined(separator: ", "))]
        repositories: [\(repositories.joined(separator: ", "))]
        pollInterval: \(pollInterval)
    \(runnerGroup.map { "    runnerGroup: \($0)" } ?? "")
    """
}

// Yields a few times before each answer, so concurrent callers get the chance to interleave.
final class YieldingSession: URLSessionProtocol, Sendable {
    let inner: FakeGitHubSession

    init(_ inner: FakeGitHubSession) {
        self.inner = inner
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        for _ in 0..<20 {
            await Task.yield()
        }
        return try await inner.data(for: request)
    }
}

@Suite(.removesTemporaryFolders)
struct GitHubDemandClientTests {
    private func healthyOrganization(runnerGroup: String? = nil) throws -> DemandFixture {
        let fixture = try organizationWithoutRuns(runnerGroup: runnerGroup)
        fixture.answerNoRuns("ios/app")
        return fixture
    }

    private func organizationWithoutRuns(runnerGroup: String? = nil) throws -> DemandFixture {
        let fixture = try DemandFixture(demandConfig(runnerGroup: runnerGroup))
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        return fixture
    }

    @Test func aRefreshLooksUpTheInstallationMintsAndReadsRepositoriesAndGroupsInOrder() async throws {
        let fixture = try healthyOrganization(runnerGroup: "macos")
        fixture.answerGroups("ios", defaultGroupJSON + #",{"id":2,"name":"macOS","visibility":"selected","default":false,"inherited":false,"allows_public_repositories":false}"#)
        fixture.session.answer("GET", "/orgs/ios/actions/runner-groups/2/repositories?per_page=100", status: 200, body: #"{"total_count":1,"repositories":[{"id":10}]}"#)
        let client = try fixture.client()

        let statuses = await client.poll().installations

        #expect(fixture.sent == [
            "GET /orgs/ios/installation",
            "POST /app/installations/1234/access_tokens",
            "GET /installation/repositories?per_page=100",
            "GET /orgs/ios/actions/runner-groups?per_page=100",
            "GET /orgs/ios/actions/runner-groups/2/repositories?per_page=100",
            "GET \(runsPath("ios/app", "queued"))",
            "GET \(runsPath("ios/app", "in_progress"))",
        ])
        let status = try #require(statuses.first)
        #expect(statuses.count == 1)
        #expect(status.id == 1234)
        #expect(status.targets == ["organization ios"])
        #expect(status.state == .ok)
        #expect(status.watchedRepositories == 1)
        #expect(status.requests == RequestCount(sent: 5, ok: 5, notModified: 0, other: 0))
        #expect(await client.installationDetails(1234) == InstallationDetails(permissions: ["actions": "read", "organization_self_hosted_runners": "write"], suspendedAt: nil))
        #expect(fixture.sent("GET /installation/repositories?per_page=100").first?.value(forHTTPHeaderField: "Authorization") == "Bearer ghs_secret1234")
        #expect(fixture.sent("GET /orgs/ios/installation").first?.value(forHTTPHeaderField: "Authorization") == "Bearer jwt")
    }

    @Test func theClientTakesTheShortestPollIntervalAndJoinsServerNames() async throws {
        let fixture = try DemandFixture("""
        runnerTypes:
          - name: macos-27
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            organizations: [iOS]
            pollInterval: 1m
          - name: tools
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            organizations: [ios]
            repositories: [Tools/CLI]
            pollInterval: 20s
        """)
        let client = try fixture.client(entries: [0, 1])
        #expect(client.server == "work, tools")
        #expect(client.pollInterval == .seconds(20))
        #expect(client.organizationTargets == ["ios"])
        #expect(client.repositoryTargets == ["tools/cli"])
        #expect(client.host.apiURL == "https://api.example.ghe.com")
    }

    @Test func installationsAreRefreshedEveryTenMinutes() async throws {
        let fixture = try healthyOrganization()
        fixture.answerGroups("ios")
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(300))
        _ = await client.poll()
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 1)

        fixture.manual.advance(by: .seconds(300))
        _ = await client.poll()
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 2)
        #expect(fixture.sent("GET /orgs/ios/installation").count == 1)
        #expect(fixture.sent("POST /app/installations/1234/access_tokens").count == 1)
    }

    @Test func aRefreshAsksWithTheStoredETagAndKeepsTheListsOn304() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/lib")], headers: ["ETag": #""r1""#])
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 304)
        fixture.answerGroups("ios")
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(600))
        let statuses = await client.poll().installations

        let asked = fixture.sent("GET /installation/repositories?per_page=100")
        #expect(asked.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, #""r1""#])
        #expect(asked.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        #expect(statuses.first?.watchedRepositories == 2)
        #expect(statuses.first?.requests.notModified == 1)
    }

    @Test func aRefreshAnswered422HoldsPollingForTheMinimumHold() async throws {
        let fixture = try healthyOrganization()
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 422, body: #"{"message":"Validation Failed"}"#)
        fixture.answerGroups("ios")
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(600))
        let statuses = await client.poll().installations

        let hold = try #require(await fixture.holds.hold(for: fixture.pollingKey(1234)))
        #expect(hold.until == fixture.manual.at(.seconds(660)))
        #expect(hold.reason == .rateLimited)
        #expect(statuses.first?.state == .held(hold))

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 2)
    }

    @Test func aRefreshRefusedWithoutPermissionHoldsTheInstallationTenMinutes() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.session.answer("GET", "/orgs/ios/actions/runner-groups?per_page=100", status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        let client = try fixture.client()

        let statuses = await client.poll().installations
        let hold = try #require(await fixture.holds.hold(for: fixture.pollingKey(1234)))
        #expect(hold.reason == .missingPermission("the runner group list of ios answered 403 Resource not accessible by integration"))
        #expect(hold.until == fixture.manual.at(.seconds(600)))
        #expect(statuses.first?.state == .held(hold))

        fixture.manual.advance(by: .seconds(599))
        _ = await client.poll()
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 1)
    }

    @Test func aFailedRefreshKeepsTheEarlierListsAndTriesAgainAtTheNextPoll() async throws {
        let fixture = try healthyOrganization()
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 502, body: "bad gateway")
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 200, body: repositoriesJSON([(10, "ios/app"), (11, "ios/lib")]))
        fixture.answerGroups("ios")
        fixture.answerNoRuns("ios/lib")
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(600))
        let failed = await client.poll().installations
        guard case .failed(let message) = failed.first?.state else {
            Issue.record("expected a failed refresh, got \(String(describing: failed.first?.state))")
            return
        }
        #expect(message.contains("502"))
        #expect(failed.first?.watchedRepositories == 1)

        fixture.manual.advance(by: .seconds(30))
        let refreshed = await client.poll().installations
        #expect(refreshed.first?.state == .ok)
        #expect(refreshed.first?.watchedRepositories == 2)
    }

    @Test func aRefreshWithoutAnyListReportsTheFailure() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.session.answerWithoutHTTP("GET", "/installation/repositories?per_page=100")
        let client = try fixture.client()

        let statuses = await client.poll().installations
        guard case .failed(let message) = statuses.first?.state else {
            Issue.record("expected a failure, got \(String(describing: statuses.first?.state))")
            return
        }
        #expect(message.hasSuffix("no answer: GitHub API returned an unexpected response for https://api.example.ghe.com/installation/repositories?per_page=100"))
        #expect(statuses.first?.watchedRepositories == 0)
    }

    @Test func a401DropsTheTokenSoTheNextPollMintsAgainWithoutShowingIt() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 401, body: #"{"message":"Bad credentials"}"#)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerNoRuns("ios/app")
        let client = try fixture.client()

        let first = await client.poll().installations
        guard case .failed(let message) = first.first?.state else {
            Issue.record("expected a failure, got \(String(describing: first.first?.state))")
            return
        }
        #expect(message.contains("401"))
        #expect(!message.contains("ghs_secret"))

        let second = await client.poll().installations
        #expect(second.first?.state == .ok)
        #expect(fixture.sent("POST /app/installations/1234/access_tokens").count == 2)
    }

    @Test func archivedRepositoriesAndOtherOwnersAreNotWatched() async throws {
        let fixture = try DemandFixture(demandConfig(repositories: ["tools/cli"]))
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerInstallation(1234, for: "tools/cli")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/old"), (12, "tools/cli"), (13, "tools/other")], archived: ["ios/old"])
        fixture.answerGroups("ios")
        let client = try fixture.client()

        let statuses = await client.poll().installations
        #expect(statuses.count == 1)
        #expect(statuses.first?.targets == ["organization ios", "repository tools/cli"])
        #expect(statuses.first?.watchedRepositories == 2)
        #expect(statuses.first?.skippedRepositories == [:])
        #expect(fixture.sent("GET /orgs/tools/actions/runner-groups?per_page=100").isEmpty)
    }

    @Test func aMintAnswered404DropsTheInstallationAndTheNextPollLooksItUpAgain() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.session.answer("POST", "/app/installations/1234/access_tokens", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerNoRuns("ios/app")
        let client = try fixture.client()

        let first = await client.poll().installations
        guard case .notInstalled = first.first?.state else {
            Issue.record("expected not installed, got \(String(describing: first.first?.state))")
            return
        }
        let second = await client.poll().installations
        #expect(second.first?.state == .ok)
        #expect(fixture.sent("GET /orgs/ios/installation").count == 2)
    }

    @Test func aRepositoryListAnswered404DropsTheInstallationAndTheNextPollLooksItUpAgain() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.session.answer("GET", "/installation/repositories?per_page=100", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerNoRuns("ios/app")
        let client = try fixture.client()

        let first = await client.poll()
        guard case .failed(let message) = first.installations.first?.state else {
            Issue.record("expected a failure, got \(String(describing: first.installations.first?.state))")
            return
        }
        #expect(message.contains("404"))
        #expect(first.lastSuccessfulPoll == nil)
        let second = await client.poll().installations
        #expect(second.first?.state == .ok)
        #expect(fixture.sent("GET /orgs/ios/installation").count == 2)
        #expect(fixture.sent("POST /app/installations/1234/access_tokens").count == 2)
    }

    @Test func aRepositoryTargetThatMovesToAnotherInstallationIsWatchedThereAfterOneRefresh() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: [], repositories: ["ios/tool"]))
        fixture.answerInstallation(1, for: "ios/tool")
        fixture.answerInstallation(2, for: "ios/tool")
        fixture.answerToken(1)
        fixture.answerToken(2)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerRepositories([(11, "ios/tool")])
        let client = try fixture.client()

        let first = await client.poll().installations
        #expect(first.first?.id == 1)
        #expect(first.first?.watchedRepositories == 0)
        #expect(first.first?.skippedRepositories["ios/tool"] == "not returned by the repository list of installation 1")

        let second = await client.poll().installations
        #expect(second.map(\.id) == [2])
        #expect(second.first?.watchedRepositories == 1)
        #expect(second.first?.skippedRepositories == [:])
        #expect(fixture.sent("GET /repos/ios/tool/installation").count == 2)
    }

    @Test func aRepositoryTheSameInstallationKeepsLeavingOutIsDroppedOnlyOnce() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: [], repositories: ["ios/tool"]))
        fixture.answerInstallation(1, for: "ios/tool")
        fixture.answerToken(1)
        fixture.answerRepositories([(10, "ios/app")])
        let client = try fixture.client()

        _ = await client.poll()
        _ = await client.poll()
        fixture.manual.advance(by: .seconds(600))
        let third = await client.poll().installations
        #expect(fixture.sent("GET /repos/ios/tool/installation").count == 2)
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 2)
        #expect(third.first?.skippedRepositories["ios/tool"] != nil)
    }

    @Test func aLookupAnsweredByARateLimitIsHeldNotNotInstalled() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.session.answer("GET", "/orgs/ios/installation", status: 403, headers: [
            "x-ratelimit-limit": "5000",
            "x-ratelimit-remaining": "0",
            "x-ratelimit-reset": "1800001800",
        ], body: #"{"message":"API rate limit exceeded"}"#)
        let client = try fixture.client()

        let first = await client.poll().installations
        guard case .held(let hold) = first.first?.state else {
            Issue.record("expected held, got \(String(describing: first.first?.state))")
            return
        }
        #expect(first.first?.id == nil)
        #expect(first.first?.targets == ["organization ios"])
        #expect(hold.until == fixture.manual.at(.seconds(1_800)))

        fixture.manual.advance(by: .seconds(60))
        let second = await client.poll().installations
        #expect(second.first?.state == .held(hold))
        #expect(fixture.sent.count == 1)
    }

    @Test func aLookupAnswered404IsNotInstalledAndARepositoryRedirectIsMoved() async throws {
        let fixture = try DemandFixture(demandConfig(repositories: ["someone/tool"]))
        fixture.session.answer("GET", "/orgs/ios/installation", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "/repos/someone/tool/installation", status: 301, headers: ["Location": "https://api.example.ghe.com/repositories/5/installation"])
        let client = try fixture.client()

        let statuses = await client.poll().installations
        #expect(statuses.map(\.targets) == [["organization ios"], ["repository someone/tool"]])
        guard case .notInstalled(let message) = statuses[0].state, case .moved = statuses[1].state else {
            Issue.record("unexpected states \(statuses.map(\.state))")
            return
        }
        #expect(message.contains("404"))
    }

    @Test func aSilentServerCostsOneLookupPerPollAndTheNextPollStartsAtTheNextTarget() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: ["ios", "mac"], repositories: ["tools/cli"]))
        let client = try fixture.client()

        let first = await client.poll().installations
        #expect(fixture.sent == ["GET /orgs/ios/installation"])
        #expect(first.map(\.targets) == [["organization ios"], ["organization mac"], ["repository tools/cli"]])
        guard case .failed(let message) = first[0].state else {
            Issue.record("expected a failure, got \(first[0].state)")
            return
        }
        #expect(message.contains("the installation lookup for organization ios got no answer"))
        #expect(first[1].state == .failed("not tried: work did not answer"))
        #expect(first[2].state == .failed("not tried: work did not answer"))

        _ = await client.poll()
        _ = await client.poll()
        _ = await client.poll()
        #expect(fixture.sent == [
            "GET /orgs/ios/installation",
            "GET /orgs/mac/installation",
            "GET /repos/tools/cli/installation",
            "GET /orgs/ios/installation",
        ])
    }

    @Test func aLookupThatAnswersWithAnErrorDoesNotStopTheOthers() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: ["ios", "mac"], repositories: ["tools/cli"]))
        fixture.session.answer("GET", "/orgs/ios/installation", status: 502, body: "bad gateway")
        let client = try fixture.client()

        let statuses = await client.poll().installations
        #expect(fixture.sent == ["GET /orgs/ios/installation", "GET /orgs/mac/installation"])
        #expect(statuses[2].state == .failed("not tried: work did not answer"))

        _ = await client.poll()
        #expect(fixture.sent.suffix(1) == ["GET /repos/tools/cli/installation"])
    }

    @Test func aFailedVisibilityReadGivesTheJobItsErrorForThatPoll() async throws {
        let inherited = #"{"id":5,"name":"enterprise-macs","visibility":"all","default":false,"inherited":true,"allows_public_repositories":true}"#
        let fixture = try organizationWithoutRuns(runnerGroup: "enterprise-macs")
        fixture.answerGroups("ios", defaultGroupJSON + "," + inherited)
        let visible = "/orgs/ios/actions/runner-groups?visible_to_repository=app&per_page=100"
        fixture.session.answer("GET", visible, status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        fixture.session.answer("GET", visible, status: 200, body: #"{"total_count":1,"runner_groups":[\#(inherited)]}"#)
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.jobs.first?.match == .unmatched(.groupUnknown(
            group: "enterprise-macs",
            reason: "runner group enterprise-macs could not be checked for ios/app: 403 Resource not accessible by integration"
        )))

        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(second.jobs.first?.match == .matched(routeIndex: 0, scope: .organization("ios")))
    }

    @Test func theClientRemembersAtMost2000RunsAndDropsTheLeastRecentlyConfirmed() async throws {
        let fixture = try organizationWithoutRuns()
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", (1...1_500).map { runJSON($0) })
        fixture.answerRuns("ios/app", "queued", (1_001...2_100).map { runJSON($0) })
        fixture.answerRuns("ios/app", "in_progress", code: 502)
        let client = try fixture.client()

        _ = await client.poll()
        #expect(await client.rememberedRunIDs.count == 1_500)

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        let remembered = await client.rememberedRunIDs
        #expect(remembered.count == GitHubDemandClient.maxRememberedRuns)
        #expect(remembered.isSuperset(of: Set(1_001...2_100)))
        #expect(Set(1...1_000).subtracting(remembered).count == 100)
    }

    private static let runnersEntryConfig = """
    pollInterval: 45s
    runnerTypes:
      - name: macos-27
        vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
    github:
      - name: work
        serverUrl: https://example.ghe.com
        appId: 42
        privateKeyPath: /tmp/work.pem
        organizations: [ios]
        pollInterval: 20s
    runners:
      - name: tool
        vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
        warm: 0
        provisioner:
          type: github
          config:
            appId: 7
            organization: Someone
            repository: Tool
            privateKeyPath: /tmp/dotcom.pem
            runnerName: tool
    """

    private func clients(_ fixture: DemandFixture) throws -> (clients: [GitHubDemandClient], credentials: [DemandCredential]) {
        var given: [DemandCredential] = []
        let clients = try GitHubDemandClient.clients(
            config: fixture.config,
            session: fixture.session,
            auth: { credential in
                given.append(credential)
                return MockAuth()
            },
            guest: { $0.guestOverride },
            credentials: fixture.credentials,
            holds: fixture.holds,
            clock: fixture.manual.clock
        )
        return (clients, given)
    }

    @Test func aRunnersEntryWithoutAGithubEntryOfItsPairGetsItsOwnClientWithTheTopLevelPollInterval() throws {
        let fixture = try DemandFixture(Self.runnersEntryConfig)

        let (clients, given) = try clients(fixture)

        #expect(clients.map(\.server) == ["work", "runner tool"])
        #expect(clients.map(\.pollInterval) == [.seconds(20), .seconds(45)])
        let tool = clients[1]
        #expect(tool.host.apiURL == "https://api.github.com")
        #expect(tool.organizationTargets.isEmpty)
        #expect(tool.repositoryTargets == ["someone/tool"])
        #expect(tool.listedRepositories == ["someone/tool"])
        #expect(tool.routes.map(\.runner) == [0])
        #expect(tool.routes.first?.entry == nil)
        #expect(tool.routes.first?.typeIndex == 1)
        #expect(clients[0].routes.allSatisfy { $0.runner == nil })
        guard given.count == 2, case .server(let server) = given[0], case .runner(let github) = given[1] else {
            Issue.record("unexpected credentials \(given)")
            return
        }
        #expect(server.appId == 42)
        #expect(github.appId == 7)

        let withoutTopLevel = try DemandFixture(Self.runnersEntryConfig.replacingOccurrences(of: "pollInterval: 45s\n", with: ""))
        #expect(try self.clients(withoutTopLevel).clients.map(\.pollInterval) == [.seconds(20), .seconds(30)])
        #expect(fixture.session.requests.isEmpty)
    }

    @Test func aRunnersEntryOfAGithubEntrysPairJoinsItsClient() throws {
        let yaml = Self.runnersEntryConfig
            .replacingOccurrences(of: "appId: 7", with: "appId: 42\n        serverUrl: https://example.ghe.com")
            .replacingOccurrences(of: "organization: Someone", with: "organization: iOS")
        let fixture = try DemandFixture(yaml)

        let clients = try clients(fixture).clients

        #expect(clients.map(\.server) == ["work"])
        let client = try #require(clients.first)
        #expect(client.pollInterval == .seconds(20))
        #expect(client.organizationTargets == ["ios"])
        #expect(client.repositoryTargets == ["ios/tool"])
        #expect(client.listedRepositories == ["ios/tool"])
        #expect(client.routes.map(\.runner) == [nil, 0])
    }

    @Test func aRunnersEntrysJobsGetItsScopeAndItsRouteSortsAfterEveryType() async throws {
        let fixture = try DemandFixture("""
        runnerTypes:
          - name: macos-27
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            organizations: [ios]
        runners:
          - name: tool
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
            warm: 0
            provisioner:
              type: github
              config: { appId: 42, serverUrl: https://example.ghe.com, organization: ios, repository: tool, privateKeyPath: /tmp/work.pem, runnerName: tool }
          - name: burst
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
            provisioner:
              type: github
              config: { appId: 42, serverUrl: https://example.ghe.com, organization: ios, privateKeyPath: /tmp/work.pem, runnerName: burst, extraLabels: [macos-27] }
        """)
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerInstallation(1234, for: "ios/tool")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/tool")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        fixture.answerRuns("ios/tool", "queued", [runJSON(8)])
        fixture.answerRuns("ios/tool", "in_progress")
        fixture.answerJobs("ios/tool", run: 8, [jobJSON(457, run: 8, labels: ["self-hosted", "macOS"]), jobJSON(458, run: 8)])
        let client = try #require(try clients(fixture).clients.first)
        #expect(client.routes.map(\.index) == [0, 1, 2])
        #expect(client.routes.map(\.typeIndex) == [0, 1, 2])

        let snapshot = await client.poll()

        #expect(snapshot.installations.map(\.scopes) == [[.organization("ios"), .repository("ios/tool")]])
        let jobs = Dictionary(uniqueKeysWithValues: snapshot.jobs.map { ($0.job.id, $0) })
        #expect(jobs[456]?.match == .matched(routeIndex: 0, scope: .organization("ios")))
        #expect(jobs[456]?.servingRoutes == [0, 2])
        #expect(jobs[457]?.match == .matched(routeIndex: 1, scope: .repository("ios/tool")))
        #expect(jobs[457]?.servingRoutes == [1])
        #expect(jobs[458]?.match == .unmatched(.noRouteWithLabels(["self-hosted", "macos-27"])))
        #expect(jobs[458]?.servingRoutes == [])
    }

    @Test func aTargetThatFailsCarriesItsScope() async throws {
        let fixture = try DemandFixture(demandConfig(repositories: ["someone/tool"]))
        fixture.session.answer("GET", "/orgs/ios/installation", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "/repos/someone/tool/installation", status: 404, body: #"{"message":"Not Found"}"#)
        let client = try fixture.client()

        let statuses = await client.poll().installations

        #expect(statuses.map(\.scopes) == [[.organization("ios")], [.repository("someone/tool")]])
    }

    @Test func twoConcurrentPollsSendEachRequestOnceAndShareTheResult() async throws {
        let fixture = try healthyOrganization()
        fixture.answerGroups("ios")
        let client = try fixture.client(session: YieldingSession(fixture.session))

        async let first = client.poll()
        async let second = client.poll()
        let (a, b) = await (first, second)

        #expect(a == b)
        #expect(fixture.sent == [
            "GET /orgs/ios/installation",
            "POST /app/installations/1234/access_tokens",
            "GET /installation/repositories?per_page=100",
            "GET /orgs/ios/actions/runner-groups?per_page=100",
            "GET \(runsPath("ios/app", "queued"))",
            "GET \(runsPath("ios/app", "in_progress"))",
        ])
    }
}
