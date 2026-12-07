import Foundation

// Whether the Mac is idle for a tool cache build of one platform. It is idle when sand knows, from a fresh poll, of no
// queued job of the platform it could boot a VM for, no VM of the platform is coming up, a place is free for the
// builder, and no other build of either platform is under way. The place of a macOS builder is a macOS slot that no VM
// holds and no warm runner is owed, and that of a Linux builder room in the host budget. A build starts once that has
// held for the whole window; any break starts the window again. A facts boot needs only one pass in which it holds,
// and so does a first build once suspending a builder is proven.
enum ToolCacheIdle {
    static let window: Duration = .seconds(300)

    struct Snapshot: Sendable, Equatable {
        // Jobs a served on-demand route of the platform could boot a VM for, as `<repo> (<labels>)`.
        var jobs: [String] = []
        // A server whose last successful poll is too old to tell that no such job waits.
        var stalePoll: String? = nil
        var booting: [String] = []
        // macOS: MacOSSlots.freeForOnDemand, the slots no VM holds and no warm runner is owed. Linux: 1 while the host
        // budget has room for a builder, and 0 otherwise.
        var freePlaces: Int
        // The build or facts boot that runs, or is suspended.
        var underWay: String? = nil
        var guest: GuestOS = .macos
    }

    enum Reason: Sendable, Equatable {
        case job(String)
        case stalePoll(String)
        case booting(String)
        case noPlace
        case noRoom
        case underWay(String)

        // What the line is about, whatever job or VM it names, so it is said once until the reason changes.
        var key: String {
            switch self {
            case .job: "job"
            case .stalePoll: "stale poll"
            case .booting: "booting"
            case .noPlace: "slot"
            case .noRoom: "room"
            case .underWay: "under way"
            }
        }

        var text: String {
            switch self {
            case .job(let job):
                "a queued job of \(job) could take the place"
            case .stalePoll(let server):
                "the last poll of \(server) is too old to tell that no job waits"
            case .booting(let vm):
                "VM \(vm) is coming up"
            case .noPlace:
                "no macOS slot is free of VMs and of what warm runners are owed"
            case .noRoom:
                "the host budget has no room for a Linux builder"
            case .underWay(let what):
                "\(what) runs"
            }
        }
    }

    enum Verdict: Sendable, Equatable {
        case busy(Reason)
        case settling(since: ContinuousClock.Instant)
        case idle
    }

    // The first condition that breaks idleness, the one that explains the others first: a build under way holds a
    // place, and with no place free the scheduler stops polling, so its polls grow old.
    static func reason(_ snapshot: Snapshot) -> Reason? {
        if let underWay = snapshot.underWay {
            return .underWay(underWay)
        }
        if snapshot.freePlaces <= 0 {
            return snapshot.guest == .linux ? .noRoom : .noPlace
        }
        if let job = snapshot.jobs.first {
            return .job(job)
        }
        if let vm = snapshot.booting.first {
            return .booting(vm)
        }
        if let server = snapshot.stalePoll {
            return .stalePoll(server)
        }
        return nil
    }

    // Seen on every pass: the window starts at the first pass in which the Mac is idle and ends at any break.
    struct Window: Sendable {
        private(set) var since: ContinuousClock.Instant?

        mutating func verdict(snapshot: Snapshot, now: ContinuousClock.Instant) -> Verdict {
            if let reason = ToolCacheIdle.reason(snapshot) {
                since = nil
                return .busy(reason)
            }
            let since = since ?? now
            self.since = since
            return now - since >= ToolCacheIdle.window ? .idle : .settling(since: since)
        }
    }

    static func allowsBuild(_ verdict: Verdict, firstBuild: Bool, suspensionProven: Bool) -> Bool {
        switch verdict {
        case .idle:
            true
        case .settling:
            firstBuild && suspensionProven
        case .busy:
            false
        }
    }

    static func allowsFactsBoot(_ verdict: Verdict) -> Bool {
        if case .busy = verdict {
            return false
        }
        return true
    }
}
