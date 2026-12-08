import Foundation

enum RunnerPhase: Sendable, Equatable {
    case chosen, cloning, booting, registering, starting
    case listening(since: ContinuousClock.Instant, fromMarker: Bool)
    case busy, removing, kept, vmGone, destroying, gone

    var name: String {
        switch self {
        case .chosen: "chosen"
        case .cloning: "cloning"
        case .booting: "booting"
        case .registering: "registering"
        case .starting: "starting"
        case .listening: "listening"
        case .busy: "busy"
        case .removing: "removing"
        case .kept: "kept"
        case .vmGone: "vmGone"
        case .destroying: "destroying"
        case .gone: "gone"
        }
    }

    // From chosen to listening, an on-demand runner can still take a job.
    var canTakeJob: Bool {
        switch self {
        case .chosen, .cloning, .booting, .registering, .starting, .listening: true
        case .busy, .removing, .kept, .vmGone, .destroying, .gone: false
        }
    }

    var idleSince: ContinuousClock.Instant? {
        if case let .listening(since, _) = self {
            return since
        }
        return nil
    }
}

// Its own type, so a runner type's index never mixes with a route's or a server's in the counts and backoffs.
enum TypeKey: Sendable, Hashable {
    case runnerType(Int)
}

struct ScopeKey: Sendable, Hashable {
    let apiURL: String
    let scope: RunnerScope
}

struct RegistrationKey: Sendable, Hashable {
    let type: TypeKey
    let scope: ScopeKey
}

struct BootDelayKey: Sendable, Hashable {
    let routeIndex: Int
    let labels: [String]

    init(routeIndex: Int, labels: [String]) {
        self.routeIndex = routeIndex
        self.labels = Set(labels.map { $0.lowercased() }).sorted()
    }
}

struct PickerRoute: Sendable, Equatable {
    let index: Int
    let title: String
    let typeName: String
    let serverName: String
    let image: String
    let apiURL: String
    let type: TypeKey
    let server: Int
    let countsAsMacOS: Bool
    let served: Bool
    let onDemand: Bool
    let imageReady: Bool
    // Warm VMs of this route that this Mac runs. They count against every cap whether or not they are booted right now.
    let warm: Int
    let maxRunners: Int?
    let typeMaxRunners: Int?
    let serverMaxRunners: Int?
    let idleTimeout: Duration
    // What tart refused in this route's config, which only a reload or a restart clears.
    var refused: String? = nil
    // Its type parked after failed VMs: it boots nothing, though a runner of the type that is already up still serves.
    var parked: PickerPark? = nil
    // The memory a VM of this route is given, once known, or the config.json that does not say.
    var memoryMb: Int? = nil
    var memoryUnreadable: String? = nil
    // The runner cache folder on this Mac, whose volume needs host.disk.reserve free too.
    var runnerCache: String? = nil
    // The cores a VM of this route is given, once known.
    var cores: Int? = nil
}

struct PickerPark: Sendable, Equatable {
    // "type macos-26", or "type macos-26 on work" when run.sh failed on that server only.
    let subject: String
    let failures: Int
    let lastError: String
    let until: ContinuousClock.Instant?
}

struct PickerJob: Sendable, Equatable {
    let job: QueuedJob
    let apiURL: String
    let match: RouteMatch
    let servingRoutes: Set<Int>
    // When GitHub last confirmed the job, by reading it or by listing its queued run unchanged, which a poll that
    // did neither leaves as it was; nil counts as before any take.
    var polledAt: ContinuousClock.Instant? = nil
}

// A runner sand saw take a job, from Running job: or a busy answer, before GitHub's queue shows which job.
struct JobTake: Sendable, Equatable {
    let at: ContinuousClock.Instant
    // One poll interval of the runner's client after `at`: the longest a take keeps a job from a boot.
    let until: ContinuousClock.Instant
    let bootedForJob: Int?
}

// The steps of a boot in the order an on-demand runner passes them. A warm runner registers before it unpacks the
// runner, and an on-demand runner after, so a warm runner that is starting has shown only that its VM booted.
enum BootMilestone: Int, Sendable, Comparable {
    case chosen, cloning, vmBooted, runnerUnpacked, runnerStarting, listening

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// How far a runner that can still take a job has come, on one scale for warm and on-demand runners. Of two at one
// milestone the earlier boot is further along, and then the on-demand runner, since a warm slot boots its next VM
// whatever happens.
struct BootProgress: Sendable, Comparable {
    let milestone: BootMilestone
    let bootedAt: ContinuousClock.Instant
    let warm: Bool

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.milestone, rhs.bootedAt, lhs.warm ? 0 : 1) < (rhs.milestone, lhs.bootedAt, rhs.warm ? 0 : 1)
    }
}

struct PickerRunner: Sendable, Equatable {
    let id: String
    let routeIndex: Int
    let runnerName: String?
    let scope: RunnerScope?
    // A warm runner is supply only in chosen (restarting after a run that exits 0), booting, starting or listening; any
    // other phase leaves it out. A runner that ended while its take still holds is passed as gone, for that take only.
    let phase: RunnerPhase
    let warm: Bool
    let bootedFor: BootDelayKey?
    // When the runner began its VM: an on-demand runner when it was chosen, a warm one when it reported booting.
    let startedAt: ContinuousClock.Instant
    var take: JobTake? = nil
    // What the runner registered with, nil before it registers. A VM of an older copy of the route's image carries that
    // copy's version label, and GitHub gives it no job that asks for another.
    var labels: [String]? = nil
    // The memory and cores the runner's VM holds in the ledger.
    var memoryMb: Int = 0
    var cores: Int = 0

    // nil in a phase that takes no job. A warm listener without its marker comes from the 2-minute fallback, which
    // counts from `started` and so from before the unpack: it has most likely started the runner, not shown it listens.
    var progress: BootProgress? {
        let milestone: BootMilestone? = switch (phase, warm) {
        case (.chosen, _): .chosen
        case (.cloning, false): .cloning
        case (.booting, _), (.starting, true): .vmBooted
        case (.registering, false): .runnerUnpacked
        case (.starting, false), (.listening(_, fromMarker: false), true): .runnerStarting
        case (.listening, _): .listening
        default: nil
        }
        return milestone.map { BootProgress(milestone: $0, bootedAt: startedAt, warm: warm) }
    }
}

struct PickerInput: Sendable {
    let now: ContinuousClock.Instant
    // The wall clock at `now`, for job ages and the times in waiting reasons.
    let date: Date
    let routes: [PickerRoute]
    let jobs: [PickerJob]
    let runners: [PickerRunner]
    let macOSHolders: [MacOSSlots.Holder]
    let freeMacOSSlots: Int
    let bootDelays: [BootDelayKey: BootDelay]
    let typeBackoffs: [TypeKey: Backoff]
    let registrationBackoffs: [RegistrationKey: Backoff]
    let blockedScopes: [ScopeKey: String]
    let notBefore: [Int: (until: ContinuousClock.Instant, reason: String)]
    let busyRunnerNames: Set<String>
    let canRecord: Bool
    // nil while host.memory is unlimited.
    var memory: PickerMemory? = nil
    // nil while host.disk is unlimited.
    var disk: DiskView? = nil
    // nil while host.cores sets no limit.
    var cores: PickerCores? = nil
}

// The cores in the ledger as one pass sees them.
struct PickerCores: Sendable {
    let budget: Int
    let free: Int
    var warm = 0
    var foreign = 0
    var holders: [MemoryView.Holding] = []
    // Why the budget is what it is, for reasons.
    var source = ""

    init(budget: Int, free: Int, warm: Int = 0, foreign: Int = 0, holders: [MemoryView.Holding] = [], source: String = "") {
        self.budget = budget
        self.free = free
        self.warm = warm
        self.foreign = foreign
        self.holders = holders
        self.source = source
    }

    init?(_ view: MemoryView, source: String = "") {
        guard let budget = view.coreBudget else {
            return nil
        }
        self.init(budget: budget, free: view.freeCores, warm: view.warmCores, foreign: view.foreignCores, holders: view.holders.filter { $0.cores > 0 }, source: source)
    }
}

// The memory ledger as one pass sees it, in MiB. The ledger already holds every running VM.
struct PickerMemory: Sendable {
    let budgetMb: Int
    let freeMb: Int
    let warmMb: Int
    let foreignMb: Int
    let holders: [MemoryView.Holding]
    let warmSizeUnknown: [String]
    // The memory for guests now, below the budget while something is in use outside sand's guests, and that use.
    var ceilingMb: Int
    var outsideMb: Int?
    var reserveMb = 0
    var holdsForOldest = Picker.holdsForOldest
    var waitsForWarmSize = Picker.waitsForUnknownWarmSize

    init(budgetMb: Int, freeMb: Int, warmMb: Int = 0, foreignMb: Int = 0, holders: [MemoryView.Holding] = [], warmSizeUnknown: [String] = [], ceilingMb: Int? = nil, outsideMb: Int? = nil) {
        self.budgetMb = budgetMb
        self.freeMb = freeMb
        self.warmMb = warmMb
        self.foreignMb = foreignMb
        self.holders = holders
        self.warmSizeUnknown = warmSizeUnknown
        self.ceilingMb = min(ceilingMb ?? budgetMb, budgetMb)
        self.outsideMb = outsideMb
    }

    init(_ view: MemoryView, ceilingMb: Int? = nil, outsideMb: Int? = nil) {
        self.init(budgetMb: view.budgetMb, freeMb: view.freeMb, warmMb: view.warmMb, foreignMb: view.foreignMb, holders: view.holders, warmSizeUnknown: view.warmSizeUnknown, ceilingMb: ceilingMb, outsideMb: outsideMb)
    }

    var limitedNow: Bool {
        ceilingMb < budgetMb
    }
}

enum StopKind: Sendable, Equatable {
    case idleTimeout, idleWhileRouteWaits, notNeeded
}

struct PickerDecision: Sendable, Equatable {
    struct Boot: Sendable, Equatable {
        let routeIndex: Int
        let job: QueuedJob
        let scope: RunnerScope
        let usesMacOSSlot: Bool
        let reason: String
        // What the boot takes from the ledger, while host.memory has a limit.
        var memoryMb: Int? = nil
        // The cores the boot takes, while host.cores sets a limit.
        var cores: Int? = nil
    }

    struct Stop: Sendable, Equatable {
        let runnerID: String
        let kind: StopKind
        let reason: String
    }

    struct Waiting: Sendable, Equatable {
        let jobID: Int
        let reason: String
        // What the reason is about when its figures can drift from pass to pass; the reason itself otherwise.
        var key: String? = nil
    }

    // An image that a job waits for, held otherwise only by a slot or cap that a stopping VM frees, or whose pull tells
    // the OS label a job asks for, named with the oldest such job.
    struct ImageWait: Sendable, Equatable {
        let image: String
        let jobID: Int
    }

    let boots: [Boot]
    let stops: [Stop]
    let waiting: [Waiting]
    // Oldest job first, one entry for each image.
    let imageWaits: [ImageWait]
    // Jobs a served, on-demand, macOS route that is neither parked nor refused could boot a VM for if a build left the
    // place free, which no runner serves or has likely taken: each would take a macOS slot a tool cache build might want.
    var wantMacOSSlot: [QueuedJob] = []
    // Of those, the ones this pass left waiting for a free macOS slot.
    var waitingForMacOSSlot: [QueuedJob] = []
    // The same for a served, on-demand, Linux route: jobs a build's room in the host budget would let boot.
    var wantLinuxPlace: [QueuedJob] = []
    // The jobs of either platform this pass left waiting for memory or cores, which a builder of either holds.
    var waitingForBudget: [QueuedJob] = []
    // The images on this Mac of served on-demand routes whose version label a job waits for, oldest job first, for a
    // system check boot once the Mac is idle.
    var versionWaits: [String] = []
}

// Which on-demand VMs to boot and stop, and why every other queued job waits. Pure, so a table of inputs tests it.
enum Picker {
    static let idleWhileWaiting: Duration = .seconds(60)
    // GitHub can still read a job as queued seconds after a runner took it (2.6 to 4.9 s in testing), so
    // only a listing confirmed this long after a take is trusted to show it.
    static let takeSettle: Duration = .seconds(10)
    // The oldest job held back by memory or cores alone keeps every younger job from taking either until it boots.
    static let holdsForOldest = true
    // On-demand boots wait while a served warm entry's size is not known; false counts it as 0 meanwhile.
    static let waitsForUnknownWarmSize = true

    static func pick(_ input: PickerInput) -> PickerDecision {
        var pass = PickerPass(input)
        pass.assignSupply()
        pass.cancelTakes()
        let wantMacOSSlot = pass.unmet.filter { $0.route.countsAsMacOS && pass.bootsGivenAPlace($0.job, $0.route) }.map(\.job.job)
        let wantLinuxPlace = pass.unmet.filter { !$0.route.countsAsMacOS && pass.bootsGivenAPlace($0.job, $0.route) }.map(\.job.job)
        pass.boot()
        let waitingForMacOSSlot = pass.unmet.filter { $0.route.countsAsMacOS && pass.waitsForSlot($0.job, $0.route) }.map(\.job.job)
        let waitingForBudget = pass.unmet.filter { pass.waitsForBudget($0.job, $0.route) }.map(\.job.job)
        pass.explainWaits()
        let stops = pass.stops()
        let order = Dictionary(pass.jobs.enumerated().map { ($1.job.id, $0) }, uniquingKeysWith: { first, _ in first })
        let waiting = pass.waiting.sorted { (order[$0.jobID] ?? 0) < (order[$1.jobID] ?? 0) }
        let waits = (pass.imageWaits + pass.labelWaits).enumerated()
            .sorted { (order[$0.element.jobID] ?? 0, $0.offset) < (order[$1.element.jobID] ?? 0, $1.offset) }
        var imageWaits: [PickerDecision.ImageWait] = []
        for (_, wait) in waits where !imageWaits.contains(where: { $0.image == wait.image }) {
            imageWaits.append(wait)
        }
        var decision = PickerDecision(boots: pass.boots, stops: stops, waiting: waiting, imageWaits: imageWaits)
        decision.wantMacOSSlot = wantMacOSSlot
        decision.waitingForMacOSSlot = waitingForMacOSSlot
        decision.wantLinuxPlace = wantLinuxPlace
        decision.waitingForBudget = waitingForBudget
        decision.versionWaits = pass.versionWaits
        return decision
    }
}

private enum Limit: Hashable {
    case slot
    case route(Int)
    case type(TypeKey)
    case server(Int)
    case memory(Int)
    case cores(Int)

    var isCap: Bool {
        switch self {
        case .memory, .cores: false
        case .slot, .route, .type, .server: true
        }
    }
}

private enum Blocker {
    case stateFile
    case linuxWithoutCap
    case slot
    case routeCap(Int)
    case typeCap(Int)
    case serverCap(Int)
    case image
    case delay(BootDelay)
    case typeBackoff(Backoff)
    case registrationBackoff(Backoff)
    case blocked(String)
    case notBefore(String)
    case memoryUnreadable(String)
    case warmSizeUnknown([String])
    case memoryNever(Int)
    case memory(Int)
    case memoryBusy(Int)
    case behindHost(Int)
    case diskFloor(volume: String, freeBytes: Int, runnerCache: Bool)
    case diskBudget
    case coresNever(Int)
    case cores(Int)
}

private struct PickerPass {
    let input: PickerInput
    let jobs: [PickerJob]
    let routes: [Int: PickerRoute]
    let blockedScopes: [ScopeKey: String]
    let busyNames: Set<String>
    var serving: [String: Int] = [:]
    // Jobs a take holds: a runner has most likely taken each one.
    var held: Set<Int> = []
    var unmet: [(job: PickerJob, route: PickerRoute)] = []
    var waiting: [PickerDecision.Waiting] = []
    var boots: [PickerDecision.Boot] = []
    var routeCount: [Int: Int] = [:]
    var typeCount: [TypeKey: Int] = [:]
    var serverCount: [Int: Int] = [:]
    var freeSlots: Int
    // What on-demand boots may still take, after this pass's boots.
    var freeMemory: Int
    var freeCores: Int
    // What on-demand boots may still take on disk, after this pass's boots, and what sand takes.
    var freeDisk: Int
    var takenDisk: Int
    var hostHead: (job: PickerJob, mb: Int?, cores: Int?, title: String)?
    var waitingOnLimits: [(job: PickerJob, route: PickerRoute, limits: Set<Limit>)] = []
    var imageWaits: [PickerDecision.ImageWait] = []
    // The images of served on-demand routes whose OS label an unmatched job waits for.
    var labelWaits: [PickerDecision.ImageWait] = []
    var versionWaits: [String] = []

    init(_ input: PickerInput) {
        self.input = input
        jobs = input.jobs.sorted { ($0.job.createdAt, $0.job.id) < ($1.job.createdAt, $1.job.id) }
        routes = Dictionary(input.routes.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        blockedScopes = Dictionary(
            input.blockedScopes.map { (ScopeKey(apiURL: $0.key.apiURL, scope: $0.key.scope.lowercased), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        busyNames = Set(input.busyRunnerNames.map { $0.lowercased() })
        freeSlots = max(0, input.freeMacOSSlots)
        freeMemory = input.memory.map { $0.freeMb - ($0.budgetMb - $0.ceilingMb) } ?? 0
        freeCores = input.cores?.free ?? 0
        freeDisk = input.disk?.freeBytes ?? 0
        takenDisk = input.disk?.takenBytes ?? 0
        for route in input.routes where route.warm > 0 {
            count(route, by: route.warm)
        }
        for runner in input.runners where !runner.warm && Self.holdsAVM(runner.phase) {
            if let route = routes[runner.routeIndex] {
                count(route, by: 1)
            }
        }
    }

    // Rule 1: runners that are coming up or idle take the oldest jobs they can serve, on any route. The job's own
    // route comes first, then the runner further along by `BootProgress`, so of the runners on a route a stop takes
    // the ones least far along.
    mutating func assignSupply() {
        for job in jobs {
            guard case let .matched(routeIndex, _) = job.match else {
                if case let .unmatched(reason) = job.match {
                    if case let .waitingForImage(_, waited, _) = reason {
                        if serve(job, route: waited.first?.index) {
                            continue
                        }
                        waitForImages(job, waited)
                    }
                    waiting.append(.init(jobID: job.job.id, reason: describe(reason)))
                }
                continue
            }
            if serve(job, route: routeIndex) {
                continue
            }
            // Rule 2: the job is unmet for its matched route.
            guard let route = routes[routeIndex], route.served else {
                let title = routes[routeIndex]?.title ?? "route \(routeIndex)"
                waiting.append(.init(jobID: job.job.id, reason: "route \(title) is not served on this Mac (--only)"))
                continue
            }
            if let parked = route.parked {
                let until = parked.until.map { "until \(ParkText.moment(date($0), now: input.date))" } ?? ParkText.untilReload
                let reason = route.onDemand
                    ? "\(parked.subject) is parked \(until), after \(ParkText.failedVMs(parked.failures)): \(parked.lastError)"
                    : "route \(route.title) has no on-demand VMs, and \(parked.subject) is parked \(until): \(parked.lastError)"
                waiting.append(.init(jobID: job.job.id, reason: reason))
                continue
            }
            guard route.onDemand else {
                waiting.append(.init(jobID: job.job.id, reason: "route \(route.title) has no on-demand VMs; it waits for its warm runner"))
                continue
            }
            if let refused = route.refused {
                waiting.append(.init(jobID: job.job.id, reason: "route \(route.title) boots nothing until the config is reloaded or sand restarts: \(refused)"))
                continue
            }
            unmet.append((job, route))
        }
    }

    // A runner that is coming up or idle serves the job, its own route's first.
    private mutating func serve(_ job: PickerJob, route routeIndex: Int?) -> Bool {
        let candidates = input.runners.compactMap { runner in
            runner.progress.map { (runner: runner, progress: $0) }
        }.filter { serving[$0.runner.id] == nil && isSupply($0.runner) && canServe($0.runner, job) }
        let best = candidates.min { lhs, rhs in
            (lhs.runner.routeIndex == routeIndex ? 0 : 1, rhs.progress, lhs.runner.routeIndex, lhs.runner.id)
                < (rhs.runner.routeIndex == routeIndex ? 0 : 1, lhs.progress, rhs.runner.routeIndex, rhs.runner.id)
        }?.runner
        guard let best else {
            return false
        }
        serving[best.id] = job.job.id
        waiting.append(.init(jobID: job.job.id, reason: "served by \(best.id) (\(best.phase.name))"))
        return true
    }

    // The preparer pulls only the images of served on-demand routes: a route --only leaves out never pulls its image,
    // and a warm-only route's image is pulled as its warm VM boots.
    private func describe(_ reason: UnmatchedReason) -> String {
        guard case let .waitingForImage(_, waited, _) = reason, let first = waited.first,
              !waited.contains(where: { routes[$0.index].map { $0.served && $0.onDemand } == true }) else {
            return DoctorJobs.describe(reason)
        }
        guard let warm = waited.first(where: { routes[$0.index]?.served == true }) else {
            return "route \(first.title) is not served on this Mac (--only)"
        }
        guard warm.kind.waitsForPull else {
            return "route \(warm.title) has no on-demand VMs; it waits for its warm runner, which reads the system \(warm.image) runs as it boots"
        }
        return "route \(warm.title) has no on-demand VMs; it waits for its warm runner, which pulls \(warm.image) as it boots"
    }

    // An image that is not on this Mac is pulled first; one whose version a job waits for is booted once for its system.
    private mutating func waitForImages(_ job: PickerJob, _ waited: [ImageWaitRoute]) {
        for wait in waited {
            guard let route = routes[wait.index], route.served, route.onDemand else {
                continue
            }
            if !route.imageReady, !labelWaits.contains(where: { $0.image == route.image }) {
                labelWaits.append(.init(image: route.image, jobID: job.job.id))
            } else if route.imageReady, wait.kind != .guest, !versionWaits.contains(route.image) {
                versionWaits.append(route.image)
            }
        }
    }

    // A take cancels out one job its runner could have served, so until a poll shows which job it took, that job gets
    // no runner and no other job looks unmet in its place. It holds the job the runner was booted for when that one
    // is unmet, or takes it back from the runner serving it when that runner can serve an unmet job instead, and
    // otherwise holds the oldest unmet job. A take holds nothing once a snapshot names its runner busy or after its
    // `until`, never a job whose listing was confirmed `takeSettle` or more after it, and outlives a runner that ends.
    // It never leaves a runner without a job, so it stops nothing.
    mutating func cancelTakes() {
        let takers = input.runners
            .compactMap { runner in runner.take.map { (runner: runner, take: $0) } }
            .filter { input.now <= $0.take.until && !isBusy($0.runner) }
            .sorted { ($0.take.at, $0.runner.id) < ($1.take.at, $1.runner.id) }
        for (runner, take) in takers {
            let unsettled = { (job: PickerJob) in job.polledAt.map { $0 < take.at + Picker.takeSettle } ?? true }
            let candidates = unmet.indices.filter { canServe(runner, unmet[$0].job) && unsettled(unmet[$0].job) }
            guard let oldest = candidates.first else {
                continue
            }
            // A warm runner whose take outlived its VM is passed again as its next VM boots.
            let ended = runner.phase == .gone || runner.startedAt > take.at
            let taken = ended ? "took a job and ended" : "has just taken a job"
            let reason = "\(runner.id) \(taken), likely this one; no boot until a poll shows which, at the latest \(time(take.until))"
            if let own = candidates.first(where: { unmet[$0].job.job.id == take.bootedForJob }) {
                hold(unmet.remove(at: own).job.job.id, reason: reason)
                continue
            }
            if let own = take.bootedForJob, let ownJob = jobs.first(where: { $0.job.id == own }), unsettled(ownJob),
               let server = input.runners.first(where: { serving[$0.id] == own && isSupply($0) }),
               let instead = candidates.first(where: { canServe(server, unmet[$0].job) }) {
                let job = unmet.remove(at: instead).job
                serving[server.id] = job.job.id
                waiting.removeAll { $0.jobID == own }
                waiting.append(.init(jobID: job.job.id, reason: "served by \(server.id) (\(server.phase.name))"))
                hold(own, reason: reason)
                continue
            }
            hold(unmet.remove(at: oldest).job.job.id, reason: reason)
        }
    }

    private mutating func hold(_ jobID: Int, reason: String) {
        held.insert(jobID)
        waiting.append(.init(jobID: jobID, reason: reason))
    }

    // Rule 4: macOS slots go one at a time to the oldest bootable job; Linux routes boot up to their caps.
    mutating func boot() {
        guard input.canRecord else {
            return
        }
        findHostHead()
        while freeSlots > 0 {
            let next = unmet.indices
                .filter { unmet[$0].route.countsAsMacOS && blockers(unmet[$0].job, unmet[$0].route).isEmpty }
                .min { lhs, rhs in
                    (unmet[lhs].job.job.createdAt, unmet[lhs].route.index, unmet[lhs].job.job.id)
                        < (unmet[rhs].job.job.createdAt, unmet[rhs].route.index, unmet[rhs].job.job.id)
                }
            guard let next else {
                break
            }
            let (job, route) = unmet.remove(at: next)
            let free = freeSlots
            freeSlots -= 1
            take(route)
            append(job, route, detail: "\(free) of \(MacOSSlots.capacity) macOS slots free\(memoryDetail)")
        }
        var index = 0
        while index < unmet.count {
            let (job, route) = unmet[index]
            guard !route.countsAsMacOS, blockers(job, route).isEmpty else {
                index += 1
                continue
            }
            unmet.remove(at: index)
            take(route)
            append(job, route, detail: linuxDetail(route) + memoryDetail)
        }
    }

    // The oldest unmet job held back by memory or cores alone, which fits once every on-demand VM has ended. One head
    // is enough: a younger job that boots takes from the same ledger whatever the head lacks.
    private mutating func findHostHead() {
        guard input.memory != nil || input.cores != nil, input.memory?.holdsForOldest ?? Picker.holdsForOldest, hostHead == nil else {
            return
        }
        for (job, route) in unmet {
            var mb: Int?
            var cores: Int?
            let found = blockers(job, route)
            for blocker in found {
                switch blocker {
                case .memory(let need):
                    mb = need
                case .cores(let need):
                    cores = need
                default:
                    break
                }
            }
            guard !found.isEmpty, found.count == [mb, cores].compactMap({ $0 }).count else {
                continue
            }
            if let mb, let memory = input.memory, mb > memory.ceilingMb - memory.warmMb - memory.foreignMb {
                continue
            }
            if let cores, let budget = input.cores, cores > budget.budget - budget.warm - budget.foreign {
                continue
            }
            hostHead = (job, mb, cores, route.title)
            return
        }
    }

    // Rule 5: every unmet job not booted gets the first reason that applies. Unmet jobs keep the order of
    // `jobs`, so the first job found waiting for an image is that image's oldest.
    mutating func explainWaits() {
        for (job, route) in unmet {
            let found = blockers(job, route)
            if let first = found.first {
                var reason = describe(first, job: job, route: route)
                // One line names both resources when memory and cores are short.
                if case .memory = first, let cores = found.first(where: { if case .cores = $0 { true } else { false } }), case let .cores(need) = cores {
                    reason += "; it also needs \(need) cores, and \(max(0, freeCores)) of the \(input.cores?.budget ?? 0) cores for guests are free"
                }
                waiting.append(.init(jobID: job.job.id, reason: reason, key: key(of: first)))
            }
            let limits = found.compactMap { limit($0, of: route) }
            let waitsForImage = found.contains { if case .image = $0 { true } else { false } }
            if waitsForImage, limits.count == found.count - 1, !imageWaits.contains(where: { $0.image == route.image }) {
                imageWaits.append(.init(image: route.image, jobID: job.job.id))
            }
            if !limits.isEmpty, limits.count == found.count {
                waitingOnLimits.append((job, route, Set(limits)))
            }
        }
    }

    // Rule 3. A stop frees nothing until it finishes, so it never changes this pass's boots.
    func stops() -> [PickerDecision.Stop] {
        var stops: [PickerDecision.Stop] = []
        let onDemand = input.runners.filter { !$0.warm }

        let leftOver = onDemand
            .filter { serving[$0.id] == nil && [.chosen, .cloning, .booting, .registering].contains($0.phase) }
            .filter { $0.phase != .registering || !isBlocked($0) }
        let unneeded = leftOver
            .filter { isSurplus($0) }
            .sorted { ($0.startedAt, $0.id) > ($1.startedAt, $1.id) }
        for runner in unneeded {
            stops.append(.init(runnerID: runner.id, kind: .notNeeded, reason: notNeededReason(runner)))
        }
        // A runner kept for its head start still goes when it holds a limit another job waits for and nothing else
        // stopping frees it, least far along first.
        var freed = onDemand.filter { $0.phase == .removing || $0.phase == .destroying } + unneeded
        let ahead = leftOver
            .filter { !isSurplus($0) }
            .compactMap { runner in runner.progress.map { (runner: runner, progress: $0) } }
            .sorted { ($0.progress, $0.runner.id) < ($1.progress, $1.runner.id) }
            .map(\.runner)
        for runner in ahead {
            let waiter = waitingOnLimits.first { waiter in
                waiter.limits.allSatisfy { frees(runner, $0) }
                    && !covered(waiter.limits, by: freed)
                    && couldCover(waiter.limits, freeing: freed, stoppable: ahead.filter { other in !freed.contains { $0.id == other.id } } + idleStoppable(for: waiter))
            }
            if let waiter {
                freed.append(runner)
                let reason = "\(notNeededReason(runner)), while \(waiter.route.title) waits (oldest job \(waiter.job.job.id), \(age(of: waiter.job)))"
                stops.append(.init(runnerID: runner.id, kind: .notNeeded, reason: reason))
            }
        }

        let idle = onDemand
            .compactMap { runner in runner.phase.idleSince.map { (runner: runner, since: $0) } }
            .filter { !isBusy($0.runner) && !isBlocked($0.runner) }
            .sorted { ($0.since, $0.runner.id) < ($1.since, $1.runner.id) }
        for (runner, since) in idle {
            guard let route = routes[runner.routeIndex] else {
                continue
            }
            let idleFor = since.duration(to: input.now)
            if idleFor >= route.idleTimeout {
                let reason = "stop \(runner.id): idle \(DoctorJobs.describe(idleFor)) (idleTimeout \(DoctorJobs.describe(route.idleTimeout)))"
                stops.append(.init(runnerID: runner.id, kind: .idleTimeout, reason: reason))
            }
        }

        // A runner this pass stops frees its limit too, so a listening runner never goes for a waiter as well.
        let stopped = Set(stops.map(\.runnerID))
        let freeing = onDemand.filter { $0.phase == .removing || $0.phase == .destroying || stopped.contains($0.id) }
        for (runner, since) in idle where !stopped.contains(runner.id) && since.duration(to: input.now) >= Picker.idleWhileWaiting {
            let waiter = waitingOnLimits.first { waiter in
                waiter.route.index != runner.routeIndex
                    && waiter.limits.allSatisfy { frees(runner, $0) }
                    && !covered(waiter.limits, by: freeing)
                    && couldCover(waiter.limits, freeing: freeing, stoppable: idleStoppable(for: waiter).filter { !stopped.contains($0.id) })
            }
            if let waiter {
                let reason = "stop \(runner.id): idle \(DoctorJobs.describe(since.duration(to: input.now))) while \(waiter.route.title) waits (oldest job \(waiter.job.job.id), \(age(of: waiter.job)))"
                stops.append(.init(runnerID: runner.id, kind: .idleWhileRouteWaits, reason: reason))
                break
            }
        }
        return stops
    }

    // Cap limits are covered as before, by one runner that frees all of them; memory and cores each by what is free
    // plus what every freeing runner holds.
    private func covered(_ limits: Set<Limit>, by freeing: [PickerRunner]) -> Bool {
        let caps = limits.filter { $0.isCap }
        if !caps.isEmpty, !freeing.contains(where: { other in caps.allSatisfy { frees(other, $0) } }) {
            return false
        }
        guard limits.count > caps.count else {
            return !caps.isEmpty
        }
        return sums(limits, cover: freeing)
    }

    // A stop for memory or cores frees nothing useful unless the runners that could stop would cover every short
    // resource together.
    private func couldCover(_ limits: Set<Limit>, freeing: [PickerRunner], stoppable: [PickerRunner]) -> Bool {
        sums(limits, cover: freeing + stoppable)
    }

    private func sums(_ limits: Set<Limit>, cover runners: [PickerRunner]) -> Bool {
        limits.allSatisfy { limit in
            switch limit {
            case .memory(let need):
                return freeMemory + runners.map(\.memoryMb).reduce(0, +) >= need
            case .cores(let need):
                return freeCores + runners.map(\.cores).reduce(0, +) >= need
            case .slot, .route, .type, .server:
                return true
            }
        }
    }

    // Idle on-demand runners of other routes that rule 3 may stop for this waiter.
    private func idleStoppable(for waiter: (job: PickerJob, route: PickerRoute, limits: Set<Limit>)) -> [PickerRunner] {
        input.runners.filter { runner in
            guard !runner.warm, runner.routeIndex != waiter.route.index, let since = runner.phase.idleSince else {
                return false
            }
            return since.duration(to: input.now) >= Picker.idleWhileWaiting && !isBusy(runner) && !isBlocked(runner)
        }
    }

    private func isSupply(_ runner: PickerRunner) -> Bool {
        guard !isBusy(runner) else {
            return false
        }
        if runner.warm {
            switch runner.phase {
            case .chosen, .booting, .starting, .listening:
                return true
            default:
                return false
            }
        }
        return runner.phase.canTakeJob
    }

    // Boot progress is never thrown away: an on-demand runner is not needed only when every queued job it could
    // serve is held by a take or goes to a runner at least as far along. Rule 1 makes that so on a route; it matters
    // for a runner left over on another route.
    private func isSurplus(_ runner: PickerRunner) -> Bool {
        guard let progress = runner.progress else {
            return false
        }
        return jobs.allSatisfy { job in
            guard canServe(runner, job), !held.contains(job.job.id) else {
                return true
            }
            guard let server = input.runners.first(where: { serving[$0.id] == job.job.id }), let ahead = server.progress else {
                return false
            }
            return ahead >= progress
        }
    }

    private func canServe(_ runner: PickerRunner, _ job: PickerJob) -> Bool {
        guard let scope = Self.scope(of: job) else {
            return false
        }
        guard job.servingRoutes.contains(runner.routeIndex), runner.scope?.lowercased == scope.lowercased else {
            return false
        }
        return runner.labels.map { labels in
            let carried = Set(labels.map { $0.lowercased() })
            return job.job.labels.allSatisfy { !VersionLabel.couldBe($0, guest: nil) || carried.contains($0.lowercased()) }
        } ?? true
    }

    // A job held for a waited route still has a scope that runners of the routes taking it now serve.
    private static func scope(of job: PickerJob) -> RunnerScope? {
        switch job.match {
        case let .matched(_, scope):
            return scope
        case let .unmatched(.waitingForImage(_, _, held)):
            return held
        case .unmatched:
            return nil
        }
    }

    private func isBusy(_ runner: PickerRunner) -> Bool {
        runner.runnerName.map { busyNames.contains($0.lowercased()) } ?? false
    }

    private func isBlocked(_ runner: PickerRunner) -> Bool {
        guard let route = routes[runner.routeIndex], let scope = runner.scope else {
            return false
        }
        return blockedScopes[ScopeKey(apiURL: route.apiURL, scope: scope.lowercased)] != nil
    }

    private static func holdsAVM(_ phase: RunnerPhase) -> Bool {
        phase != .gone && phase != .vmGone
    }

    private mutating func count(_ route: PickerRoute, by amount: Int) {
        routeCount[route.index, default: 0] += amount
        typeCount[route.type, default: 0] += amount
        serverCount[route.server, default: 0] += amount
    }

    private mutating func take(_ route: PickerRoute) {
        count(route, by: 1)
        if input.memory != nil {
            freeMemory -= route.memoryMb ?? 0
        }
        if input.cores != nil {
            freeCores -= route.cores ?? 0
        }
        freeDisk -= DiskLimit.bootAllowanceBytes
        takenDisk += DiskLimit.bootAllowanceBytes
    }

    private var memoryDetail: String {
        guard let memory = input.memory else {
            return ""
        }
        if memory.limitedNow {
            return "; \(MemoryText.describe(max(0, freeMemory))) of the \(MemoryText.describe(memory.ceilingMb)) for guests now left"
        }
        return "; \(MemoryText.describe(max(0, freeMemory))) of \(MemoryText.describe(memory.budgetMb)) for guests left"
    }

    private mutating func append(_ job: PickerJob, _ route: PickerRoute, detail: String) {
        guard case let .matched(_, scope) = job.match else {
            return
        }
        let reason = "boot \(route.title) for job \(job.job.id) (\(job.job.repository), queued \(age(of: job))): oldest unmet job; \(detail)"
        boots.append(.init(routeIndex: route.index, job: job.job, scope: scope, usesMacOSSlot: route.countsAsMacOS, reason: reason, memoryMb: input.memory == nil ? nil : route.memoryMb, cores: input.cores == nil ? nil : route.cores))
    }

    private func linuxDetail(_ route: PickerRoute) -> String {
        let caps: [(count: Int, cap: Int)] = [
            route.maxRunners.map { (routeCount[route.index] ?? 0, $0) },
            route.typeMaxRunners.map { (typeCount[route.type] ?? 0, $0) },
            route.serverMaxRunners.map { (serverCount[route.server] ?? 0, $0) },
        ].compactMap { $0 }
        guard let tightest = caps.min(by: { $0.cap - $0.count < $1.cap - $1.count }) else {
            return "Linux"
        }
        return "Linux, \(tightest.count) of \(tightest.cap)"
    }

    // Nothing but a place stands in the job's way: a free slot, the memory and cores a builder in it would hold, or what
    // passes by itself, such as its image's pull or a backoff. A cap, a limit it can never fit, a blocked scope or the
    // state file keep it from booting whatever a build does.
    func bootsGivenAPlace(_ job: PickerJob, _ route: PickerRoute) -> Bool {
        blockers(job, route).allSatisfy { blocker in
            switch blocker {
            case .slot, .memory, .cores, .behindHost, .image, .delay, .typeBackoff, .registrationBackoff, .notBefore:
                true
            case .stateFile, .linuxWithoutCap, .routeCap, .typeCap, .serverCap, .blocked, .memoryUnreadable, .warmSizeUnknown, .memoryNever, .memoryBusy,
                 .diskFloor, .diskBudget, .coresNever:
                false
            }
        }
    }

    func waitsForSlot(_ job: PickerJob, _ route: PickerRoute) -> Bool {
        blockers(job, route).contains { if case .slot = $0 { true } else { false } }
    }

    func waitsForBudget(_ job: PickerJob, _ route: PickerRoute) -> Bool {
        blockers(job, route).contains { blocker in
            switch blocker {
            case .memory, .cores: true
            default: false
            }
        }
    }

    private func blockers(_ job: PickerJob, _ route: PickerRoute) -> [Blocker] {
        guard case let .matched(_, scope) = job.match else {
            return []
        }
        var found: [Blocker] = []
        if !input.canRecord {
            found.append(.stateFile)
        }
        if !route.countsAsMacOS, route.maxRunners == nil, route.typeMaxRunners == nil, route.serverMaxRunners == nil {
            found.append(.linuxWithoutCap)
        }
        if route.countsAsMacOS, freeSlots <= 0 {
            found.append(.slot)
        }
        if let cap = route.maxRunners, routeCount[route.index] ?? 0 >= cap {
            found.append(.routeCap(cap))
        }
        if let cap = route.typeMaxRunners, typeCount[route.type] ?? 0 >= cap {
            found.append(.typeCap(cap))
        }
        if let cap = route.serverMaxRunners, serverCount[route.server] ?? 0 >= cap {
            found.append(.serverCap(cap))
        }
        if let memory = input.memory, route.imageReady {
            found += memoryBlockers(memory, job: job, route: route)
        }
        if let cores = input.cores, route.imageReady, let need = route.cores {
            if need > cores.budget - cores.warm {
                found.append(.coresNever(need))
            } else if need > freeCores {
                found.append(.cores(need))
            }
        }
        if let head = hostHead, route.imageReady, (head.job.job.createdAt, head.job.job.id) < (job.job.createdAt, job.job.id) {
            found.append(.behindHost(head.job.job.id))
        }
        if let disk = input.disk, route.imageReady {
            found += diskBlockers(disk, route: route)
        }
        if !route.imageReady {
            found.append(.image)
        }
        if let delay = input.bootDelays[BootDelayKey(routeIndex: route.index, labels: job.job.labels)], delay.until > input.now {
            found.append(.delay(delay))
        }
        if let backoff = input.typeBackoffs[route.type], backoff.until > input.now {
            found.append(.typeBackoff(backoff))
        }
        let scopeKey = ScopeKey(apiURL: job.apiURL, scope: scope.lowercased)
        if let backoff = registrationBackoff(type: route.type, scope: scopeKey), backoff.until > input.now {
            found.append(.registrationBackoff(backoff))
        }
        if let reason = blockedScopes[scopeKey] {
            found.append(.blocked(reason))
        }
        if let mark = input.notBefore[job.job.id], mark.until > input.now {
            found.append(.notBefore(mark.reason))
        }
        return found
    }

    // A route whose image is not pulled has no size yet, and only the image holds it back.
    private func memoryBlockers(_ memory: PickerMemory, job: PickerJob, route: PickerRoute) -> [Blocker] {
        guard let need = route.memoryMb else {
            return [.memoryUnreadable(route.memoryUnreadable ?? route.image)]
        }
        var found: [Blocker] = []
        if memory.waitsForWarmSize, !memory.warmSizeUnknown.isEmpty {
            found.append(.warmSizeUnknown(memory.warmSizeUnknown))
        }
        if need > memory.budgetMb - memory.warmMb {
            found.append(.memoryNever(need))
        } else if memory.limitedNow, need > memory.ceilingMb - memory.warmMb - memory.foreignMb, need <= memory.budgetMb - memory.warmMb - memory.foreignMb {
            // Only less use outside sand's guests lets it fit, so it holds nobody back and stops nothing.
            found.append(.memoryBusy(need))
        } else if need > freeMemory {
            found.append(.memory(need))
        }
        return found
    }

    // Disk makes no head and stops nothing: every boot needs the same allowance, and jobs are already taken oldest first.
    private func diskBlockers(_ disk: DiskView, route: PickerRoute) -> [Blocker] {
        var found: [Blocker] = []
        if freeDisk - DiskLimit.bootAllowanceBytes < disk.reserveBytes {
            found.append(.diskFloor(volume: disk.volume, freeBytes: freeDisk, runnerCache: false))
        } else if let cache = route.runnerCache, let short = disk.shortCacheVolumes[cache] {
            found.append(.diskFloor(volume: short.volume, freeBytes: short.freeBytes, runnerCache: true))
        }
        if let use = disk.useBytes, takenDisk + DiskLimit.bootAllowanceBytes > use {
            found.append(.diskBudget)
        }
        return found
    }

    private func registrationBackoff(type: TypeKey, scope: ScopeKey) -> Backoff? {
        input.registrationBackoffs.first { $0.key.type == type && $0.key.scope.apiURL == scope.apiURL && $0.key.scope.scope.lowercased == scope.scope }?.value
    }

    private func limit(_ blocker: Blocker, of route: PickerRoute) -> Limit? {
        switch blocker {
        case .slot:
            return .slot
        case .routeCap:
            return .route(route.index)
        case .typeCap:
            return .type(route.type)
        case .serverCap:
            return .server(route.server)
        case .memory(let need):
            return .memory(need)
        case .cores(let need):
            return .cores(need)
        default:
            return nil
        }
    }

    private func frees(_ runner: PickerRunner, _ limit: Limit) -> Bool {
        guard let route = routes[runner.routeIndex] else {
            return false
        }
        switch limit {
        case .slot:
            return route.countsAsMacOS
        case .route(let index):
            return route.index == index
        case .type(let type):
            return route.type == type
        case .server(let server):
            return route.server == server
        case .memory:
            return runner.memoryMb > 0
        case .cores:
            return runner.cores > 0
        }
    }

    private func describe(_ blocker: Blocker, job: PickerJob, route: PickerRoute) -> String {
        switch blocker {
        case .stateFile:
            return "the state file cannot be written"
        case .linuxWithoutCap:
            return "route \(route.title) runs Linux and has no cap"
        case .slot:
            let holders = input.macOSHolders.map { holder in
                switch holder {
                case let .foreign(name):
                    return "\(name), which sand did not start"
                case let .builder(name):
                    return name.hasPrefix(ImageFactsBoot.prefix) ? "\(name), a system check boot" : "\(name), a tool cache build"
                default:
                    return holder.name
                }
            }
            return holders.isEmpty ? "no free macOS slot" : "no free macOS slot (held by \(holders.joined(separator: ", ")))"
        case .routeCap(let cap):
            return "\(route.title) cap \(cap) reached"
        case .typeCap(let cap):
            return "type \(route.typeName) cap \(cap) reached"
        case .serverCap(let cap):
            return "server \(route.serverName) cap \(cap) reached"
        case .image:
            return "image \(route.image) is not pulled yet"
        case .delay(let delay):
            let labels = BootDelayKey(routeIndex: route.index, labels: job.job.labels).labels
            return "boot delay for [\(labels.joined(separator: ", "))] until \(time(delay.until)) (\(delay.wasted) wasted boots)"
        case .typeBackoff(let backoff):
            return "type \(route.typeName) backs off until \(time(backoff.until)) after \(backoff.failures) failures: \(backoff.lastError)"
        case .registrationBackoff(let backoff):
            return "registration at \(scopeText(job)) backs off until \(time(backoff.until)): \(backoff.lastError)"
        case .blocked(let reason):
            return "\(scopeText(job)) blocked: \(reason)"
        case .notBefore(let answer):
            return "recheck answered \(answer); waits for the next poll"
        case .memoryUnreadable(let path):
            return "cannot read the memory size of \(route.image) from Tart's config.json (\(path)); set vm.hardware.ramGb on type \(route.typeName), or host.memory: unlimited"
        case .warmSizeUnknown(let names):
            return names.count == 1
                ? "waits until the memory size of warm VM \(names[0]) is known, once its image is pulled; set vm.hardware.ramGb on it to count it from the start"
                : "waits until the memory sizes of warm VMs \(ConfigValidator.list(names)) are known, once their images are pulled; set vm.hardware.ramGb on them to count them from the start"
        case .memoryNever(let need):
            let budget = input.memory?.budgetMb ?? 0
            if need > budget {
                return "\(route.title) needs \(MemoryText.describe(need)), more than the \(MemoryText.describe(budget)) for guests on this Mac; it boots nothing until the config changes"
            }
            let warm = input.memory?.warmMb ?? 0
            let held = warm > budget
                ? "warm VMs are given \(MemoryText.describe(warm)), more than the \(MemoryText.describe(budget)) for guests"
                : "warm VMs hold \(MemoryText.part(warm, of: budget)) for guests"
            return "\(route.title) needs \(MemoryText.describe(need)), but \(held); it boots nothing beside them until the config changes"
        case .memory(let need):
            let holders = (input.memory?.holders ?? []).map(Self.describe)
            guard let memory = input.memory, memory.limitedNow, let outside = memory.outsideMb else {
                let list = holders.isEmpty ? "" : " (\(holders.joined(separator: ", ")))"
                return "needs \(MemoryText.describe(need)) for \(route.title), but \(MemoryText.free(freeMemory, of: input.memory?.budgetMb ?? 0)) for guests is free\(list)"
            }
            let list = (["\(MemoryText.describe(outside)) in use outside sand's guests"] + holders).joined(separator: "; ")
            return "needs \(MemoryText.describe(need)) for \(route.title), but \(MemoryText.free(freeMemory, of: memory.ceilingMb)) for guests now is free (\(list))"
        case .memoryBusy(let need):
            let memory = input.memory
            let outside = MemoryText.describe(memory?.outsideMb ?? 0)
            let warm = memory.map { $0.warmMb + $0.foreignMb } ?? 0
            let held = warm > 0 ? ", and \(MemoryText.describe(warm)) of it is held by VMs that stay" : ""
            let reserve = MemoryText.describe(memory?.reserveMb ?? 0)
            return "needs \(MemoryText.describe(need)) for \(route.title), but \(outside) is in use outside sand's guests on this Mac, which leaves \(MemoryText.describe(memory?.ceilingMb ?? 0)) for guests now with host.memory.reserve \(reserve) on top\(held); it waits until that drops"
        case let .diskFloor(volume, free, runnerCache):
            let what = runnerCache ? " for the runner cache" : ""
            let reserve = DiskText.describe(input.disk?.reserveBytes ?? 0)
            return "needs \(DiskText.describe(DiskLimit.bootAllowanceBytes)) of disk to boot \(route.title), but \(volume) has \(DiskText.describe(max(0, free))) free\(what) and host.disk.reserve \(reserve) stays free; sand deletes nothing, see sand doctor"
        case .diskBudget:
            let use = DiskText.describe(input.disk?.useBytes ?? 0)
            let parts = input.disk?.holdings.parts ?? ""
            return "needs \(DiskText.describe(DiskLimit.bootAllowanceBytes)) of disk for \(route.title), but sand takes \(DiskText.describe(takenDisk)) of the \(use) host.disk.use allows (\(parts))"
        case .coresNever(let need):
            let cores = input.cores
            let budget = cores?.budget ?? 0
            if need > budget {
                return "\(route.title) needs \(need) cores, more than the \(budget) cores for guests on this Mac \(cores?.source ?? ""); it boots nothing until the config changes"
            }
            return "\(route.title) needs \(need) cores, but warm VMs hold \(cores?.warm ?? 0) of the \(budget) cores for guests; it boots nothing beside them until the config changes"
        case .cores(let need):
            let holders = (input.cores?.holders ?? []).map { "\($0.name) \($0.cores)" }
            let list = holders.isEmpty ? "" : " (\(holders.joined(separator: ", ")))"
            return "needs \(need) cores for \(route.title), but \(max(0, freeCores)) of the \(input.cores?.budget ?? 0) cores for guests are free\(list)"
        case .behindHost(let id):
            let need = hostHead.map { head in
                let amounts = [head.mb.map(MemoryText.describe), head.cores.map { "\($0) cores" }].compactMap { $0 }
                return " (\(amounts.joined(separator: " and ")) for \(head.title))"
            } ?? ""
            return "waits behind job \(id), the oldest job waiting for memory or cores\(need)"
        }
    }

    // A reason that prints a live figure keeps its identity while the figure drifts, so it is logged once at info.
    private func key(of blocker: Blocker) -> String? {
        switch blocker {
        case .memory(let need):
            guard let memory = input.memory, memory.limitedNow else {
                return nil
            }
            return "memory \(need) now, \(memory.holders.map(Self.describe).joined(separator: ", "))"
        case .memoryBusy(let need):
            return "memoryBusy \(need)"
        case let .diskFloor(volume, _, runnerCache):
            return "diskFloor \(volume) \(runnerCache)"
        case .diskBudget:
            return "diskBudget"
        default:
            return nil
        }
    }

    private static func describe(_ holding: MemoryView.Holding) -> String {
        let size = "\(holding.name) \(MemoryText.describe(holding.mb))"
        switch holding.kind {
        case .warm:
            return size
        case .onDemand:
            if holding.name.hasPrefix(ImageFactsBoot.prefix) {
                return "\(size), a system check boot"
            }
            return holding.name.hasPrefix(ToolCacheBuildSpec.builderPrefix) ? "\(size), a tool cache build" : size
        case .reserved:
            return "\(size) reserved"
        case .kept:
            return "\(size), from before the restart"
        case .foreign:
            return "\(size), not started by sand"
        }
    }

    private func notNeededReason(_ runner: PickerRunner) -> String {
        let title = routes[runner.routeIndex]?.title ?? "route \(runner.routeIndex)"
        let queued = jobs.filter { canServe(runner, $0) }.count
        let supply = input.runners.filter { $0.routeIndex == runner.routeIndex && isSupply($0) }.count
        let reason = "stop \(runner.id): no queued job left for it on \(title) (\(queued) queued, \(supply) booting or idle runners)"
        let kept = jobs.compactMap { job -> String? in
            guard canServe(runner, job), let server = input.runners.first(where: { serving[$0.id] == job.job.id && isSupply($0) }) else {
                return nil
            }
            return "job \(job.job.id) goes to \(server.id) (\(describeProgress(server)))"
        }
        return kept.isEmpty ? reason : "\(reason); \(kept.joined(separator: ", ")), not to this one (\(describeProgress(runner)))"
    }

    private func describeProgress(_ runner: PickerRunner) -> String {
        "\(runner.phase.name), started \(DoctorJobs.describe(runner.startedAt.duration(to: input.now))) ago"
    }

    private func scopeText(_ job: PickerJob) -> String {
        guard case let .matched(_, scope) = job.match else {
            return "an unknown scope"
        }
        return DoctorJobs.describe(scope)
    }

    private func age(of job: PickerJob) -> String {
        DoctorJobs.describe(.seconds(max(0, Int(input.date.timeIntervalSince(job.job.createdAt)))))
    }

    private func time(_ instant: ContinuousClock.Instant) -> String {
        DoctorJobs.clockTime(date(instant))
    }

    private func date(_ instant: ContinuousClock.Instant) -> Date {
        let remaining = input.now.duration(to: instant)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        return input.date.addingTimeInterval(seconds)
    }
}

extension RunnerScope {
    var lowercased: RunnerScope {
        switch self {
        case .organization(let organization):
            return .organization(organization.lowercased())
        case .repository(let repository):
            return .repository(repository.lowercased())
        }
    }
}
