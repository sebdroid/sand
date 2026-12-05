import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubResponseClassifierTests {
    static let now = 1_800_000_000

    private func classify(_ status: Int, headers: [String: String] = [:], message: String? = nil, clock: ManualDemandClock, earlierHolds: Int = 0) -> GitHubResponseClass {
        let body = message.map { #"{"message":"\#($0)"}"# } ?? ""
        let response = GitHubResponse(status: status, headers: headers, body: Data(body.utf8))
        return GitHubResponseClassifier.classify(response, clock: clock.clock, earlierRateLimitHolds: earlierHolds)
    }

    private func holdUntil(_ result: GitHubResponseClass) -> ContinuousClock.Instant? {
        guard case let .hold(hold) = result, hold.reason == .rateLimited else {
            return nil
        }
        return hold.until
    }

    @Test func retryAfterComesBeforeTheReset() {
        let clock = ManualDemandClock()
        let reset = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "\(Self.now + 1_800)"]
        #expect(holdUntil(classify(403, headers: reset.merging(["Retry-After": "120"]) { $1 }, clock: clock)) == clock.at(.seconds(120)))
        #expect(holdUntil(classify(429, headers: ["retry-after": "999999"], clock: clock)) == clock.at(.seconds(3_600)))
        #expect(holdUntil(classify(403, headers: reset.merging(["retry-after": "soon"]) { $1 }, clock: clock)) == clock.at(.seconds(1_800)))
        #expect(holdUntil(classify(429, headers: ["retry-after": "10"], clock: clock)) == clock.at(.seconds(60)))
    }

    @Test func anExhaustedQuotaHoldsUntilTheResetAtMostOneHour() {
        let clock = ManualDemandClock()
        let in30Minutes = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "\(Self.now + 1_800)"]
        let in3Hours = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "\(Self.now + 10_800)"]
        let passed = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "\(Self.now - 5)"]
        #expect(holdUntil(classify(403, headers: in30Minutes, clock: clock)) == clock.at(.seconds(1_800)))
        #expect(holdUntil(classify(403, headers: in3Hours, clock: clock)) == clock.at(.seconds(3_600)))
        #expect(holdUntil(classify(429, headers: passed, clock: clock)) == clock.at(.seconds(60)))
        #expect(holdUntil(classify(403, headers: ["x-ratelimit-remaining": "0"], clock: clock)) == clock.at(.seconds(60)))
    }

    @Test func theResetIsMeasuredOnGitHubsClock() throws {
        let clock = ManualDemandClock()
        let headers = [
            "x-ratelimit-limit": "5000",
            "x-ratelimit-remaining": "0",
            "x-ratelimit-reset": "\(Self.now + 1_800)",
            "date": "Fri, 15 Jan 2027 07:58:20 GMT",
        ]
        let result = classify(403, headers: headers, clock: clock)
        #expect(holdUntil(result) == clock.at(.seconds(1_900)))
        guard case let .hold(hold) = result else {
            Issue.record("expected a hold")
            return
        }
        #expect(hold.untilDate == Date(timeIntervalSince1970: TimeInterval(Self.now + 1_900)))
    }

    @Test func aHoldIgnoresAJumpOfTheWallClock() throws {
        let clock = ManualDemandClock()
        let until = try #require(holdUntil(classify(429, clock: clock)))
        clock.moveWallClock(by: -3_600)
        clock.advance(by: .seconds(59))
        #expect(clock.clock.instant() < until)
        clock.advance(by: .seconds(1))
        #expect(clock.clock.instant() >= until)
    }

    @Test func theMinimumHoldDoublesUpTo16Minutes() {
        let clock = ManualDemandClock()
        #expect(holdUntil(classify(429, clock: clock)) == clock.at(.seconds(60)))
        #expect(holdUntil(classify(429, clock: clock, earlierHolds: 2)) == clock.at(.seconds(240)))
        #expect(holdUntil(classify(429, clock: clock, earlierHolds: 4)) == clock.at(.seconds(960)))
        #expect(holdUntil(classify(429, clock: clock, earlierHolds: 40)) == clock.at(.seconds(960)))
        #expect(holdUntil(classify(403, headers: ["retry-after": "30"], clock: clock, earlierHolds: 1)) == clock.at(.seconds(120)))
    }

    @Test func a403IsASecondaryLimitOrAMissingPermission() {
        let clock = ManualDemandClock()
        #expect(holdUntil(classify(403, message: "You have exceeded a secondary rate limit. Please wait a few minutes before you try again.", clock: clock)) == clock.at(.seconds(60)))
        #expect(classify(403, message: "Resource not accessible by integration", clock: clock) == .missingPermission(message: "Resource not accessible by integration"))
    }

    @Test func otherStatuses() {
        let clock = ManualDemandClock()
        #expect(classify(200, clock: clock) == .success)
        #expect(classify(201, clock: clock) == .success)
        #expect(classify(304, clock: clock) == .notModified)
        #expect(classify(301, clock: clock) == .redirected(status: 301))
        #expect(classify(404, message: "Not Found", clock: clock) == .notFound)
        #expect(classify(422, message: "Validation Failed", clock: clock) == .other(status: 422, message: "Validation Failed"))
        #expect(classify(502, clock: clock) == .other(status: 502, message: ""))
        #expect(classify(401, message: "Bad credentials", clock: clock) == .other(status: 401, message: "Bad credentials"))
    }

    @Test func rateLimitReadsItsHeaders() throws {
        let clock = ManualDemandClock()
        let headers = [
            "x-ratelimit-limit": "5000",
            "x-ratelimit-remaining": "4987",
            "x-ratelimit-used": "13",
            "x-ratelimit-resource": "core",
            "x-ratelimit-reset": "\(Self.now + 600)",
        ]
        let rateLimit = try #require(RateLimit(headers: headers, clock: clock.clock))
        #expect(rateLimit.limit == 5_000)
        #expect(rateLimit.remaining == 4_987)
        #expect(rateLimit.used == 13)
        #expect(rateLimit.resource == "core")
        #expect(rateLimit.resetHeader == Self.now + 600)
        #expect(rateLimit.resetAt == clock.at(.seconds(600)))
        #expect(rateLimit.resetDate == Date(timeIntervalSince1970: TimeInterval(Self.now + 600)))
        #expect(RateLimit(headers: ["x-ratelimit-remaining": "0"], clock: clock.clock) == nil)
    }
}
