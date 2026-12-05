import Foundation

enum RequestBudget {
    static let fixedCap = 100

    // Half the quota left in the window, spread over the polls until it resets. Numbers whose reset has
    // passed count as none, so a stored remaining of 1 cannot give a cap of 0 that never fetches fresh ones.
    static func cap(rateLimit: RateLimit?, now: ContinuousClock.Instant, pollInterval: Duration, pollsLeft: Int? = nil) -> Int {
        guard let rateLimit, rateLimit.resetAt > now else {
            return fixedCap
        }
        let untilReset = pollInterval > .zero ? Int(((rateLimit.resetAt - now) / pollInterval).rounded(.up)) : 1
        let polls = max(1, pollsLeft ?? untilReset)
        return min(fixedCap, max(0, rateLimit.remaining) / 2 / polls)
    }

    static func order(_ repositories: [String], startingAt cursor: String?) -> [String] {
        let sorted = repositories.sorted { $0.lowercased() < $1.lowercased() }
        guard let cursor = cursor?.lowercased(), let start = sorted.firstIndex(where: { $0.lowercased() >= cursor }) else {
            return sorted
        }
        return Array(sorted[start...] + sorted[..<start])
    }
}
