import Foundation
import Synchronization
import Testing
@testable import sand

// Answers the nth request for one key at once but keeps the answer back until the test releases it, so the
// test can act while that request is in flight. The request is recorded when it arrives.
final class HoldingSession: URLSessionProtocol, Sendable {
    private enum State {
        case idle
        case waitingForArrival(CheckedContinuation<Void, Never>)
        case holding(CheckedContinuation<Void, Never>)
        case done
    }

    let inner: FakeGitHubSession
    private let key: String
    private let occurrence: Int
    private let seen = Mutex(0)
    private let state = Mutex(State.idle)

    init(_ inner: FakeGitHubSession, holding key: String, occurrence: Int = 1) {
        self.inner = inner
        self.key = key
        self.occurrence = occurrence
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let answer = try await inner.data(for: request)
        guard FakeGitHubSession.key(method: request.httpMethod ?? "GET", url: request.url!) == key else {
            return answer
        }
        let count = seen.withLock { value in
            value += 1
            return value
        }
        if count == occurrence {
            await withCheckedContinuation { release in
                state.withLock { state in
                    if case .waitingForArrival(let arrived) = state {
                        arrived.resume()
                    }
                    state = .holding(release)
                }
            }
        }
        return answer
    }

    func waitUntilHolding() async {
        await withCheckedContinuation { arrived in
            state.withLock { state in
                if case .holding = state {
                    arrived.resume()
                } else {
                    state = .waitingForArrival(arrived)
                }
            }
        }
    }

    func release() {
        state.withLock { state in
            if case .holding(let release) = state {
                state = .done
                release.resume()
            }
        }
    }
}

// Keeps requests for the parked keys in flight until the test releases each one, and records the order in
// which requests arrive.
final class ParkingSession: URLSessionProtocol, Sendable {
    let inner: FakeGitHubSession
    private let keys = Mutex<Set<String>>([])
    private let parked = Mutex<[String: CheckedContinuation<Void, Never>]>([:])
    private let arrived = Mutex<[String]>([])

    init(_ inner: FakeGitHubSession) {
        self.inner = inner
    }

    var arrivals: [String] {
        arrived.withLock { $0 }
    }

    func park(_ key: String) {
        keys.withLock { _ = $0.insert(key) }
    }

    func isParked(_ key: String) -> Bool {
        parked.withLock { $0[key] != nil }
    }

    func release(_ key: String) {
        keys.withLock { _ = $0.remove(key) }
        parked.withLock { $0.removeValue(forKey: key) }?.resume()
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let key = FakeGitHubSession.key(method: request.httpMethod ?? "GET", url: request.url!)
        arrived.withLock { $0.append(key) }
        if keys.withLock({ $0.contains(key) }) {
            await withCheckedContinuation { continuation in
                parked.withLock { $0[key] = continuation }
            }
        }
        return try await inner.data(for: request)
    }
}

func recheckPath(_ repository: String, job: Int) -> String {
    "/repos/\(repository)/actions/jobs/\(job)"
}

@Suite(.removesTemporaryFolders)
struct GitHubDemandRecheckTests {
    private func organizationWithQueuedJob(job: Int = 100, run: Int = 1) throws -> DemandFixture {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", [runJSON(run)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: run, [jobJSON(job, run: run)])
        return fixture
    }

    private func queuedJob(in snapshot: DemandSnapshot) throws -> QueuedJob {
        try #require(snapshot.jobs.first).job
    }

    @Test func aQueuedJobIsQueuedWithItsFreshFields() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 200, body: jobJSON(100, run: 1, labels: ["self-hosted", "macos-27", "xcode"]))

        let result = await client.recheck(job)

        guard case .queued(let fresh) = result else {
            Issue.record("expected queued, got \(result)")
            return
        }
        #expect(fresh.id == 100)
        #expect(fresh.repository == "ios/app")
        #expect(fresh.labels == ["self-hosted", "macos-27", "xcode"])
        let request = try #require(fixture.sent("GET \(recheckPath("ios/app", job: 100))").first)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ghs_secret1234")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func aJobInProgressIsNotQueuedAndLeavesTheNextSnapshot() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 200, body: jobJSON(100, run: 1, status: "in_progress", runner: "sand-1"))

        #expect(await client.recheck(job) == .notQueued(status: "in_progress", conclusion: nil))
        #expect(await client.poll().jobs.isEmpty)
    }

    @Test func aCompletedJobIsNotQueuedWithItsConclusion() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 200, body: jobJSON(100, run: 1, status: "completed", conclusion: "cancelled"))

        #expect(await client.recheck(job) == .notQueued(status: "completed", conclusion: "cancelled"))
    }

    @Test func aJobAnswered404IsGone() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 404, body: #"{"message":"Not Found"}"#)

        #expect(await client.recheck(job) == .gone)
    }

    @Test func aRedirectOrAServerErrorIsAFailureThatNeverBoots() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 301, headers: ["Location": "https://api.example.ghe.com/repositories/5/actions/jobs/100"])
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 502, body: "bad gateway")

        guard case .failed(let moved) = await client.recheck(job), case .failed(let failed) = await client.recheck(job) else {
            Issue.record("expected two failures")
            return
        }
        #expect(moved.contains("301"))
        #expect(failed.contains("502"))
        #expect(!moved.contains("ghs_secret") && !failed.contains("ghs_secret"))
    }

    @Test func aHeldInstallationIsHeldWithoutSendingARequest() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        let hold = Hold(until: fixture.manual.at(.seconds(60)), untilDate: fixture.manual.clock.date().addingTimeInterval(60), reason: .rateLimited)
        await fixture.holds.place(hold, for: fixture.pollingKey(1234))
        let sentBefore = fixture.sent.count

        #expect(await client.recheck(job) == .held(hold))
        #expect(fixture.sent.count == sentBefore)
    }

    @Test func aRateLimitAnswerIsRecordedAndHeld() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 429, body: #"{"message":"slow down"}"#)

        guard case .held(let hold) = await client.recheck(job) else {
            Issue.record("expected held")
            return
        }
        #expect(hold.until == fixture.manual.at(.seconds(60)))
        #expect(await fixture.holds.hold(for: fixture.pollingKey(1234)) == hold)
    }

    @Test func aJobOfARepositoryNoInstallationListsIsAFailure() async throws {
        let fixture = try organizationWithQueuedJob()
        let client = try fixture.client()
        let job = try queuedJob(in: await client.poll())
        let stranger = QueuedJob(
            id: 5, runId: 1, runAttempt: 1, repository: "else/where", name: "build", workflowName: nil, labels: ["self-hosted"],
            runnerGroupId: nil, runnerGroupName: nil, createdAt: job.createdAt, htmlUrl: nil
        )
        let sentBefore = fixture.sent.count

        guard case .failed(let message) = await client.recheck(stranger) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("else/where"))
        #expect(fixture.sent.count == sentBefore)
    }

    @Test func aRecheckDuringAPollGoesAfterTheRequestInFlightAndKeepsTheJobOutOfThatSnapshot() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", [runJSON(1)])
        fixture.answerJobs("ios/app", run: 1, [jobJSON(100, run: 1)])
        fixture.answerRuns("ios/app", "in_progress", [runJSON(2, status: "in_progress")])
        fixture.answerJobs("ios/app", run: 2, [jobJSON(200, run: 2, status: "in_progress", runner: "sand-1")])
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 200, body: jobJSON(100, run: 1, status: "in_progress", runner: "sand-2"))
        let session = HoldingSession(fixture.session, holding: "GET \(jobsPath("ios/app", run: 1))")
        let client = try fixture.client(session: session)
        let job = QueuedJob(
            id: 100, runId: 1, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "CI", labels: ["self-hosted", "macos-27"],
            runnerGroupId: 0, runnerGroupName: "", createdAt: Date(timeIntervalSince1970: 1_799_996_400), htmlUrl: nil
        )

        async let polled = client.poll()
        await session.waitUntilHolding()
        async let rechecked = client.recheck(job)
        while await client.waitingRequests == 0 {
            await Task.yield()
        }
        session.release()
        let (snapshot, result) = await (polled, rechecked)

        #expect(result == .notQueued(status: "in_progress", conclusion: nil))
        #expect(Array(fixture.sent.suffix(3)) == [
            "GET \(jobsPath("ios/app", run: 1))",
            "GET \(recheckPath("ios/app", job: 100))",
            "GET \(jobsPath("ios/app", run: 2))",
        ])
        #expect(snapshot.jobs.isEmpty)
        #expect(snapshot.installations.first?.requests.sent == 6)

        fixture.manual.advance(by: .seconds(300))
        let later = await client.poll()
        #expect(later.jobs.map(\.job.id) == [100])
    }

    @Test func rechecksWaitingBehindARequestInFlightGoAheadOfThePollsNextRequest() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued", [runJSON(1)])
        fixture.answerJobs("ios/app", run: 1, [jobJSON(100, run: 1), jobJSON(101, run: 1)])
        fixture.answerRuns("ios/app", "in_progress", [runJSON(2, status: "in_progress")])
        fixture.answerJobs("ios/app", run: 2, [jobJSON(200, run: 2, status: "in_progress", runner: "sand-1")])
        fixture.session.answer("GET", recheckPath("ios/app", job: 100), status: 200, body: jobJSON(100, run: 1))
        fixture.session.answer("GET", recheckPath("ios/app", job: 101), status: 200, body: jobJSON(101, run: 1))
        let session = ParkingSession(fixture.session)
        let pollsJobs = "GET \(jobsPath("ios/app", run: 1))"
        let firstRecheck = "GET \(recheckPath("ios/app", job: 100))"
        session.park(pollsJobs)
        session.park(firstRecheck)
        let client = try fixture.client(session: session)
        func job(_ id: Int) -> QueuedJob {
            QueuedJob(
                id: id, runId: 1, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "CI", labels: ["self-hosted", "macos-27"],
                runnerGroupId: 0, runnerGroupName: "", createdAt: Date(timeIntervalSince1970: 1_799_996_400), htmlUrl: nil
            )
        }

        async let polled = client.poll()
        while !session.isParked(pollsJobs) {
            await Task.yield()
        }
        async let first = client.recheck(job(100))
        while await client.waitingRequests < 1 {
            await Task.yield()
        }
        session.release(pollsJobs)
        while await client.waitingRequests < 1 || !session.isParked(firstRecheck) {
            await Task.yield()
        }
        async let second = client.recheck(job(101))
        while await client.waitingRequests < 2 {
            await Task.yield()
        }
        session.release(firstRecheck)
        let (_, firstResult, secondResult) = await (polled, first, second)

        #expect(firstResult == .queued(job(100)))
        #expect(secondResult == .queued(job(101)))
        #expect(Array(session.arrivals.suffix(4)) == [
            pollsJobs,
            firstRecheck,
            "GET \(recheckPath("ios/app", job: 101))",
            "GET \(jobsPath("ios/app", run: 2))",
        ])
    }

    @Test func clientsShareOneClientPerAPIURLAndAppAndTakeTheFirstEntrysKey() async throws {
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
          - name: dotcom
            appId: 7
            privateKeyPath: /tmp/dotcom.pem
            organizations: [mine]
          - name: tools
            serverUrl: https://example.ghe.com/
            appId: 42
            privateKeyPath: /tmp/tools.pem
            repositories: [tools/cli]
          - name: other-app
            serverUrl: https://example.ghe.com
            appId: 43
            privateKeyPath: /tmp/other.pem
            organizations: [ios]
        """)
        let keys = Mutex<[String]>([])

        let clients = try GitHubDemandClient.clients(
            config: fixture.config,
            session: fixture.session,
            auth: { credential in
                guard case .server(let server) = credential else {
                    Issue.record("expected a github entry's credential, got \(credential)")
                    return MockAuth()
                }
                keys.withLock { $0.append(server.privateKeyPath ?? "") }
                return MockAuth()
            },
            guest: { $0.guestOverride },
            credentials: fixture.credentials,
            holds: fixture.holds,
            clock: fixture.manual.clock
        )

        #expect(clients.map(\.server) == ["work, tools", "dotcom", "other-app"])
        #expect(clients.map(\.host.apiURL) == ["https://api.example.ghe.com", "https://api.github.com", "https://api.example.ghe.com"])
        #expect(clients[0].repositoryTargets == ["tools/cli"])
        #expect(keys.withLock { $0 } == ["/tmp/work.pem", "/tmp/dotcom.pem", "/tmp/other.pem"])
        let sources: [any JobDemandSource] = clients
        #expect(sources.map(\.server) == clients.map(\.server))
        #expect(fixture.session.requests.isEmpty)
    }

    @Test func clientsPassOnAKeyThatCannotBeRead() throws {
        let fixture = try DemandFixture(demandConfig())
        struct Unreadable: Error {}

        #expect(throws: Unreadable.self) {
            try GitHubDemandClient.clients(
                config: fixture.config,
                session: fixture.session,
                auth: { _ in throw Unreadable() },
                guest: { $0.guestOverride },
                credentials: fixture.credentials,
                holds: fixture.holds,
                clock: fixture.manual.clock
            )
        }
    }
}
