import Foundation

// Holds and refresh times run on ContinuousClock, so a jump of the Mac's wall clock neither
// lengthens a hold nor ends one early; Date is only for display.
struct DemandClock: Sendable {
    var instant: @Sendable () -> ContinuousClock.Instant
    var date: @Sendable () -> Date

    static let system = DemandClock(instant: { .now }, date: { Date() })
}

struct RateLimit: Sendable, Equatable {
    let limit: Int
    let remaining: Int
    let used: Int?
    let resource: String?
    let resetHeader: Int
    let resetAt: ContinuousClock.Instant
    let resetDate: Date

    // x-ratelimit-reset is epoch seconds on GitHub's clock, so it is measured against the response's
    // own date header when there is one, and against the Mac's wall clock only when there is not.
    init?(headers: [String: String], clock: DemandClock) {
        guard let limit = headers["x-ratelimit-limit"].flatMap(Self.integer),
              let remaining = headers["x-ratelimit-remaining"].flatMap(Self.integer),
              let reset = headers["x-ratelimit-reset"].flatMap(Self.integer) else {
            return nil
        }
        let now = clock.date()
        let reference = headers["date"].flatMap(Self.httpDate) ?? now
        let seconds = min(max(Double(reset) - reference.timeIntervalSince1970, 0), GitHubResponseClassifier.longestRateLimitHold.seconds)
        self.limit = limit
        self.remaining = remaining
        self.used = headers["x-ratelimit-used"].flatMap(Self.integer)
        self.resource = headers["x-ratelimit-resource"]
        self.resetHeader = reset
        self.resetAt = clock.instant() + .seconds(seconds)
        self.resetDate = now.addingTimeInterval(seconds)
    }

    static func integer(_ value: String) -> Int? {
        Int(value.trimmingCharacters(in: .whitespaces))
    }

    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

enum HoldReason: Sendable, Equatable {
    case rateLimited
    case missingPermission(String)
}

struct Hold: Sendable, Equatable {
    let until: ContinuousClock.Instant
    let untilDate: Date
    let reason: HoldReason
}

enum GitHubResponseClass: Sendable, Equatable {
    case success
    case notModified
    case redirected(status: Int)
    case hold(Hold)
    case missingPermission(message: String)
    case notFound
    case other(status: Int?, message: String)
}

// GitHub answers both an exceeded rate limit and a missing permission with 403, so the rate limit
// signals it documents (retry-after, then x-ratelimit-remaining: 0, then a minimum wait) are checked first.
enum GitHubResponseClassifier {
    static let minimumHold: Duration = .seconds(60)
    static let longestRateLimitHold: Duration = .seconds(3_600)
    static let longestMinimumHold: Duration = .seconds(960)
    static let permissionRetry: Duration = .seconds(600)

    static func classify(_ response: GitHubResponse, clock: DemandClock, earlierRateLimitHolds: Int) -> GitHubResponseClass {
        let status = response.status
        switch status {
        case 200...299:
            return .success
        case 304:
            return .notModified
        case 300...399:
            return .redirected(status: status)
        case 403, 429:
            let minimum = minimumHold(earlierRateLimitHolds: earlierRateLimitHolds)
            if let retryAfter = response.header("retry-after").flatMap(RateLimit.integer), retryAfter >= 0 {
                return .hold(rateLimitHold(for: max(.seconds(retryAfter), minimum), clock: clock))
            }
            if response.header("x-ratelimit-remaining").flatMap(RateLimit.integer) == 0 {
                if let rateLimit = RateLimit(headers: response.headers, clock: clock), rateLimit.resetAt > clock.instant() {
                    return .hold(Hold(until: rateLimit.resetAt, untilDate: rateLimit.resetDate, reason: .rateLimited))
                }
                return .hold(rateLimitHold(for: minimum, clock: clock))
            }
            let message = response.message
            if status == 429 || message.lowercased().contains("secondary rate limit") {
                return .hold(rateLimitHold(for: minimum, clock: clock))
            }
            return .missingPermission(message: message)
        case 404:
            return .notFound
        default:
            return .other(status: status, message: response.message)
        }
    }

    // GitHub asks for exponentially longer waits when a secondary limit repeats.
    static func minimumHold(earlierRateLimitHolds: Int) -> Duration {
        let doublings = min(max(earlierRateLimitHolds, 0), 4)
        return min(minimumHold * (1 << doublings), longestMinimumHold)
    }

    private static func rateLimitHold(for length: Duration, clock: DemandClock) -> Hold {
        let length = min(length, longestRateLimitHold)
        return Hold(until: clock.instant() + length, untilDate: clock.date().addingTimeInterval(length.seconds), reason: .rateLimited)
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
