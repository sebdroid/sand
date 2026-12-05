import Foundation

// The Mac's memory and what sand may give its guests out of it, in whole MiB.
struct HostMemory: Sendable, Equatable {
    static let defaultReserveGb = 0
    // About what the host used on its own in testing, at most.
    static let recommendedHeadroomMb = 4096

    let physicalMb: Int

    static var thisMac: HostMemory {
        HostMemory(physicalMb: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
    }

    func budgetMb(reserveGb: Int?) -> Int {
        max(0, physicalMb - Self.mb(gb: reserveGb ?? Self.defaultReserveGb))
    }

    // Clamped far beyond any Mac, so a mistyped size in a config cannot overflow a sum.
    static func mb(gb: Int) -> Int {
        let limit = 1 << 40
        return max(-limit, min(gb, limit)) * 1024
    }
}

enum MemoryText {
    // 8 GB for a whole number of GB, 6113 MiB otherwise.
    static func describe(_ mb: Int) -> String {
        mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MiB"
    }

    // 4 GB of the 24 GB, never below 0 GB.
    static func free(_ mb: Int, of total: Int) -> String {
        "\(describe(max(0, mb))) of the \(describe(total))"
    }

    // 16 of the 24 GB, or 6113 MiB of the 24 GB.
    static func part(_ mb: Int, of total: Int) -> String {
        mb % 1024 == 0 && total % 1024 == 0 ? "\(mb / 1024) of the \(describe(total))" : "\(describe(mb)) of the \(describe(total))"
    }
}
