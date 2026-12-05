import Foundation

// The counter is chosen by the kind of call, not by x-ratelimit-resource: registration calls were seen
// reporting resource core while counting on a counter of their own.
enum GitHubCounter: Sendable, Hashable {
    case app
    case polling
    case registration
}

struct HoldKey: Sendable, Hashable {
    let apiURL: String
    let app: GitHubApp
    let installation: Int?
    let counter: GitHubCounter
}

actor GitHubHolds {
    nonisolated let clock: DemandClock
    private var holds: [HoldKey: Hold] = [:]
    private var rateLimits: [HoldKey: RateLimit] = [:]
    private var rateLimitHoldCounts: [HoldKey: Int] = [:]

    init(clock: DemandClock = .system) {
        self.clock = clock
    }

    // Until registration calls are measured with an App token, a rate limit on the installation's
    // polling counter also holds its registration calls, unless their own numbers show a separate
    // counter: remaining above 0 with a different reset.
    func hold(for key: HoldKey) -> Hold? {
        let own = activeHold(for: key)
        guard key.counter == .registration else {
            return own
        }
        let pollingKey = HoldKey(apiURL: key.apiURL, app: key.app, installation: key.installation, counter: .polling)
        guard let shared = activeHold(for: pollingKey), shared.reason == .rateLimited, !hasSeparateCounter(key, from: pollingKey) else {
            return own
        }
        guard let own else {
            return shared
        }
        return own.until >= shared.until ? own : shared
    }

    func record(_ response: GitHubResponse, as responseClass: GitHubResponseClass, for key: HoldKey) {
        let rateLimit = RateLimit(headers: response.headers, clock: clock)
        if let rateLimit {
            store(rateLimit, for: key)
        }
        switch responseClass {
        case .hold(let hold):
            if hold.reason == .rateLimited {
                rateLimitHoldCounts[key, default: 0] += 1
            }
            place(hold, for: key)
        case .success, .notModified:
            rateLimitHoldCounts[key] = nil
            if case .success = responseClass, let rateLimit, rateLimit.remaining == 0, rateLimit.resetAt > clock.instant() {
                place(Hold(until: rateLimit.resetAt, untilDate: rateLimit.resetDate, reason: .rateLimited), for: key)
            }
        default:
            break
        }
    }

    // A shorter hold never replaces a longer one, so a later answer cannot end a hold early.
    func place(_ hold: Hold, for key: HoldKey) {
        if let current = activeHold(for: key), current.until >= hold.until {
            return
        }
        holds[key] = hold
    }

    func rateLimit(for key: HoldKey) -> RateLimit? {
        rateLimits[key]
    }

    func earlierRateLimitHolds(for key: HoldKey) -> Int {
        rateLimitHoldCounts[key] ?? 0
    }

    private func activeHold(for key: HoldKey) -> Hold? {
        guard let hold = holds[key] else {
            return nil
        }
        guard hold.until > clock.instant() else {
            holds[key] = nil
            return nil
        }
        return hold
    }

    // GitHub serves requests from several regions, so remaining can read higher on a later answer in
    // the same window. The lowest one seen for one reset is kept until the reset changes.
    private func store(_ rateLimit: RateLimit, for key: HoldKey) {
        if let current = rateLimits[key], current.resetHeader == rateLimit.resetHeader, current.remaining <= rateLimit.remaining {
            return
        }
        rateLimits[key] = rateLimit
    }

    private func hasSeparateCounter(_ key: HoldKey, from other: HoldKey) -> Bool {
        guard let own = rateLimits[key], own.remaining > 0, let shared = rateLimits[other] else {
            return false
        }
        return own.resetHeader != shared.resetHeader
    }
}
