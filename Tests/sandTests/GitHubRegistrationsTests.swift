import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubRegistrationsTests {
    private static let apiURL = "https://api.example.ghe.com"
    private static let runners = "/orgs/ios/actions/runners"
    private static let name = "macos-27-0a1b2"

    private func setUp() throws -> (DemandFixture, GitHubRegistrations) {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        let registrations = GitHubRegistrations(
            apps: [RegistrationApp(host: try GitHubHost(serverUrl: "https://example.ghe.com"), auth: MockAuth())],
            session: fixture.session,
            credentials: fixture.credentials,
            holds: fixture.holds
        )
        return (fixture, registrations)
    }

    private func recorded(_ id: Int?, scope: RunnerScope = .organization("ios")) -> RecordedRegistration {
        RecordedRegistration(apiURL: Self.apiURL, app: .appId(1), scope: scope, runnerName: Self.name, runnerId: id)
    }

    private func registrationKey(_ installation: Int = 1234) -> HoldKey {
        HoldKey(apiURL: Self.apiURL, app: .appId(1), installation: installation, counter: .registration)
    }

    private func register(_ registrations: GitHubRegistrations) async -> RegistrationAnswer {
        await registrations.register(apiURL: Self.apiURL, app: .appId(1), scope: .organization("ios"), name: Self.name, labels: ["self-hosted", "macos-27"], runnerGroup: nil)
    }

    private func answerGroups(_ fixture: DemandFixture) {
        fixture.session.answer("GET", "/orgs/ios/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
    }

    @Test func aDeleteAnswered204IsDeletedAndBypassesTheURLCache() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 204)

        #expect(await registrations.delete(recorded(23)) == .deleted)

        let request = try #require(fixture.sent("DELETE \(Self.runners)/23").first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ghs_secret1234")
        #expect(fixture.session.requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
    }

    @Test func a404IsNotFoundAndTheRunnerGetTellsGoneFromExisting() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "\(Self.runners)/23", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "\(Self.runners)/23", status: 200, body: #"{"id":23,"name":"macos-27-0a1b2"}"#)

        #expect(await registrations.delete(recorded(23)) == .notFound)
        #expect(await registrations.check(recorded(23)) == .gone)
        #expect(await registrations.check(recorded(23)) == .exists)
    }

    @Test func a422IsBusyWithItsMessage() async throws {
        let (fixture, registrations) = try setUp()
        let message = "Runner macos-27-0a1b2 is currently running a job and cannot be deleted."
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 422, body: #"{"message":"\#(message)"}"#)

        #expect(await registrations.delete(recorded(23)) == .busy(message))
    }

    @Test func aServerErrorOrNoAnswerIsAFailureThatShowsNoToken() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 500, body: #"{"message":"Server Error"}"#)

        let answers = [await registrations.delete(recorded(23)), await registrations.delete(recorded(24))]

        for answer in answers {
            guard case .failed(let message) = answer else {
                Issue.record("expected a failure, got \(answer)")
                continue
            }
            #expect(!message.contains("ghs_secret") && !message.contains("jwt") && !message.contains("Bearer"))
        }
        #expect(answers.first == .failed("the delete of runner 23 answered 500 Server Error"))
        #expect(await fixture.holds.hold(for: registrationKey()) == nil)
    }

    @Test func aNameLookupKeepsOnlyTheExactMatchAndOnlyThatIsDeleted() async throws {
        let (fixture, registrations) = try setUp()
        let lookup = "\(Self.runners)?name=\(Self.name)"
        fixture.session.answer("GET", lookup, status: 200, body: #"{"total_count":2,"runners":[{"id":7,"name":"macos-27-0a1b2"},{"id":8,"name":"macos-27-0a1b2-old"}]}"#)
        fixture.session.answer("GET", lookup, status: 200, body: #"{"total_count":1,"runners":[{"id":8,"name":"MACOS-27-0a1b2"}]}"#)
        fixture.session.answer("DELETE", "\(Self.runners)/7", status: 204)

        let found = await registrations.find(recorded(nil))
        #expect(found == .found([7]))
        guard case .found(let ids) = found else {
            return
        }
        for id in ids {
            #expect(await registrations.delete(recorded(id)) == .deleted)
        }
        #expect(fixture.sent.filter { $0.hasPrefix("DELETE") } == ["DELETE \(Self.runners)/7"])
        #expect(await registrations.find(recorded(nil)) == NameLookup.none)
    }

    @Test func aRepositoryScopeUsesTheRepositoryPaths() async throws {
        let (fixture, registrations) = try setUp()
        fixture.answerInstallation(77, for: "ios/tool")
        fixture.answerToken(77)
        fixture.session.answer("DELETE", "/repos/ios/tool/actions/runners/23", status: 204)

        #expect(await registrations.delete(recorded(23, scope: .repository("ios/tool"))) == .deleted)
        #expect(fixture.sent == ["GET /repos/ios/tool/installation", "POST /app/installations/77/access_tokens", "DELETE /repos/ios/tool/actions/runners/23"])
    }

    @Test func anActiveRegistrationHoldSendsNothing() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 204)
        #expect(await registrations.delete(recorded(23)) == .deleted)
        let hold = Hold(until: fixture.manual.at(.seconds(120)), untilDate: fixture.manual.startDate.addingTimeInterval(120), reason: .rateLimited)
        await fixture.holds.place(hold, for: registrationKey())
        let sentBefore = fixture.sent.count

        #expect(await registrations.delete(recorded(23)) == .held(hold))
        #expect(await registrations.check(recorded(23)) == .held(hold))
        #expect(await registrations.find(recorded(nil)) == .held(hold))
        #expect(await register(registrations) == .heldBeforeSending(hold))
        #expect(fixture.sent.count == sentBefore)
    }

    @Test func aPermission403PlacesATenMinuteRegistrationHold() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 403, body: #"{"message":"Resource not accessible by integration"}"#)
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 204)

        let answer = await registrations.delete(recorded(23))

        let hold = try #require(await fixture.holds.hold(for: registrationKey()))
        #expect(answer == .held(hold))
        #expect(hold.reason == .missingPermission("Resource not accessible by integration"))
        #expect(hold.until == fixture.manual.at(.seconds(600)))
        #expect(await fixture.holds.hold(for: fixture.pollingKey(1234)) == nil)

        fixture.manual.advance(by: .seconds(599))
        #expect(await registrations.delete(recorded(23)) == .held(hold))
        #expect(fixture.sent("DELETE \(Self.runners)/23").count == 1)
        fixture.manual.advance(by: .seconds(1))
        #expect(await registrations.delete(recorded(23)) == .deleted)
    }

    @Test func aRateLimitAnswerIsRecordedAndHeld() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 429)

        let answer = await registrations.delete(recorded(23))

        let hold = try #require(await fixture.holds.hold(for: registrationKey()))
        #expect(answer == .held(hold))
        #expect(hold == Hold(until: fixture.manual.at(.seconds(60)), untilDate: fixture.manual.startDate.addingTimeInterval(60), reason: .rateLimited))
    }

    @Test func aRateLimitAnswerToTheRegistrationIsHeldAfterSending() async throws {
        let (fixture, registrations) = try setUp()
        answerGroups(fixture)
        fixture.session.answer("POST", "\(Self.runners)/generate-jitconfig", status: 429)

        let answer = await register(registrations)

        let hold = try #require(await fixture.holds.hold(for: registrationKey()))
        #expect(answer == .held(hold))
        #expect(fixture.sent("POST \(Self.runners)/generate-jitconfig").count == 1)
    }

    @Test func registerDecodesTheRunnerAndAConflictIsANameTaken() async throws {
        let (fixture, registrations) = try setUp()
        answerGroups(fixture)
        let jit = "POST \(Self.runners)/generate-jitconfig"
        fixture.session.answer("POST", "\(Self.runners)/generate-jitconfig", status: 201, body: #"{"runner":{"id":23,"name":"macos-27-0a1b2"},"encoded_jit_config":"c2VjcmV0"}"#)
        fixture.session.answer("POST", "\(Self.runners)/generate-jitconfig", status: 409, body: #"{"message":"Conflict"}"#)
        fixture.session.answer("POST", "\(Self.runners)/generate-jitconfig", status: 500, body: #"{"message":"Server Error"}"#)

        #expect(await register(registrations) == .registered(JITRunner(id: 23, name: Self.name, encodedConfig: "c2VjcmV0")))
        #expect(await register(registrations) == .nameTaken)
        let failed = await register(registrations)
        guard case .failed(let message) = failed else {
            Issue.record("expected a failure, got \(failed)")
            return
        }
        #expect(message.contains("500"))
        #expect(!message.contains("ghs_secret") && !message.contains("c2VjcmV0"))
        #expect(fixture.sent(jit).count == 3)
    }

    @Test func theLookupAndMintCountOnAppAndTheGroupListingOnPolling() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.session.answer("GET", "/orgs/ios/installation", status: 429)
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.session.answer("GET", "/orgs/ios/actions/runner-groups?per_page=100&page=1", status: 429)
        let registrations = GitHubRegistrations(
            apps: [RegistrationApp(host: try GitHubHost(serverUrl: "https://example.ghe.com"), auth: MockAuth())],
            session: fixture.session,
            credentials: fixture.credentials,
            holds: fixture.holds
        )
        let appKey = HoldKey(apiURL: Self.apiURL, app: .appId(1), installation: nil, counter: .app)

        let lookupHeld = await register(registrations)
        let appHold = try #require(await fixture.holds.hold(for: appKey))
        #expect(lookupHeld == .heldBeforeSending(appHold))

        fixture.manual.advance(by: .seconds(60))
        let groupsHeld = await register(registrations)
        let pollingHold = try #require(await fixture.holds.hold(for: fixture.pollingKey(1234)))
        #expect(groupsHeld == .heldBeforeSending(pollingHold))
        #expect(fixture.sent("POST \(Self.runners)/generate-jitconfig").isEmpty)
    }

    @Test func anAppTheConfigDoesNotNameFailsWithoutARequest() async throws {
        let (fixture, registrations) = try setUp()
        let other = RecordedRegistration(apiURL: "https://api.github.com", app: .appId(9), scope: .organization("ios"), runnerName: Self.name, runnerId: 23)

        #expect(await registrations.delete(other) == .failed("this config names no App 9 on https://api.github.com"))
        #expect(await registrations.delete(recorded(nil)) == .failed("runner \(Self.name) has no recorded id"))
        #expect(fixture.session.requests.isEmpty)
    }

    @Test func aRecordedRegistrationRoundTripsThroughJSON() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for registration in [recorded(23, scope: .repository("ios/tool")), recorded(nil)] {
            let data = try encoder.encode(registration)
            #expect(try JSONDecoder().decode(RecordedRegistration.self, from: data) == registration)
        }
        let json = String(decoding: try encoder.encode(recorded(23, scope: .repository("ios/tool"))), as: UTF8.self)
        #expect(json.contains(#""scope":{"repository":"ios\/tool"}"#))
        #expect(String(decoding: try encoder.encode(RunnerScope.organization("ios")), as: UTF8.self) == #"{"organization":"ios"}"#)
    }
}
