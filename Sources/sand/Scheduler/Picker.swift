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

enum TypeKey: Sendable, Hashable {
    case runnerType(Int)
    case runner(Int)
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
    let serverName: String?
    let image: String
    let apiURL: String
    let type: TypeKey
    let server: Int?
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
    }

    struct Stop: Sendable, Equatable {
        let runnerID: String
        let kind: StopKind
        let reason: String
    }

    struct Waiting: Sendable, Equatable {
        let jobID: Int
        let reason: String
    }

    // An image that a job waits for, held otherwise only by a slot or cap that a stopping VM frees, named with the
    // oldest such job.
    struct ImageWait: Sendable, Equatable {
        let image: String
        let jobID: Int
    }

    let boots: [Boot]
    let stops: [Stop]
    let waiting: [Waiting]
    // Oldest job first, one entry for each image.
    let imageWaits: [ImageWait]
}

// Which on-demand VMs to boot and stop, and why every other queued job waits. Pure, so a table of inputs tests it.
enum Picker {
    static let idleWhileWaiting: Duration = .seconds(60)
    // GitHub can still read a job as queued seconds after a runner took it (2.6 to 4.9 s in the live tests), so
    // only a listing confirmed this long after a take is trusted to show it.
    static let takeSettle: Duration = .seconds(10)

    static func pick(_ input: PickerInput) -> PickerDecision {
        var pass = PickerPass(input)
        pass.assignSupply()
        pass.cancelTakes()
        pass.boot()
        pass.explainWaits()
        let stops = pass.stops()
        let order = Dictionary(pass.jobs.enumerated().map { ($1.job.id, $0) }, uniquingKeysWith: { first, _ in first })
        let waiting = pass.waiting.sorted { (order[$0.jobID] ?? 0) < (order[$1.jobID] ?? 0) }
        return PickerDecision(boots: pass.boots, stops: stops, waiting: waiting, imageWaits: pass.imageWaits)
    }
}

private enum Limit: Hashable {
    case slot
    case route(Int)
    case type(TypeKey)
    case server(Int)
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
    var waitingOnLimits: [(job: PickerJob, route: PickerRoute, limits: Set<Limit>)] = []
    var imageWaits: [PickerDecision.ImageWait] = []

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
                    waiting.append(.init(jobID: job.job.id, reason: DoctorJobs.describe(reason)))
                }
                continue
            }
            let candidates = input.runners.compactMap { runner in
                runner.progress.map { (runner: runner, progress: $0) }
            }.filter { serving[$0.runner.id] == nil && isSupply($0.runner) && canServe($0.runner, job) }
            let best = candidates.min { lhs, rhs in
                (lhs.runner.routeIndex == routeIndex ? 0 : 1, rhs.progress, lhs.runner.routeIndex, lhs.runner.id)
                    < (rhs.runner.routeIndex == routeIndex ? 0 : 1, lhs.progress, rhs.runner.routeIndex, rhs.runner.id)
            }?.runner
            if let best {
                serving[best.id] = job.job.id
                waiting.append(.init(jobID: job.job.id, reason: "served by \(best.id) (\(best.phase.name))"))
                continue
            }
            // Rule 2: the job is unmet for its matched route.
            guard let route = routes[routeIndex], route.served else {
                let title = routes[routeIndex]?.title ?? "route \(routeIndex)"
                waiting.append(.init(jobID: job.job.id, reason: "route \(title) is not served on this Mac (--only)"))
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
            count(route, by: 1)
            append(job, route, detail: "\(free) of \(MacOSSlots.capacity) macOS slots free")
        }
        var index = 0
        while index < unmet.count {
            let (job, route) = unmet[index]
            guard !route.countsAsMacOS, blockers(job, route).isEmpty else {
                index += 1
                continue
            }
            unmet.remove(at: index)
            count(route, by: 1)
            append(job, route, detail: linuxDetail(route))
        }
    }

    // Rule 5: every unmet job not booted gets the first reason that applies. Unmet jobs keep the order of
    // `jobs`, so the first job found waiting for an image is that image's oldest.
    mutating func explainWaits() {
        for (job, route) in unmet {
            let found = blockers(job, route)
            if let first = found.first {
                waiting.append(.init(jobID: job.job.id, reason: describe(first, job: job, route: route)))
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
                    && !freed.contains { other in waiter.limits.allSatisfy { frees(other, $0) } }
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
                    && !freeing.contains { other in waiter.limits.allSatisfy { frees(other, $0) } }
            }
            if let waiter {
                let reason = "stop \(runner.id): idle \(DoctorJobs.describe(since.duration(to: input.now))) while \(waiter.route.title) waits (oldest job \(waiter.job.job.id), \(age(of: waiter.job)))"
                stops.append(.init(runnerID: runner.id, kind: .idleWhileRouteWaits, reason: reason))
                break
            }
        }
        return stops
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
        guard case let .matched(_, scope) = job.match else {
            return false
        }
        return job.servingRoutes.contains(runner.routeIndex) && runner.scope?.lowercased == scope.lowercased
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
        if let server = route.server {
            serverCount[server, default: 0] += amount
        }
    }

    private mutating func append(_ job: PickerJob, _ route: PickerRoute, detail: String) {
        guard case let .matched(_, scope) = job.match else {
            return
        }
        let reason = "boot \(route.title) for job \(job.job.id) (\(job.job.repository), queued \(age(of: job))): oldest unmet job; \(detail)"
        boots.append(.init(routeIndex: route.index, job: job.job, scope: scope, usesMacOSSlot: route.countsAsMacOS, reason: reason))
    }

    private func linuxDetail(_ route: PickerRoute) -> String {
        let caps: [(count: Int, cap: Int)] = [
            route.maxRunners.map { (routeCount[route.index] ?? 0, $0) },
            route.typeMaxRunners.map { (typeCount[route.type] ?? 0, $0) },
            route.server.flatMap { server in route.serverMaxRunners.map { (serverCount[server] ?? 0, $0) } },
        ].compactMap { $0 }
        guard let tightest = caps.min(by: { $0.cap - $0.count < $1.cap - $1.count }) else {
            return "Linux"
        }
        return "Linux, \(tightest.count) of \(tightest.cap)"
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
        if let server = route.server, let cap = route.serverMaxRunners, serverCount[server] ?? 0 >= cap {
            found.append(.serverCap(cap))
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
            return route.server.map(Limit.server)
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
                if case let .foreign(name) = holder {
                    return "\(name), which sand did not start"
                }
                return holder.name
            }
            return holders.isEmpty ? "no free macOS slot" : "no free macOS slot (held by \(holders.joined(separator: ", ")))"
        case .routeCap(let cap):
            return "\(route.title) cap \(cap) reached"
        case .typeCap(let cap):
            return "type \(route.typeName) cap \(cap) reached"
        case .serverCap(let cap):
            return "server \(route.serverName ?? route.title) cap \(cap) reached"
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
        }
    }

    private func notNeededReason(_ runner: PickerRunner) -> String {
        let title = routes[runner.routeIndex]?.title ?? "route \(runner.routeIndex)"
        let queued = jobs.filter { job in
            guard case let .matched(_, scope) = job.match else {
                return false
            }
            return job.servingRoutes.contains(runner.routeIndex) && runner.scope?.lowercased == scope.lowercased
        }.count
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
        let remaining = input.now.duration(to: instant)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        return DoctorJobs.clockTime(input.date.addingTimeInterval(seconds))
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
