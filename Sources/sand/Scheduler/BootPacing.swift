import Foundation

struct BootDelay: Sendable, Equatable {
    let wasted: Int
    let until: ContinuousClock.Instant
}

struct Backoff: Sendable, Equatable {
    let failures: Int
    let until: ContinuousClock.Instant
    let lastError: String
}

enum BootPacing {
    static let delayStep: Duration = .seconds(60)
    static let longestDelay: Duration = .seconds(600)
    static let backoffStep: Duration = .seconds(10)
    static let longestBackoff: Duration = .seconds(300)
    static let jitterLimit = 0.1

    static func delay(afterWasted wasted: Int) -> Duration {
        doubling(delayStep, times: wasted, limit: longestDelay)
    }

    // The jitter only lengthens a backoff, so two types that failed together do not retry together.
    static func backoff(afterFailures failures: Int, jitter: Double) -> Duration {
        let base = doubling(backoffStep, times: failures, limit: longestBackoff)
        return base + base * min(max(jitter, 0), jitterLimit)
    }

    private static func doubling(_ step: Duration, times: Int, limit: Duration) -> Duration {
        guard times > 0 else {
            return .zero
        }
        var duration = step
        for _ in 1..<times where duration < limit {
            duration *= 2
        }
        return min(duration, limit)
    }
}
