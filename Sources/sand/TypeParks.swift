import Foundation

// How many failed VMs in a row park a unit, and for how long. after nil never parks; duration nil parks until the
// config is reloaded or sand restarts.
struct ParkRule: Sendable, Equatable {
    static let standard = ParkRule(after: 3, duration: nil)

    let after: Int?
    let duration: Duration?

    init(after: Int?, duration: Duration?) {
        self.after = after
        self.duration = duration
    }

    // nil when either value is not one the keys accept.
    init?(after: String?, for duration: String?) {
        let count: Int?
        switch after?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil:
            count = Self.standard.after
        case "never":
            count = nil
        case let text?:
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isWholeNumber }), let number = Int(text), number > 0 else {
                return nil
            }
            count = number
        }
        let length: Duration?
        switch duration?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "reload":
            length = nil
        case let text?:
            guard let interval = ConfigDuration(text) else {
                return nil
            }
            length = .seconds(interval.seconds)
        }
        self.init(after: count, duration: length)
    }
}
