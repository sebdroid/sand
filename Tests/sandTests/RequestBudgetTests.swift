import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RequestBudgetTests {
    private let manual = ManualDemandClock()

    private func numbers(remaining: Int, resetIn seconds: Int) throws -> RateLimit {
        try #require(RateLimit(headers: [
            "x-ratelimit-limit": "5000",
            "x-ratelimit-remaining": "\(remaining)",
            "x-ratelimit-reset": "\(1_800_000_000 + seconds)",
        ], clock: manual.clock))
    }

    @Test func theCapSpreadsHalfTheRemainingQuotaOverThePollsLeft() throws {
        let now = manual.at(.zero)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 4_000, resetIn: 600), now: now, pollInterval: .seconds(30)) == 100)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 400, resetIn: 600), now: now, pollInterval: .seconds(30)) == 10)
        #expect(RequestBudget.cap(rateLimit: nil, now: now, pollInterval: .seconds(30)) == 100)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 1, resetIn: 600), now: now, pollInterval: .seconds(30)) == 0)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 1, resetIn: 600), now: manual.at(.seconds(610)), pollInterval: .seconds(30)) == 100)
    }

    @Test func pollsLeftOverridesTheWindow() throws {
        let now = manual.at(.zero)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 100, resetIn: 600), now: now, pollInterval: .seconds(30), pollsLeft: 1) == 50)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 400, resetIn: 600), now: now, pollInterval: .seconds(30), pollsLeft: 1) == 100)
        #expect(RequestBudget.cap(rateLimit: try numbers(remaining: 400, resetIn: 45), now: now, pollInterval: .seconds(30)) == 100)
    }

    @Test func theOrderRotatesAtTheCursor() {
        let repositories = ["ios/c", "ios/a", "iOS/B"]
        #expect(RequestBudget.order(repositories, startingAt: nil) == ["ios/a", "iOS/B", "ios/c"])
        #expect(RequestBudget.order(repositories, startingAt: "ios/b") == ["iOS/B", "ios/c", "ios/a"])
        #expect(RequestBudget.order(repositories, startingAt: "ios/bb") == ["ios/c", "ios/a", "iOS/B"])
        #expect(RequestBudget.order(repositories, startingAt: "ios/z") == ["ios/a", "iOS/B", "ios/c"])
    }
}
