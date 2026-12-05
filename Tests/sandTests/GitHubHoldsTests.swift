import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubHoldsTests {
    static let now = 1_800_000_000
    static let apiURL = "https://api.github.com"

    private func key(_ counter: GitHubCounter, installation: Int? = 1) -> HoldKey {
        HoldKey(apiURL: Self.apiURL, app: .appId(42), installation: installation, counter: counter)
    }

    private func numbers(remaining: Int, resetIn seconds: Int) -> [String: String] {
        ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(remaining)", "x-ratelimit-reset": "\(Self.now + seconds)"]
    }

    private func record(_ status: Int, headers: [String: String] = [:], message: String? = nil, for key: HoldKey, in holds: GitHubHolds, clock: ManualDemandClock) async -> GitHubResponseClass {
        let body = message.map { #"{"message":"\#($0)"}"# } ?? ""
        let response = GitHubResponse(status: status, headers: headers, body: Data(body.utf8))
        let earlier = await holds.earlierRateLimitHolds(for: key)
        let responseClass = GitHubResponseClassifier.classify(response, clock: clock.clock, earlierRateLimitHolds: earlier)
        await holds.record(response, as: responseClass, for: key)
        return responseClass
    }

    private func permissionHold(_ clock: ManualDemandClock) -> Hold {
        Hold(
            until: clock.clock.instant() + GitHubResponseClassifier.permissionRetry,
            untilDate: clock.clock.date().addingTimeInterval(GitHubResponseClassifier.permissionRetry.seconds),
            reason: .missingPermission("Resource not accessible by integration")
        )
    }

    @Test func aPermissionHoldStaysOnItsOwnKey() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        let hold = permissionHold(clock)
        await holds.place(hold, for: key(.polling))
        #expect(await holds.hold(for: key(.polling)) == hold)
        #expect(await holds.hold(for: key(.registration)) == nil)
        #expect(await holds.hold(for: key(.polling, installation: 2)) == nil)
        #expect(await holds.hold(for: key(.app, installation: nil)) == nil)
    }

    @Test func aHoldEndsWhenItsTimePasses() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        await holds.place(permissionHold(clock), for: key(.polling))
        clock.advance(by: .seconds(599))
        #expect(await holds.hold(for: key(.polling)) != nil)
        clock.advance(by: .seconds(1))
        #expect(await holds.hold(for: key(.polling)) == nil)
    }

    @Test func aShorterHoldDoesNotEndALongerOne() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        _ = await record(403, headers: numbers(remaining: 0, resetIn: 1_800), for: key(.polling), in: holds, clock: clock)
        await holds.place(permissionHold(clock), for: key(.polling))
        #expect(await holds.hold(for: key(.polling))?.until == clock.at(.seconds(1_800)))
        #expect(await holds.hold(for: key(.polling))?.reason == .rateLimited)
    }

    @Test func aPollingRateLimitAlsoHoldsRegistrationUntilItsOwnNumbersDiffer() async throws {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        _ = await record(403, headers: numbers(remaining: 0, resetIn: 1_800), for: key(.polling), in: holds, clock: clock)
        let shared = try #require(await holds.hold(for: key(.polling)))
        #expect(await holds.hold(for: key(.registration)) == shared)
        #expect(await holds.hold(for: key(.registration, installation: 2)) == nil)

        _ = await record(201, headers: numbers(remaining: 4_000, resetIn: 1_800), for: key(.registration), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.registration)) == shared)

        _ = await record(201, headers: numbers(remaining: 0, resetIn: 900), for: key(.registration, installation: 2), in: holds, clock: clock)
        _ = await record(201, headers: numbers(remaining: 4_998, resetIn: 3_000), for: key(.registration), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.registration)) == nil)
        #expect(await holds.hold(for: key(.polling)) == shared)
    }

    @Test func aSecondaryLimitWithoutNumbersStillHoldsRegistration() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        _ = await record(201, headers: numbers(remaining: 4_998, resetIn: 3_000), for: key(.registration), in: holds, clock: clock)
        _ = await record(403, message: "You have exceeded a secondary rate limit", for: key(.polling), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.registration))?.until == clock.at(.seconds(60)))
    }

    @Test func aNotModifiedAnswerUpdatesTheNumbersOnlyWhenItCarriesThem() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        _ = await record(200, headers: numbers(remaining: 4_000, resetIn: 600), for: key(.polling), in: holds, clock: clock)
        _ = await record(304, headers: numbers(remaining: 3_990, resetIn: 600), for: key(.polling), in: holds, clock: clock)
        #expect(await holds.rateLimit(for: key(.polling))?.remaining == 3_990)

        _ = await record(304, for: key(.polling), in: holds, clock: clock)
        #expect(await holds.rateLimit(for: key(.polling))?.remaining == 3_990)

        _ = await record(304, headers: numbers(remaining: 3_995, resetIn: 600), for: key(.polling), in: holds, clock: clock)
        #expect(await holds.rateLimit(for: key(.polling))?.remaining == 3_990)

        _ = await record(304, headers: numbers(remaining: 4_999, resetIn: 4_200), for: key(.polling), in: holds, clock: clock)
        #expect(await holds.rateLimit(for: key(.polling))?.remaining == 4_999)
        #expect(await holds.rateLimit(for: key(.polling))?.resetHeader == Self.now + 4_200)
    }

    @Test func aSuccessWithNothingLeftHoldsUntilTheResetAtMostOneHour() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        #expect(await record(200, headers: numbers(remaining: 0, resetIn: 1_200), for: key(.polling), in: holds, clock: clock) == .success)
        #expect(await holds.hold(for: key(.polling))?.until == clock.at(.seconds(1_200)))
        #expect(await holds.hold(for: key(.polling))?.reason == .rateLimited)

        _ = await record(200, headers: numbers(remaining: 0, resetIn: 10_800), for: key(.polling, installation: 2), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.polling, installation: 2))?.until == clock.at(.seconds(3_600)))

        _ = await record(200, headers: numbers(remaining: 0, resetIn: -5), for: key(.polling, installation: 3), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.polling, installation: 3)) == nil)
    }

    @Test func aSuccessResetsTheDoubling() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        _ = await record(429, for: key(.polling), in: holds, clock: clock)
        clock.advance(by: .seconds(60))
        _ = await record(429, for: key(.polling), in: holds, clock: clock)
        #expect(await holds.earlierRateLimitHolds(for: key(.polling)) == 2)
        #expect(await holds.hold(for: key(.polling))?.until == clock.at(.seconds(60 + 120)))
        #expect(await holds.earlierRateLimitHolds(for: key(.app, installation: nil)) == 0)

        clock.advance(by: .seconds(120))
        _ = await record(200, for: key(.polling), in: holds, clock: clock)
        #expect(await holds.earlierRateLimitHolds(for: key(.polling)) == 0)
        _ = await record(429, for: key(.polling), in: holds, clock: clock)
        #expect(await holds.hold(for: key(.polling))?.until == clock.at(.seconds(180 + 60)))

        clock.advance(by: .seconds(60))
        _ = await record(304, for: key(.polling), in: holds, clock: clock)
        #expect(await holds.earlierRateLimitHolds(for: key(.polling)) == 0)
    }

    @Test func aPermissionAnswerIsNotHeldByRecordAlone() async {
        let clock = ManualDemandClock()
        let holds = GitHubHolds(clock: clock.clock)
        let responseClass = await record(403, message: "Resource not accessible by integration", for: key(.polling), in: holds, clock: clock)
        #expect(responseClass == .missingPermission(message: "Resource not accessible by integration"))
        #expect(await holds.hold(for: key(.polling)) == nil)
        #expect(await holds.earlierRateLimitHolds(for: key(.polling)) == 0)
    }
}
