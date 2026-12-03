import Foundation

struct ConfigDuration: Comparable, Sendable {
    static let acceptedForms = "a whole number greater than 0 followed by a unit, with or without a space: s, sec, second(s); m, min, minute(s); h, hr, hour(s); d, day(s); w, week(s); month(s), counted as 30 days. For example 30s, 15m, 2h, 1d, 1w or 1month."

    private static let unitSeconds: [String: Int] = [
        "s": 1, "sec": 1, "second": 1, "seconds": 1,
        "m": 60, "min": 60, "minute": 60, "minutes": 60,
        "h": 3_600, "hr": 3_600, "hour": 3_600, "hours": 3_600,
        "d": 86_400, "day": 86_400, "days": 86_400,
        "w": 604_800, "week": 604_800, "weeks": 604_800,
        "month": 2_592_000, "months": 2_592_000,
    ]

    let seconds: Int

    init(seconds: Int) {
        self.seconds = seconds
    }

    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.prefix { $0.isASCII && $0.isWholeNumber }
        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        guard let amount = Int(digits), amount > 0, let unitSeconds = Self.unitSeconds[unit] else {
            return nil
        }
        let (seconds, overflow) = amount.multipliedReportingOverflow(by: unitSeconds)
        guard !overflow else {
            return nil
        }
        self.seconds = seconds
    }

    static func < (lhs: ConfigDuration, rhs: ConfigDuration) -> Bool {
        lhs.seconds < rhs.seconds
    }
}
