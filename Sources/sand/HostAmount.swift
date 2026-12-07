import Foundation

// A value of the host section: a size with a unit, a share of what the Mac has, or a plain whole number for cores.
enum HostAmount: Sendable, Equatable {
    case bytes(Int)
    case percent(Int)
    case count(Int)

    // What a unit without an i means. Memory follows vm.hardware.ramGb and macOS's memory figures (a GB is 1024 MiB);
    // storage follows vm.diskSizeGb, Tart and Finder (a GB is 1000 MB). KiB, MiB, GiB and TiB are binary for both.
    enum Kind: Sendable {
        case memory, storage, cores

        var thousand: Int {
            self == .storage ? 1000 : 1024
        }
    }

    // Far beyond any Mac, so a sum of amounts cannot overflow.
    static let largest = 1 << 50

    static func parse(_ text: String, as kind: Kind) -> Result<HostAmount, HostAmountError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return .failure(.empty)
        }
        if trimmed.hasSuffix("%") {
            let number = trimmed.dropLast().trimmingCharacters(in: .whitespaces)
            guard let percent = Int(number), (0...100).contains(percent) else {
                return .failure(.percent(trimmed))
            }
            return .success(.percent(percent))
        }
        let digits = trimmed.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces).lowercased()
        guard !digits.isEmpty, let number = Decimal(string: String(digits), locale: Locale(identifier: "en_US_POSIX")),
              digits.filter({ $0 == "." }).count <= 1, !digits.hasPrefix("."), !digits.hasSuffix(".") else {
            return .failure(.notAnAmount(trimmed, kind))
        }
        if kind == .cores {
            guard unit.isEmpty, let count = Int(digits) else {
                return .failure(.notAnAmount(trimmed, kind))
            }
            return .success(.count(min(count, largest)))
        }
        guard !unit.isEmpty else {
            // Zero is the same in every unit.
            return number == 0 ? .success(.bytes(0)) : .failure(.noUnit(trimmed, kind))
        }
        guard let multiplier = multiplier(unit, kind: kind) else {
            return .failure(.unknownUnit(trimmed, kind))
        }
        let bytes = number * Decimal(multiplier)
        guard bytes <= Decimal(largest) else {
            return .success(.bytes(largest))
        }
        var rounded = Decimal()
        var exact = bytes
        NSDecimalRound(&rounded, &exact, 0, .up)
        return .success(.bytes(NSDecimalNumber(decimal: rounded).intValue))
    }

    private static func multiplier(_ unit: String, kind: Kind) -> Int? {
        let steps = ["b": 0, "kb": 1, "mb": 2, "gb": 3, "tb": 4, "k": 1, "m": 2, "g": 3, "t": 4]
        if let step = steps[unit] {
            return power(kind.thousand, step)
        }
        let binary = ["kib": 1, "mib": 2, "gib": 3, "tib": 4]
        return binary[unit].map { power(1024, $0) }
    }

    private static func power(_ base: Int, _ exponent: Int) -> Int {
        (0..<exponent).reduce(1) { value, _ in value * base }
    }

    // The amount in whole units of `unit` bytes, rounded up, with a share taken of `whole`.
    func resolved(unit: Int = 1, of whole: Int) -> Int {
        switch self {
        case .bytes(let bytes):
            return bytes / unit + (bytes % unit == 0 ? 0 : 1)
        case .percent(let percent):
            return whole * percent / 100
        case .count(let count):
            return count
        }
    }
}

enum HostAmountError: Error, Equatable, CustomStringConvertible {
    case empty
    case percent(String)
    case noUnit(String, HostAmount.Kind)
    case unknownUnit(String, HostAmount.Kind)
    case notAnAmount(String, HostAmount.Kind)

    var description: String {
        switch self {
        case .empty:
            return "is empty"
        case .percent(let text):
            return "'\(text)' is not a share from 0% to 100% in whole numbers"
        case .noUnit(let text, let kind):
            return "'\(text)' has no unit; write it as \(Self.example(kind))"
        case .unknownUnit(let text, let kind):
            return "'\(text)' has a unit sand does not know; write it as \(Self.example(kind))"
        case .notAnAmount(let text, let kind):
            return "'\(text)' is not an amount; write it as \(Self.example(kind))"
        }
    }

    private static func example(_ kind: HostAmount.Kind) -> String {
        switch kind {
        case .memory:
            return "a size such as 16GB or 512MB, or a share such as 85%"
        case .storage:
            return "a size such as 40GB or 1TB, or a share such as 50%"
        case .cores:
            return "a whole number of cores such as 6, or a share such as 75%"
        }
    }
}
