import Foundation
import Testing
@testable import sand

func runJSON(_ id: Int, status: String = "queued", created: Int? = nil, updated: Int? = nil, attempt: Int = 1) -> String {
    let createdAt = Date(timeIntervalSince1970: TimeInterval(1_799_990_000 + (created ?? id))).ISO8601Format()
    let updatedAt = Date(timeIntervalSince1970: TimeInterval(1_799_990_000 + (updated ?? created ?? id))).ISO8601Format()
    return #"{"id":\#(id),"status":"\#(status)","created_at":"\#(createdAt)","updated_at":"\#(updatedAt)","run_attempt":\#(attempt)}"#
}

func jobJSON(_ id: Int, run: Int, status: String = "queued", conclusion: String? = nil, labels: [String] = ["self-hosted", "macos-27"], runner: String? = nil) -> String {
    let labelList = labels.map { "\"\($0)\"" }.joined(separator: ",")
    let conclusionValue = conclusion.map { "\"\($0)\"" } ?? "null"
    let runnerValue = runner.map { "\"\($0)\"" } ?? "null"
    return #"{"id":\#(id),"run_id":\#(run),"run_attempt":1,"status":"\#(status)","conclusion":\#(conclusionValue),"completed_at":null,"name":"build","workflow_name":"CI","labels":[\#(labelList)],"runner_group_id":0,"runner_group_name":"","created_at":"2027-01-15T07:00:00Z","runner_name":\#(runnerValue),"html_url":null}"#
}

@Suite(.removesTemporaryFolders)
struct GitHubDemandPollTests {
    private static let refresh = [
        "GET /orgs/ios/installation",
        "POST /app/installations/1234/access_tokens",
        "GET /installation/repositories?per_page=100",
        "GET /orgs/ios/actions/runner-groups?per_page=100",
    ]

    private func organization(_ repositories: [String], runnerGroup: String? = nil, groups: String = defaultGroupJSON) throws -> DemandFixture {
        let fixture = try DemandFixture(demandConfig(runnerGroup: runnerGroup))
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories(repositories.enumerated().map { (10 + $0.offset, $0.element) })
        fixture.answerGroups("ios", groups)
        return fixture
    }

    private func oneQueuedJob(_ fixture: DemandFixture, repository: String, run: Int, job: Int) {
        fixture.answerRuns(repository, "queued", [runJSON(run)])
        fixture.answerRuns(repository, "in_progress")
        fixture.answerJobs(repository, run: run, [jobJSON(job, run: run)])
    }

    private func setRemaining(_ remaining: Int, resetIn seconds: Int, _ fixture: DemandFixture) async {
        let wallClock = Int(fixture.manual.clock.date().timeIntervalSince1970)
        let headers = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(remaining)", "x-ratelimit-reset": "\(wallClock + seconds)"]
        await fixture.holds.record(GitHubResponse(status: 200, headers: headers, body: Data()), as: .success, for: fixture.pollingKey(1234))
    }

    private func ifNoneMatch(_ fixture: DemandFixture, _ path: String) -> [String?] {
        fixture.sent("GET \(path)").map { $0.value(forHTTPHeaderField: "If-None-Match") }
    }

    @Test func onePollReadsRunsAndJobsInOrder() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress", [runJSON(8, status: "in_progress")])
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        fixture.answerJobs("ios/app", run: 8, [jobJSON(457, run: 8, status: "in_progress", runner: "sand-1")])
        let client = try fixture.client()

        let snapshot = await client.poll()

        #expect(fixture.sent == Self.refresh + [
            "GET \(runsPath("ios/app", "queued"))",
            "GET \(runsPath("ios/app", "in_progress"))",
            "GET \(jobsPath("ios/app", run: 7))",
            "GET \(jobsPath("ios/app", run: 8))",
        ])
        let job = try #require(snapshot.jobs.first)
        #expect(snapshot.jobs.count == 1)
        #expect(job.job.id == 456)
        #expect(job.job.repository == "ios/app")
        #expect(job.match == .matched(routeIndex: 0, scope: .organization("ios")))
        #expect(job.observedAt == fixture.manual.at(.zero))
        #expect(snapshot.busyRunnerNames == ["sand-1"])
        #expect(snapshot.server == "work")
        #expect(snapshot.lastSuccessfulPoll == fixture.manual.at(.zero))
        let status = try #require(snapshot.installations.first)
        #expect(status.notReached == 0)
        #expect(status.lapPolls == 1)
        #expect(status.cappedListings.isEmpty)
        #expect(status.requests.sent == 6)
    }

    @Test func twoEntriesForOneServerAndAppReadASharedRepositoryOnce() async throws {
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
          - name: work-tools
            serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: /tmp/work.pem
            repositories: [ios/app]
        """)
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerInstallation(1234, for: "ios/app")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        oneQueuedJob(fixture, repository: "ios/app", run: 7, job: 456)
        let client = try fixture.client(entries: [0, 1])

        let snapshot = await client.poll()

        #expect(snapshot.installations.map(\.targets) == [["organization ios", "repository ios/app"]])
        #expect(fixture.sent("GET \(runsPath("ios/app", "queued"))").count == 1)
        guard case .matched(let routeIndex, let scope) = snapshot.jobs.first?.match else {
            Issue.record("expected a match, got \(String(describing: snapshot.jobs.first?.match))")
            return
        }
        #expect(scope == .repository("ios/app"))
        #expect(client.routes.first { $0.index == routeIndex }?.entry == 1)
    }

    @Test func aSecondPollAsksWithETagsAndReadsUnchangedQueuedRunsEveryFiveMinutes() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)], headers: ["ETag": #""q1""#])
        fixture.answerRuns("ios/app", "queued", code: 304)
        fixture.answerRuns("ios/app", "in_progress", headers: ["ETag": #""p1""#])
        fixture.answerRuns("ios/app", "in_progress", code: 304)
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)], headers: ["ETag": #""j1""#])
        fixture.answerJobs("ios/app", run: 7, [], code: 304)
        let client = try fixture.client()

        let first = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()

        #expect(ifNoneMatch(fixture, runsPath("ios/app", "queued")) == [nil, #""q1""#])
        #expect(ifNoneMatch(fixture, runsPath("ios/app", "in_progress")) == [nil, #""p1""#])
        #expect(fixture.sent("GET \(jobsPath("ios/app", run: 7))").count == 1)
        #expect(second.jobs.map(\.job) == first.jobs.map(\.job))
        #expect(second.installations.first?.requests == RequestCount(sent: 2, ok: 0, notModified: 2, other: 0))

        fixture.manual.advance(by: .seconds(240))
        _ = await client.poll()
        #expect(fixture.sent("GET \(jobsPath("ios/app", run: 7))").count == 1)

        fixture.manual.advance(by: .seconds(30))
        let fifth = await client.poll()
        #expect(ifNoneMatch(fixture, jobsPath("ios/app", run: 7)) == [nil, nil])
        #expect(fifth.jobs.map(\.job.id) == [456])
    }

    @Test func aChangedQueuedRunHasItsJobsReadAgain() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "queued", [runJSON(7, updated: 99)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(jobsPath("ios/app", run: 7))").count == 2)
    }

    @Test func aQueuedRunListedUnchangedConfirmsItsJobsAtThatListing() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)], headers: ["ETag": #""q1""#])
        fixture.answerRuns("ios/app", "queued", code: 304)
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()

        #expect(fixture.sent("GET \(jobsPath("ios/app", run: 7))").count == 1)
        #expect(second.jobs.map(\.observedAt) == [fixture.manual.at(.seconds(30))])
    }

    @Test func aChangedQueuedRunWhoseJobsWereNotReadAgainKeepsTheirEarlierObservation() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "queued", [runJSON(7, updated: 99)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        fixture.answerJobs("ios/app", run: 7, [], code: 500)
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()

        #expect(fixture.sent("GET \(jobsPath("ios/app", run: 7))").count == 2)
        #expect(second.jobs.map(\.observedAt) == [fixture.manual.at(.zero)])
    }

    @Test func aFirstPageAnswered304WithoutALinkStillLeadsToPageTwoWithItsOwnETag() async throws {
        let fixture = try organization(["ios/app"])
        let next = #"<https://api.example.ghe.com\#(runsPath("ios/app", "queued", page: 2))>; rel="next""#
        fixture.answerRuns("ios/app", "queued", [runJSON(7)], headers: ["ETag": #""a""#, "Link": next])
        fixture.answerRuns("ios/app", "queued", code: 304)
        fixture.answerRuns("ios/app", "queued", [runJSON(9)], headers: ["ETag": #""b""#], page: 2)
        fixture.answerRuns("ios/app", "queued", code: 304, page: 2)
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        fixture.answerJobs("ios/app", run: 9, [jobJSON(457, run: 9)])
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        let snapshot = await client.poll()

        #expect(ifNoneMatch(fixture, runsPath("ios/app", "queued", page: 2)) == [nil, #""b""#])
        #expect(snapshot.jobs.map(\.job.id) == [456, 457])
    }

    @Test func aJobsListIsAskedWithoutItsETagFiveMinutesAfterThe200() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued")
        fixture.answerRuns("ios/app", "in_progress", [runJSON(8, status: "in_progress")])
        fixture.answerJobs("ios/app", run: 8, [jobJSON(457, run: 8, status: "in_progress", runner: "sand-1")], headers: ["ETag": #""j8""#])
        fixture.answerJobs("ios/app", run: 8, [], code: 304)
        let client = try fixture.client()

        _ = await client.poll()
        for _ in 0..<10 {
            fixture.manual.advance(by: .seconds(30))
            _ = await client.poll()
        }

        #expect(ifNoneMatch(fixture, jobsPath("ios/app", run: 8)) == [nil] + Array(repeating: #""j8""#, count: 9) + [nil])
    }

    @Test func aFailedListingForgetsItsETag() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", headers: ["ETag": #""q1""#])
        fixture.answerRuns("ios/app", "queued", code: 500, headers: ["ETag": #""q2""#])
        fixture.answerRuns("ios/app", "queued")
        fixture.answerRuns("ios/app", "in_progress")
        let client = try fixture.client()

        for _ in 0..<3 {
            _ = await client.poll()
            fixture.manual.advance(by: .seconds(30))
        }
        #expect(ifNoneMatch(fixture, runsPath("ios/app", "queued")) == [nil, #""q1""#, nil])
    }

    @Test func aURLWithAPollIntervalIsNotAskedAgainSooner() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", headers: ["X-Poll-Interval": "60"])
        fixture.answerRuns("ios/app", "in_progress")
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(runsPath("ios/app", "queued"))").count == 1)
        #expect(fixture.sent("GET \(runsPath("ios/app", "in_progress"))").count == 2)

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(runsPath("ios/app", "queued"))").count == 2)
    }

    @Test func aListingThatReachesTenPagesIsCappedAndDropsNoRuns() async throws {
        let fixture = try organization(["ios/app"])
        for page in 1...10 {
            let next = #"<https://api.example.ghe.com\#(runsPath("ios/app", "queued", page: page + 1))>; rel="next""#
            fixture.answerRuns("ios/app", "queued", [runJSON(100 + page)], headers: ["Link": next], page: page == 1 ? nil : page)
            fixture.answerJobs("ios/app", run: 100 + page, [jobJSON(1_000 + page, run: 100 + page)])
        }
        fixture.answerRuns("ios/app", "queued", [], headers: ["Link": #"<https://api.example.ghe.com\#(runsPath("ios/app", "queued", page: 2))>; rel="next""#])
        fixture.answerRuns("ios/app", "in_progress")
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.cappedListings == ["https://api.example.ghe.com\(runsPath("ios/app", "queued"))"])
        #expect(first.jobs.count == 10)
        #expect(fixture.sent("GET \(runsPath("ios/app", "queued", page: 11))").isEmpty)

        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(second.jobs.map(\.job.id).contains(1_001))
        #expect(second.jobs.count == 10)
    }

    @Test func runsThatLeftTwoCompleteListingsAreDropped() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "queued")
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [jobJSON(456, run: 7)])
        let client = try fixture.client()

        #expect(await client.poll().jobs.map(\.job.id) == [456])
        fixture.manual.advance(by: .seconds(30))
        #expect(await client.poll().jobs.isEmpty)
    }

    @Test func theCapLeavesTheLastRepositoryForTheNextPoll() async throws {
        let fixture = try organization(["ios/a", "ios/b", "ios/c"])
        for (offset, repository) in ["ios/a", "ios/b", "ios/c"].enumerated() {
            oneQueuedJob(fixture, repository: repository, run: offset + 1, job: 100 + offset)
        }
        await setRemaining(16, resetIn: 30, fixture)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.notReached == 1)
        #expect(first.installations.first?.requests.sent == 8)
        #expect(first.jobs.map(\.job.repository) == ["ios/a", "ios/b"])
        #expect(fixture.sent("GET \(runsPath("ios/c", "queued"))").isEmpty)

        let sentBefore = fixture.sent.count
        _ = await client.poll()
        #expect(fixture.sent[sentBefore] == "GET \(runsPath("ios/c", "queued"))")
    }

    @Test func aRepositoryLargerThanTheCapIsFinishedInTheNextPollWithoutListingAgain() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        let next = #"<https://api.example.ghe.com\#(runsPath("ios/a", "in_progress", page: 2))>; rel="next""#
        fixture.answerRuns("ios/a", "queued")
        fixture.answerRuns("ios/a", "in_progress", (1...100).map { runJSON($0, status: "in_progress") }, headers: ["Link": next])
        fixture.answerRuns("ios/a", "in_progress", (101...150).map { runJSON($0, status: "in_progress") }, page: 2)
        for run in 1...150 {
            fixture.answerJobs("ios/a", run: run, [jobJSON(10_000 + run, run: run, status: "in_progress", runner: "runner-\(run)")])
        }
        oneQueuedJob(fixture, repository: "ios/b", run: 900, job: 9_000)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.requests.sent == 100)
        #expect(first.installations.first?.notReached == 2)
        #expect(fixture.sent("GET \(jobsPath("ios/a", run: 95))").count == 1)
        #expect(fixture.sent("GET \(jobsPath("ios/a", run: 96))").isEmpty)

        let second = await client.poll()
        #expect(second.installations.first?.notReached == 0)
        #expect(second.installations.first?.requests.sent == 58)
        #expect(fixture.sent("GET \(runsPath("ios/a", "queued"))").count == 1)
        #expect(fixture.sent("GET \(runsPath("ios/a", "in_progress"))").count == 1)
        #expect((1...150).allSatisfy { fixture.sent("GET \(jobsPath("ios/a", run: $0))").count == 1 })
        #expect(second.jobs.map(\.job.id) == [9_000])
        #expect(second.busyRunnerNames.contains("runner-150"))
        #expect(!second.busyRunnerNames.contains("runner-1"))
    }

    @Test func aQueuedJobInARepositoryTheCapCutOffKeepsItsEarlierObservation() async throws {
        let fixture = try organization(["ios/a", "ios/b", "ios/c"])
        for (offset, repository) in ["ios/a", "ios/b", "ios/c"].enumerated() {
            oneQueuedJob(fixture, repository: repository, run: offset + 1, job: 100 + offset)
        }
        let client = try fixture.client()

        _ = await client.poll()
        fixture.manual.advance(by: .seconds(60))
        await setRemaining(6, resetIn: 30, fixture)
        let second = await client.poll()

        #expect(second.installations.first?.notReached == 2)
        let cutOff = try #require(second.jobs.first { $0.job.repository == "ios/c" })
        #expect(cutOff.observedAt == fixture.manual.at(.zero))
        #expect(second.jobs.count == 3)
    }

    @Test func onlyJobsThatAreQueuedWithoutAConclusionAreDemand() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [
            jobJSON(1, run: 7),
            jobJSON(2, run: 7, status: "waiting"),
            jobJSON(3, run: 7, status: "pending"),
            jobJSON(4, run: 7, status: "requested"),
            jobJSON(5, run: 7, conclusion: "cancelled"),
        ])
        let client = try fixture.client()

        #expect(await client.poll().jobs.map(\.job.id) == [1])
    }

    @Test func aRepositoryAnswering404IsSkippedAndTheNextOneIsRead() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.answerRuns("ios/a", "queued", code: 404)
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.skippedRepositories["ios/a"]?.hasPrefix("404") == true)
        #expect(first.installations.first?.state == .ok)
        #expect(first.jobs.map(\.job.id) == [200])

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(runsPath("ios/a", "queued"))").count == 1)
        #expect(fixture.sent("GET \(runsPath("ios/b", "queued"))").count == 2)
    }

    @Test func aRepositoryAnsweringARedirectIsSkippedAndTheInstallationRefreshes() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.answerRuns("ios/a", "queued", code: 301, headers: ["Location": "https://api.example.ghe.com/repositories/10/actions/runs"])
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.skippedRepositories["ios/a"]?.contains("301") == true)
        #expect(first.jobs.map(\.job.id) == [200])

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET /installation/repositories?per_page=100").count == 2)
    }

    @Test func aForbiddenRepositorySkipsOnlyThatRepository() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.session.answer("GET", runsPath("ios/a", "queued"), status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.skippedRepositories["ios/a"] == "403 Resource not accessible by integration")
        #expect(await fixture.holds.hold(for: fixture.pollingKey(1234)) == nil)

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(runsPath("ios/a", "queued"))").count == 1)
        #expect(fixture.sent("GET \(runsPath("ios/b", "queued"))").count == 2)
    }

    @Test func aForbiddenRepositoryAloneDoesNotHoldWhenTheCapReachedOnlyIt() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.session.answer("GET", runsPath("ios/a", "queued"), status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        await setRemaining(8, resetIn: 30, fixture)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.notReached == 1)
        #expect(first.installations.first?.state == .ok)
        #expect(await fixture.holds.hold(for: fixture.pollingKey(1234)) == nil)
    }

    @Test func twoForbiddenRepositoriesWithoutAnySuccessHoldTheInstallation() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.session.answer("GET", runsPath("ios/a", "queued"), status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        fixture.session.answer("GET", runsPath("ios/b", "queued"), status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        let client = try fixture.client()

        let snapshot = await client.poll()
        let hold = try #require(await fixture.holds.hold(for: fixture.pollingKey(1234)))
        #expect(hold.reason == .missingPermission("Resource not accessible by integration"))
        #expect(hold.until == fixture.manual.at(.seconds(600)))
        #expect(snapshot.installations.first?.state == .held(hold))
        #expect(snapshot.lastSuccessfulPoll == nil)
    }

    @Test func aRateLimitOnTheFirstListingEndsThePollUntilTheHoldEnds() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.answerRuns("ios/a", "queued", code: 429)
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        guard case .held(let hold) = first.installations.first?.state else {
            Issue.record("expected held, got \(String(describing: first.installations.first?.state))")
            return
        }
        #expect(hold.until == fixture.manual.at(.seconds(60)))
        #expect(fixture.sent("GET \(runsPath("ios/b", "queued"))").isEmpty)
        #expect(first.lastSuccessfulPoll == nil)

        let sentBefore = fixture.sent.count
        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(fixture.sent.count == sentBefore)
        #expect(second.installations.first?.state == .held(hold))

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent.count > sentBefore)
    }

    @Test func aJobForAnInheritedGroupAsksVisibleToRepositoryOnceInTenMinutes() async throws {
        let inherited = #"{"id":5,"name":"enterprise-macs","visibility":"all","default":false,"inherited":true,"allows_public_repositories":true}"#
        let fixture = try organization(["ios/app"], runnerGroup: "enterprise-macs", groups: defaultGroupJSON + "," + inherited)
        let visible = "/orgs/ios/actions/runner-groups?visible_to_repository=app&per_page=100"
        fixture.session.answer("GET", visible, status: 200, body: #"{"total_count":1,"runner_groups":[\#(inherited)]}"#)
        oneQueuedJob(fixture, repository: "ios/app", run: 7, job: 456)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(fixture.sent("GET \(visible)").count == 1)
        #expect(first.jobs.first?.match == .matched(routeIndex: 0, scope: .organization("ios")))

        fixture.manual.advance(by: .seconds(570))
        _ = await client.poll()
        #expect(fixture.sent("GET \(visible)").count == 1)

        fixture.manual.advance(by: .seconds(30))
        _ = await client.poll()
        #expect(fixture.sent("GET \(visible)").count == 2)
    }

    @Test func aRepositoryWhoseListingTheCapCutIsReadFirstInTheNextPoll() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.answerRuns("ios/a", "queued")
        fixture.answerRuns("ios/a", "in_progress", (1...3).map { runJSON($0, status: "in_progress") })
        for run in 1...3 {
            fixture.answerJobs("ios/a", run: run, [jobJSON(1_000 + run, run: run, status: "in_progress")])
        }
        let page2 = #"<https://api.example.ghe.com\#(runsPath("ios/b", "queued", page: 2))>; rel="next""#
        let page3 = #"<https://api.example.ghe.com\#(runsPath("ios/b", "queued", page: 3))>; rel="next""#
        fixture.answerRuns("ios/b", "queued", [runJSON(50)], headers: ["Link": page2])
        fixture.answerRuns("ios/b", "queued", [runJSON(50), runJSON(60)], headers: ["Link": page2])
        fixture.answerRuns("ios/b", "queued", [runJSON(51)], headers: ["Link": page3], page: 2)
        fixture.answerRuns("ios/b", "queued", [runJSON(52)], page: 3)
        fixture.answerRuns("ios/b", "in_progress")
        for run in [50, 51, 52, 60] {
            fixture.answerJobs("ios/b", run: run, [jobJSON(5_000 + run, run: run)])
        }
        let client = try fixture.client()

        var snapshots: [DemandSnapshot] = []
        var firstRequests: [String] = []
        for _ in 0..<4 {
            await setRemaining(16, resetIn: 30, fixture)
            let sentBefore = fixture.sent.count
            snapshots.append(await client.poll())
            firstRequests.append(fixture.sent[sentBefore])
            fixture.manual.advance(by: .seconds(30))
        }

        #expect(fixture.sent("GET \(runsPath("ios/b", "in_progress"))").count == 2)
        #expect(snapshots[2].installations.first?.notReached == 1)
        #expect(firstRequests[3] == "GET \(runsPath("ios/b", "queued"))")
        #expect(snapshots[3].jobs.map(\.job.id).contains(5_060))
    }

    @Test func listingsThatDoNotFitInAWholeCapArePassedOver() async throws {
        let fixture = try organization(["ios/big", "ios/small"])
        for page in 1...9 {
            let next = #"<https://api.example.ghe.com\#(runsPath("ios/big", "queued", page: page + 1))>; rel="next""#
            fixture.answerRuns("ios/big", "queued", [runJSON(100 + page)], headers: ["Link": next], page: page == 1 ? nil : page)
        }
        oneQueuedJob(fixture, repository: "ios/small", run: 7, job: 700)
        let client = try fixture.client()

        var firstRequests: [String] = []
        var snapshots: [DemandSnapshot] = []
        for _ in 0..<3 {
            await setRemaining(16, resetIn: 30, fixture)
            let sentBefore = fixture.sent.count
            snapshots.append(await client.poll())
            firstRequests.append(fixture.sent[sentBefore])
            fixture.manual.advance(by: .seconds(30))
        }

        #expect(firstRequests[1] == "GET \(runsPath("ios/big", "queued"))")
        #expect(firstRequests[2] == "GET \(runsPath("ios/small", "queued"))")
        #expect(snapshots[1].installations.first?.cappedListings == ["https://api.example.ghe.com\(runsPath("ios/big", "queued"))"])
        #expect(snapshots[2].jobs.map(\.job.id) == [700])
    }

    @Test func aJobsListTheCapCutCarriesOnFromItsNextPage() async throws {
        let fixture = try organization(["ios/app"])
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        let jobs = jobsPath("ios/app", run: 7)
        for page in 1...3 {
            let next = page < 3 ? ["Link": #"<https://api.example.ghe.com\#(jobs)&page=\#(page + 1)>; rel="next""#] : [:]
            fixture.session.answer("GET", page == 1 ? jobs : "\(jobs)&page=\(page)", status: 200, headers: next, body: #"{"total_count":3,"jobs":[\#(jobJSON(page, run: 7))]}"#)
        }
        let client = try fixture.client()

        await setRemaining(12, resetIn: 30, fixture)
        let first = await client.poll()
        #expect(first.jobs.isEmpty)
        #expect(first.installations.first?.notReached == 1)
        #expect(fixture.sent("GET \(jobs)&page=3").isEmpty)

        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(second.jobs.map(\.job.id) == [1, 2, 3])
        #expect(fixture.sent("GET \(runsPath("ios/app", "queued"))").count == 1)
        #expect(fixture.sent("GET \(jobs)").count == 1)
        #expect(fixture.sent("GET \(jobs)&page=3").count == 1)
    }

    @Test func aServerErrorOnAListingIsReportedAndThePollIsNotSuccessful() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.answerRuns("ios/a", "queued", code: 502)
        fixture.answerRuns("ios/a", "queued")
        fixture.answerRuns("ios/a", "in_progress")
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        let status = try #require(first.installations.first)
        #expect(status.state == .ok)
        #expect(status.unreadRepositories["ios/a"]?.contains("502") == true)
        #expect(status.skippedRepositories.isEmpty)
        #expect(first.lastSuccessfulPoll == nil)
        #expect(first.jobs.map(\.job.id) == [200])

        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(second.installations.first?.unreadRepositories.isEmpty == true)
        #expect(second.lastSuccessfulPoll == fixture.manual.at(.seconds(30)))
    }

    @Test func aListingWithoutAnAnswerEndsTheInstallationsPollAndTheNextStartsThere() async throws {
        let fixture = try organization(["ios/a", "ios/b"])
        fixture.session.answerWithoutHTTP("GET", runsPath("ios/a", "queued"))
        fixture.answerRuns("ios/a", "queued")
        fixture.answerRuns("ios/a", "in_progress")
        oneQueuedJob(fixture, repository: "ios/b", run: 2, job: 200)
        let client = try fixture.client()

        let first = await client.poll()
        guard case .failed(let message) = first.installations.first?.state else {
            Issue.record("expected failed, got \(String(describing: first.installations.first?.state))")
            return
        }
        #expect(message.contains("ios/a got no answer"))
        #expect(fixture.sent("GET \(runsPath("ios/b", "queued"))").isEmpty)
        #expect(first.lastSuccessfulPoll == nil)

        fixture.manual.advance(by: .seconds(30))
        let sentBefore = fixture.sent.count
        let second = await client.poll()
        #expect(fixture.sent[sentBefore] == "GET \(runsPath("ios/a", "queued"))")
        #expect(second.installations.first?.state == .ok)
        #expect(second.jobs.map(\.job.id) == [200])
    }

    @Test func aFailedVisibleToRepositoryReadIsReportedAndAskedAgainAtTheNextPoll() async throws {
        let inherited = #"{"id":5,"name":"enterprise-macs","visibility":"all","default":false,"inherited":true,"allows_public_repositories":true}"#
        let fixture = try organization(["ios/app"], runnerGroup: "enterprise-macs", groups: defaultGroupJSON + "," + inherited)
        let visible = "/orgs/ios/actions/runner-groups?visible_to_repository=app&per_page=100"
        fixture.session.answer("GET", visible, status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        fixture.session.answer("GET", visible, status: 200, body: #"{"total_count":1,"runner_groups":[\#(inherited)]}"#)
        oneQueuedJob(fixture, repository: "ios/app", run: 7, job: 456)
        let client = try fixture.client()

        let first = await client.poll()
        #expect(first.installations.first?.unreadRepositories["ios/app"]?.contains("Resource not accessible by integration") == true)
        guard case .unmatched(.groupUnknown) = first.jobs.first?.match else {
            Issue.record("expected an unknown group, got \(String(describing: first.jobs.first?.match))")
            return
        }

        fixture.manual.advance(by: .seconds(30))
        let second = await client.poll()
        #expect(fixture.sent("GET \(visible)").count == 2)
        #expect(second.jobs.first?.match == .matched(routeIndex: 0, scope: .organization("ios")))
    }
}
