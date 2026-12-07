import Foundation

/// How long a boot waits for the VM's IP address before the VM counts as failed and is replaced.
/// In testing, healthy guests had their address within 31 s on Tart's leases and within 40 s from the guest agent,
/// so each limit is about three times the slowest reading.
struct AddressWait: Sendable {
    typealias Now = @Sendable () -> ContinuousClock.Instant
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let leases: Duration = .seconds(90)
    static let guestAgent: Duration = .seconds(120)
    // A `tart ip` can end before its `--wait` for a reason the next lookup does not share, such as one call to the
    // guest agent taking longer than a second or a leases file read while it is rewritten, so it is asked again while
    // time is left.
    static let pause: Duration = .seconds(1)
    // On Tart's leases a lookup that keeps ending at once, such as for a missing VM or a flag this Tart does not know,
    // would otherwise be asked again every second until the limit. Not used through the guest agent, where a guest
    // that is up but slow ends each lookup at once with `RPC timed out before completing`.
    static let quickEnd: Duration = .seconds(5)
    static let quickEndsInARow = 3

    var now: Now = { .now }
    var sleep: Sleep = { try await Task.sleep(for: $0) }

    static func limit(viaGuestAgent: Bool) -> Duration {
        viaGuestAgent ? guestAgent : leases
    }

    /// The `--wait` for a lookup with `left` to go: Tart takes whole seconds and gives up after one look at 0.
    static func waitSeconds(_ left: Duration) -> Int {
        max(1, Int(seconds(left).rounded(.up)))
    }

    static func label(_ duration: Duration) -> String {
        "\(Int(seconds(duration).rounded()))s"
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// The boot gave up on the VM's address: `waited` is how long it asked, `cause` what the last `tart ip` said.
struct AddressWaitFailure: Error {
    let waited: Duration
    let cause: Error
}
