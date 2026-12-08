import Foundation
import Synchronization

// The images being built right now, which the first half reads synchronously to word its not-ready warning.
final class ToolCacheBuildStatus: Sendable {
    static let shared = ToolCacheBuildStatus()

    private let building = Mutex<Set<String>>([])

    func isBuilding(_ image: String) -> Bool {
        building.withLock { $0.contains(image) }
    }

    func set(_ image: String, building isBuilding: Bool) {
        building.withLock {
            if isBuilding {
                $0.insert(image)
            } else {
                $0.remove(image)
            }
        }
    }
}

// Every image this process builds, what each needs next, and the one build it runs at a time. Everything is decided
// from the files next to the image and in sand's state folder, so a restart decides the same way.
actor ToolCacheBuilds {
    // The host work happens before any slot is taken; a slot is claimed only for a target that is ready to boot.
    struct Claim: Sendable {
        let image: String
        fileprivate let prepared: ToolCachePrepared
    }

    enum Phase: Sendable, Equatable {
        case idle(nextCheck: Date?)
        case due(String)
        case preparing
        case ready
        case building(String)
        case elsewhere(Int32?)
        case waiting(until: Date)
        case parked
        case operatorImage
        case replacedByHand
        case otherProcess(Int32)
    }

    // sand run decides on a timer and does each due image's host work as soon as it may; sand prepare decides and
    // prepares one image when it asks, and a backoff or a park does not hold it back, since the operator asked for it.
    enum Mode: Sendable, Equatable {
        case serve
        case prepare
    }

    // How often a process that waits for another one's build looks again, and tries to take the guard over.
    static let defaultElsewherePoll: TimeInterval = 60
    // How often an image in place is looked at again for a macOS version served since its build, which may add versions.
    static let defaultMajorsPoll: TimeInterval = 600
    // How often a first build that waits for facts looks again, since a VM's own boot can find them out too.
    static let defaultFactsPoll: TimeInterval = 60
    // A facts boot of an image is not tried again sooner, and a first build waits no longer for one that cannot run, so
    // an image that fails or cannot be booted leaves the build to go ahead with the versions that are known.
    static let factsRetry: TimeInterval = 3_600

    private struct Target {
        var target: ToolCacheBuildTarget
        var phase: Phase = .idle(nextCheck: nil)
        var held: ToolCacheGuard?
        var prepared: ToolCachePrepared?
        var buildTask: Task<Void, Never>?
        // How the placer asks the build under way to give its place to a job.
        var control: ToolCacheSuspendControl?
        // The image the builder boots from, and when the build took its place.
        var base: String?
        var claimedAt: ContinuousClock.Instant?
        var said: Set<String> = []
        // The image and lock file a due decision was made from.
        var basis: String?
    }

    static func basis(_ image: String) -> String {
        let lockFile = ToolCacheFiles(image: image).lockFile
        let lock = (try? Data(contentsOf: URL(fileURLWithPath: lockFile))).map { ToolCacheBuildSpec.sha256Hex($0) } ?? "-"
        return "\(toolCacheFileIdentity(image).map { "\($0.inode)" } ?? "-") \(lock)"
    }

    // Where the targets come from when they can change while sand runs: a Linux image is known only once facts say
    // which Ubuntu a served image runs, so the targets are worked out again as facts arrive.
    struct TargetSource: Sendable {
        let targets: @Sendable () -> [ToolCacheBuildTarget]
        let unknownLinux: @Sendable () -> [(source: Config.VMSource, warmOnly: Bool)]
    }

    private var targets: [String: Target] = [:]
    private var order: [String]
    private let source: TargetSource?
    private let environment: ToolCacheBuildEnvironment
    nonisolated let suspension: ToolCacheSuspension.Setup?
    private let root: URL
    private let status: ToolCacheBuildStatus
    private let mode: Mode
    private var onReady: @Sendable () -> Void = {}
    private var prepareTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var draining = false
    // A reload waits for the build under way: no host work starts and no build takes a place meanwhile.
    private var held = false
    private var started = false
    // A drain to stop that suspends the build under way, which the drain waits for.
    private var settling: Task<Void, Never>?
    // A builder an earlier sand left suspended counts the time this process serves toward its 24 hours, from here.
    private var suspendedSince: [String: Date] = [:]
    private let elsewherePoll: TimeInterval
    private let majorsPoll: TimeInterval
    private let factsPoll: TimeInterval
    // By source: when a facts boot last started, and since when a first build has waited for one.
    private var factsTried: [String: Date] = [:]
    // By source and the key of the image as it was then, so a pull that brings a new copy gets its own boot at once.
    private var versionFactsTried: [String: Date] = [:]
    private var factsAwaited: [String: Date] = [:]
    private var factsTask: Task<Void, Never>?
    // The caches no build can reach while this config serves, said at start and again while it holds.
    private let unbuildable: @Sendable () -> [Unbuildable]
    private let unbuildableRepeat: TimeInterval
    private var unbuildableTask: Task<Void, Never>?

    static let defaultUnbuildableRepeat: TimeInterval = 21_600
    // What a build writes beside a first image, before one has been measured.
    static let firstImageBytes: Int64 = 20_000_000_000

    init(
        targets: [ToolCacheBuildTarget], source: TargetSource? = nil, environment: ToolCacheBuildEnvironment, root: URL, status: ToolCacheBuildStatus = .shared,
        elsewherePoll: TimeInterval = ToolCacheBuilds.defaultElsewherePoll, majorsPoll: TimeInterval = ToolCacheBuilds.defaultMajorsPoll,
        factsPoll: TimeInterval = ToolCacheBuilds.defaultFactsPoll, unbuildable: @escaping @Sendable () -> [Unbuildable] = { [] },
        unbuildableRepeat: TimeInterval = ToolCacheBuilds.defaultUnbuildableRepeat, mode: Mode = .serve
    ) {
        self.source = source
        self.mode = mode
        self.elsewherePoll = elsewherePoll
        self.majorsPoll = majorsPoll
        self.factsPoll = factsPoll
        self.unbuildable = unbuildable
        self.unbuildableRepeat = unbuildableRepeat
        var map: [String: Target] = [:]
        for target in targets where map[target.image] == nil {
            map[target.image] = Target(target: target)
        }
        self.targets = map
        order = targets.map(\.image).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        self.environment = environment
        suspension = mode == .serve ? environment.suspension : nil
        self.root = root
        self.status = status
    }

    var images: [String] {
        order
    }

    func phase(_ image: String) -> Phase? {
        targets[image]?.phase
    }

    // The scheduler's wake-up: a target that becomes ready may take a free slot in the next pass.
    func setOnReady(_ action: @escaping @Sendable () -> Void) {
        onReady = action
    }

    private var logger: Logger {
        environment.logger
    }

    private func log(_ level: LogLevel, _ line: String) {
        logger.log(level, "tool cache build: \(line)")
    }

    private func sayOnce(_ image: String, _ key: String, _ level: LogLevel, _ line: String) {
        guard targets[image]?.said.insert(key).inserted == true else {
            return
        }
        log(level, line)
    }

    private func cycle(_ target: ToolCacheBuildTarget) -> ToolCacheBuildCycle {
        let directory = ToolCacheGuard.directory(root: root, image: target.image)
        return ToolCacheBuildCycle(
            target: target,
            environment: environment,
            step: { step in
                guard var attempt = ToolCacheAttempt.read(directory), attempt.state == .running else {
                    return
                }
                attempt.step = step
                try? attempt.write(directory)
            },
            renaming: { newImage, inode in
                guard var attempt = ToolCacheAttempt.read(directory) else {
                    return
                }
                attempt.step = "rename"
                attempt.newImage = newImage
                attempt.newInode = inode
                try attempt.write(directory)
            },
            otherDownloads: { [weak self, image = target.image] in
                await self?.downloads(besides: image) ?? []
            }
        )
    }

    // What the cache's other images have ready in the downloads folder they share, or nil while one of them downloads.
    private func downloads(besides image: String) -> Set<String>? {
        let folder = ToolCacheFiles(image: image).downloads.standardizedFileURL
        var urls = Set<String>()
        for (other, state) in targets where other != image && ToolCacheFiles(image: other).downloads.standardizedFileURL == folder {
            if case .preparing = state.phase {
                return nil
            }
            urls.formUnion(state.prepared?.items.map(\.url) ?? [])
        }
        return urls
    }

    private var leftovers: ToolCacheLeftovers {
        ToolCacheLeftovers(root: root, tart: environment.tart, attachment: environment.attachment, logger: logger, now: environment.now)
    }

    // MARK: Starting and deciding

    func start() async {
        guard !started else {
            return
        }
        started = true
        let fingerprints = targets.mapValues(\.target.spec.fingerprint)
        await leftovers.cleanAll(listed: nil) { fingerprints[$0].map { .matching($0) } ?? .nothing }
        noteSuspended()
        sayUnbuildable()
        repeatUnbuildable()
        await decideAll()
    }

    private func repeatUnbuildable() {
        let repeatEvery = unbuildableRepeat
        unbuildableTask?.cancel()
        unbuildableTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(repeatEvery))
                guard !Task.isCancelled else {
                    return
                }
                await self?.sayUnbuildable()
            }
        }
    }

    // Under launchd the log is the only place an operator reads this, so it is said again while it holds.
    private func sayUnbuildable() {
        for found in unbuildable() {
            logger.log(found.isWarning ? .warning : .info, "\(found.text)")
        }
    }

    private func decideAll() async {
        refreshTargets()
        for image in order {
            await decide(image)
        }
        kickPrepare()
        scheduleTimer()
    }

    // Adds the images facts made known since, and drops those no served image needs any more while nothing is under way
    // for them. An image kept takes the target as it is now while it waits.
    func refreshTargets() {
        guard let source else {
            return
        }
        var fresh: [String] = []
        for target in source.targets() where !fresh.contains(target.image) {
            fresh.append(target.image)
            if targets[target.image] == nil {
                targets[target.image] = Target(target: target)
            } else if let state = targets[target.image], Self.settled(state) {
                targets[target.image]?.target = target
            }
        }
        let kept = order.filter { image in
            guard !fresh.contains(image), let state = targets[image] else {
                return false
            }
            if Self.settled(state) {
                targets[image] = nil
                return false
            }
            return true
        }
        order = fresh + kept
    }

    private static func settled(_ state: Target) -> Bool {
        switch state.phase {
        case .preparing, .ready, .building, .elsewhere:
            return false
        default:
            return state.held == nil && state.buildTask == nil && state.prepared == nil
        }
    }

    // The served Linux images whose facts sand does not know yet.
    var unknownLinuxSources: [Config.VMSource] {
        source?.unknownLinux().map(\.source) ?? []
    }

    private func lock(_ image: String) -> ToolCacheLock.Read {
        ToolCacheLock.read(ToolCacheFiles(image: image).lockFile)
    }

    private func directory(_ image: String) -> URL {
        ToolCacheGuard.directory(root: root, image: image)
    }

    // What one image needs now, from disk alone.
    private func decide(_ image: String) async {
        guard var state = targets[image] else {
            return
        }
        switch state.phase {
        case .preparing, .ready, .building:
            return
        default:
            break
        }
        let now = environment.now()
        let spec = state.target.spec
        let fingerprint = spec.fingerprint
        // The build a reload or a stop left suspended is wanted as it is, whatever the image in place says.
        if let record = ToolCacheBuildRecord.read(state.target.files.buildRecord), record.suspended, record.fingerprint == fingerprint {
            state.phase = .due("its build was suspended part way")
            targets[image] = state
            return
        }
        guard let identity = toolCacheFileIdentity(image) else {
            state.phase = backoff(image, fingerprint: fingerprint, now: now) ?? .due("missing")
            targets[image] = state
            return
        }
        let current: ToolCacheLock
        switch lock(image) {
        case .missing:
            state.phase = .operatorImage
            targets[image] = state
            sayOnce(image, "operator", .info, "\(image) was not built by sand (it has no lock file); sand uses it as it is and never replaces it")
            return
        case .unreadable(let reason):
            state.phase = .operatorImage
            targets[image] = state
            sayOnce(image, "unreadable", .warning, "cannot read \(ToolCacheFiles(image: image).lockFile) (\(reason)); sand uses \(image) as it is")
            return
        case .lock(let lock):
            current = lock
        }
        if current.image.inode != identity.inode {
            // Another process between its lock write and its rename: look again on the timer.
            if let attempt = ToolCacheAttempt.read(directory(image)), attempt.step == "rename", attempt.newInode == current.image.inode {
                state.phase = .elsewhere(attempt.pid)
                targets[image] = state
                return
            }
            state.phase = .replacedByHand
            targets[image] = state
            sayOnce(image, "replaced", .info, "\(image) is not the file its lock file describes, so it was replaced by hand; sand uses it as it is and never builds over it (delete it to have sand build it again)")
            return
        }
        if current.fingerprint != fingerprint {
            if current.writer.pid != getpid(), ToolCacheGuard.processStart(current.writer.pid) != nil, current.writer.config != environment.configPath {
                state.phase = .otherProcess(current.writer.pid)
                targets[image] = state
                sayOnce(image, "other-\(current.writer.pid)", .warning, "\(image) was built by another sand (pid \(current.writer.pid), \(current.writer.config ?? "another config")) with other settings; this process uses it and builds only once that sand has stopped")
                return
            }
            state.phase = backoff(image, fingerprint: fingerprint, now: now) ?? .due("config changed")
            targets[image] = state
            return
        }
        if let waiting = backoff(image, fingerprint: fingerprint, now: now) {
            state.phase = waiting
            targets[image] = state
            return
        }
        let recorded = current.majors ?? []
        let served = state.target.servedMajors(facts: environment.facts, detector: environment.guestDetector, recorded: recorded)
        if !served.isEmpty, Set(served) != Set(recorded) {
            targets[image] = state
            let added = served.filter { !recorded.contains($0) }
            let gone = recorded.filter { !served.contains($0) }
            let reason = added.isEmpty
                ? "macOS \(ToolCacheBuildCycle.majorsText(gone)) \(gone.count > 1 ? "are" : "is") no longer served"
                : "macOS \(ToolCacheBuildCycle.majorsText(added)) \(added.count > 1 ? "are" : "is") now served"
            await refreshCheck(image, lock: current, majors: served, because: reason)
            return
        }
        guard let seconds = spec.refresh.seconds else {
            state.phase = .idle(nextCheck: nil)
            targets[image] = state
            return
        }
        let due = current.checkedAt.addingTimeInterval(TimeInterval(seconds))
        guard now >= due else {
            state.phase = .idle(nextCheck: due)
            targets[image] = state
            return
        }
        targets[image] = state
        await refreshCheck(image, lock: current, majors: served.isEmpty ? recorded : served, because: nil)
    }

    // A failure of this config waits out its backoff; four at one step for one content key wait for either to change.
    private func backoff(_ image: String, fingerprint: String, now: Date) -> Phase? {
        guard mode == .serve, let attempt = ToolCacheAttempt.read(directory(image)), attempt.state == .failed, attempt.fingerprint == fingerprint,
              attempt.sandVersion == environment.sandVersion else {
            return nil
        }
        if let retryAt = attempt.retryAt, retryAt > now {
            return attempt.parked ? .parked : .waiting(until: retryAt)
        }
        return nil
    }

    // Resolution only, with no slot and no VM: a build is due only when it would install something else. A refresh
    // that finds nothing moves checkedAt; a change of the served macOS versions that adds nothing is recorded instead.
    private func refreshCheck(_ image: String, lock: ToolCacheLock, majors: [Int], because served: String?) async {
        guard let state = targets[image] else {
            return
        }
        let plan: ToolCachePlan
        do {
            plan = try await cycle(state.target).resolver().resolve(state.target.spec, majors: majors, minimums: lock.knownMinimums)
        } catch {
            let retry = (error as? ToolCacheFetchError)?.retryAfter
            recordFailure(image, step: "refresh check", reason: error.localizedDescription, retryAfter: retry, contentKey: nil)
            log(.warning, "refresh check of \(image) failed: \(error.localizedDescription); the image stays in use")
            return
        }
        if plan.contentKey == lock.contentKey {
            guard case .held(let held) = ToolCacheGuard.acquire(root: root, image: image) else {
                targets[image]?.phase = .idle(nextCheck: environment.now().addingTimeInterval(elsewherePoll))
                return
            }
            defer { held.release() }
            if case .lock(var fresh) = self.lock(image), fresh.contentKey == lock.contentKey {
                if let served {
                    fresh.majors = plan.majors
                    fresh.toolsets = Dictionary(uniqueKeysWithValues: plan.toolsets.map { (String($0.key), $0.value) })
                    log(.info, "\(image): \(served), which adds nothing to it")
                } else {
                    fresh.checkedAt = environment.now()
                }
                try? fresh.write(to: ToolCacheFiles(image: image).lockFile)
                let next = state.target.spec.refresh.seconds.map { fresh.checkedAt.addingTimeInterval(TimeInterval($0)) }
                targets[image]?.phase = .idle(nextCheck: next)
                if served == nil {
                    log(.info, "refresh check found nothing new; next check \(next.map { $0.formatted(.iso8601) } ?? "never")")
                }
            }
            return
        }
        if let served {
            targets[image]?.phase = .due(served)
            return
        }
        let changes = plan.changes(since: lock)
        targets[image]?.phase = .due("GitHub's list moved (\(changes.isEmpty ? "content changed" : changes.joined(separator: ", ")))")
    }

    // MARK: Preparing, one target at a time

    private func kickPrepare() {
        guard mode == .serve, prepareTask == nil, !draining, !held else {
            return
        }
        // No build can take a slot while this config serves, so its downloads would only wait; sand prepare builds it.
        let never = Set(unbuildable().map { "\($0.name) \($0.stem)" })
        guard let image = order.first(where: { image in
            guard case .due = targets[image]?.phase else {
                return false
            }
            if let spec = targets[image]?.target.spec, never.contains("\(spec.name) \(ToolCacheFiles(image: image).stem)") {
                let place = spec.platform == .macOS ? "no build can take a macOS slot" : "the warm runners leave its builder no room in the host budget"
                sayOnce(image, "unbuildable", .info, "\(image) is due, and \(place) while this config serves, so sand fetches nothing for it; sand prepare builds it while sand is stopped")
                return false
            }
            return !waitsForFacts(image)
        }) else {
            return
        }
        targets[image]?.basis = Self.basis(image)
        prepareTask = Task { [weak self] in
            await self?.prepare(image)
            await self?.prepareFinished()
        }
    }

    private func prepareFinished() {
        prepareTask = nil
        kickPrepare()
        scheduleTimer()
    }

    private func prepare(_ image: String) async {
        guard var state = targets[image], case .due(let reason) = state.phase else {
            return
        }
        let held: ToolCacheGuard
        switch ToolCacheGuard.acquire(root: root, image: image, now: environment.now()) {
        case .held(let guardHeld):
            held = guardHeld
        case .busy(let record):
            state.phase = .elsewhere(record?.pid)
            targets[image] = state
            sayOnce(image, "elsewhere-\(record?.pid ?? 0)", .info, "\(image) is being built by pid \(record.map { String($0.pid) } ?? "unknown"); this process waits for it")
            return
        case .failed(let why):
            recordFailure(image, step: "guard", reason: why, retryAfter: nil, contentKey: nil)
            return
        }
        // Another process may have built it while this one waited for the guard: then the files changed, and the
        // decision is made again from them.
        if Self.basis(image) != state.basis {
            state.phase = .idle(nextCheck: nil)
            targets[image] = state
            await decide(image)
            guard case .due = targets[image]?.phase else {
                held.release()
                return
            }
        }
        await leftovers.clean(image: image, listed: nil, keep: .matching(state.target.spec.fingerprint))
        log(.info, "\(image) is due: \(reason)")
        targets[image]?.phase = .preparing
        targets[image]?.held = held
        status.set(image, building: true)
        let fingerprint = state.target.spec.fingerprint
        var attempt = ToolCacheAttempt.read(directory(image)) ?? ToolCacheAttempt(image: image, state: .running, fingerprint: fingerprint, startedAt: environment.now(), pid: getpid(), builderVM: state.target.builderVM, step: "resolve")
        if attempt.fingerprint != fingerprint || attempt.sandVersion != environment.sandVersion {
            attempt.failures = 0
            attempt.parked = false
            attempt.contentKey = nil
        }
        let wasParked = attempt.parked
        let parkedKey = attempt.contentKey
        attempt.state = .running
        attempt.fingerprint = fingerprint
        attempt.startedAt = environment.now()
        attempt.pid = getpid()
        attempt.step = "resolve"
        attempt.reason = nil
        attempt.hint = nil
        attempt.newImage = nil
        attempt.newInode = nil
        attempt.writer = environment.writer
        attempt.sandVersion = environment.sandVersion
        try? attempt.write(directory(image))
        let previous: ToolCacheLock? = if case .lock(let lock) = lock(image) { lock } else { nil }
        let cycle = cycle(state.target)
        do {
            let prepared = try await cycle.prepare(previous: previous)
            if mode == .serve, wasParked, prepared.contentKey == parkedKey {
                cycle.discard(prepared)
                restoreParked(image)
                return
            }
            if let previous, previous.fingerprint == prepared.plan.fingerprint, previous.contentKey == prepared.contentKey,
               toolCacheFileIdentity(image)?.inode == previous.image.inode {
                cycle.discard(prepared)
                await keep(image, lock: previous, plan: prepared.plan)
                return
            }
            guard !draining, !Task.isCancelled else {
                cycle.discard(prepared)
                cancelled(image, reason: "the drain")
                return
            }
            targets[image]?.prepared = prepared
            targets[image]?.phase = .ready
            onReady()
        } catch is CancellationError {
            cancelled(image, reason: "the stop")
        } catch let failure as ToolCacheBuildFailure {
            recordFailure(image, step: failure.step, reason: failure.reason, retryAfter: failure.retryAfter, contentKey: nil, hint: failure.hint)
        } catch {
            recordFailure(image, step: "resolve", reason: error.localizedDescription, retryAfter: nil, contentKey: nil)
        }
    }

    // A refresh check cannot know the minimum macOS of a version that is new since the last build, so such a version
    // makes the build due; once its download shows that no served macOS runs it, the image already holds what a build
    // would install, and only the lock file learns what changed.
    private func keep(_ image: String, lock: ToolCacheLock, plan: ToolCachePlan) async {
        var lock = lock
        let builderSkips = lock.skipped.filter { skip in
            !plan.skipped.contains { $0.what == skip.what } && plan.tools.contains { "\($0.tool.title) \($0.version)" == skip.what }
        }
        lock.skipped = plan.skipped + builderSkips
        lock.majors = plan.majors
        lock.toolsets = Dictionary(uniqueKeysWithValues: plan.toolsets.map { (String($0.key), $0.value) })
        for index in lock.tools.indices {
            if let tool = plan.tools.first(where: { $0.tool == lock.tools[index].tool && $0.version == lock.tools[index].version }) {
                lock.tools[index].calledForBy = tool.calledForBy
            }
        }
        lock.checkedAt = environment.now()
        let files = ToolCacheFiles(image: image)
        try? lock.write(to: files.lockFile)
        try? ToolCacheAttempt.remove(directory(image))
        if let stopped = ToolCacheBuildRecord.read(files.buildRecord) {
            await discard(stopped, of: image)
        }
        releaseGuard(image)
        let next = targets[image]?.target.spec.refresh.seconds.map { lock.checkedAt.addingTimeInterval(TimeInterval($0)) }
        targets[image]?.phase = .idle(nextCheck: next)
        log(.info, "\(image) already holds what a build would install now, so it is not built again; next check \(next.map { $0.formatted(.iso8601) } ?? "never")")
    }

    private func restoreParked(_ image: String) {
        guard var attempt = ToolCacheAttempt.read(directory(image)) else {
            return
        }
        attempt.state = .failed
        attempt.retryAt = environment.now().addingTimeInterval(ToolCacheAttempt.backoff(failures: ToolCacheAttempt.parkAfter + 1))
        try? attempt.write(directory(image))
        releaseGuard(image)
        targets[image]?.phase = .parked
        log(.info, "\(image) keeps failing \(ToolCacheBuildFailure.phrase(attempt.step)) and GitHub's list has not moved; the next try waits for a change")
    }

    // MARK: Facts boots

    // A first build waits for a facts boot of each image that takes the cache and whose macOS version sand does not
    // know, so the image holds what every served macOS calls for from the start. An image only warm runners serve is
    // not waited for, since its runner's first boot finds that out. A boot that failed is not tried again within the
    // hour, an image no facts boot reaches is not waited for longer, and the build then goes ahead with what is known.
    private func factsWanted(_ image: String) -> [Config.VMSource] {
        guard let state = targets[image], state.target.spec.platform == .macOS, environment.facts != nil, toolCacheFileIdentity(image) == nil else {
            return []
        }
        let now = environment.now()
        return state.target.majors(facts: environment.facts, detector: environment.guestDetector).compactMap { served in
            let key = served.source.resolvedSource
            guard served.major == nil, !state.target.warmSources.contains(key) else {
                return nil
            }
            if let tried = factsTried[key] {
                return now.timeIntervalSince(tried) >= Self.factsRetry ? served.source : nil
            }
            let since = factsAwaited[key] ?? now
            factsAwaited[key] = since
            return now.timeIntervalSince(since) < Self.factsRetry ? served.source : nil
        }
    }

    // A first build also needs the macOS version of at least one image it serves.
    private func waitsForFacts(_ image: String) -> Bool {
        guard !factsWanted(image).isEmpty else {
            guard let state = targets[image], state.target.spec.platform == .macOS, environment.facts != nil, toolCacheFileIdentity(image) == nil else {
                return false
            }
            return !state.target.majors(facts: environment.facts, detector: environment.guestDetector).contains { $0.major != nil }
        }
        return true
    }

    // Then each served Linux image whose facts are not known, which no target can name until they are, unless only warm
    // runners serve it or its facts boot failed within the hour.
    var factsWanted: [Config.VMSource] {
        guard !draining, !held else {
            return []
        }
        var wanted: [Config.VMSource] = []
        for image in order {
            guard case .due = targets[image]?.phase else {
                continue
            }
            for source in factsWanted(image) where !wanted.contains(where: { $0.resolvedSource == source.resolvedSource }) {
                wanted.append(source)
            }
        }
        let now = environment.now()
        for (source, warmOnly) in source?.unknownLinux() ?? [] where !warmOnly && !wanted.contains(where: { $0.resolvedSource == source.resolvedSource }) {
            if let tried = factsTried[source.resolvedSource], now.timeIntervalSince(tried) < Self.factsRetry {
                continue
            }
            wanted.append(source)
        }
        return wanted
    }

    // The images whose version label a queued job waits for, unless a facts boot of that copy ran within the hour: a VM
    // of the image that boots for any reason reads its system as well.
    func versionFactsWanted(_ sources: [Config.VMSource]) -> [Config.VMSource] {
        guard !draining, !held else {
            return []
        }
        let now = environment.now()
        return sources.filter { source in
            versionFactsTried[versionKey(source)].map { now.timeIntervalSince($0) >= Self.factsRetry } ?? true
        }
    }

    private func versionKey(_ source: Config.VMSource) -> String {
        "\(source.resolvedSource) \(ImageFactsStore.key(for: source, detector: environment.guestDetector) ?? "")"
    }

    // Boots a clone of the base's image in a slot the scheduler found free, reads its facts, and deletes it.
    func factsBoot(base: Config.RunnerConfig) async {
        guard !draining else {
            return
        }
        factsTried[base.vm.source.resolvedSource] = environment.now()
        versionFactsTried[versionKey(base.vm.source)] = environment.now()
        factsAwaited[base.vm.source.resolvedSource] = nil
        let boot = ImageFactsBoot(environment: environment, root: root)
        let task = Task<Void, Never> {
            _ = await boot.run(base: base)
        }
        factsTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        factsTask = nil
        // A Linux image's facts can make images of its Ubuntu known.
        let known = order
        refreshTargets()
        for image in order where !known.contains(image) {
            await decide(image)
        }
        kickPrepare()
        scheduleTimer()
    }

    // MARK: Claims

    // A free slot the scheduler found, for a target whose host work is done.
    func claim(image: String, by holder: String) -> Claim? {
        guard !draining, !held, var state = targets[image], state.phase == .ready, let prepared = state.prepared else {
            return nil
        }
        state.phase = .building(holder)
        state.prepared = nil
        state.held?.builderStarts()
        state.control = suspension == nil ? nil : ToolCacheSuspendControl()
        targets[image] = state
        return Claim(image: image, prepared: prepared)
    }

    var readyImages: [String] {
        order.filter { targets[$0]?.phase == .ready }
    }

    func control(_ image: String) -> ToolCacheSuspendControl? {
        targets[image]?.control
    }

    // Whether another sand holds the probe of this key now.
    nonisolated func probedElsewhere(base: Config.RunnerConfig, key: ToolCacheSuspension.Key) -> Bool {
        guard let held = ImageFactsBootLock.acquire(root: root, vm: ToolCacheSuspension.Probe.vmName(key, source: base.vm.source.resolvedSource)) else {
            return true
        }
        held.release()
        return false
    }

    // An image whose builder an earlier sand left suspended, on its way to be resumed: no other build starts first.
    var suspendedImages: [String] {
        order.filter { image in
            switch targets[image]?.phase {
            case .due, .preparing, .ready:
                return ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord)?.suspended == true
            default:
                return false
            }
        }
    }

    // Proves suspension for a key on a throwaway clone of the base, in a place the placer found free.
    func probe(base: Config.RunnerConfig, key: ToolCacheSuspension.Key) async {
        guard let suspension, !draining, !held else {
            return
        }
        let probe = ToolCacheSuspension.Probe(environment: environment, setup: suspension, root: root)
        let task = Task<Void, Never> {
            await probe.run(base: base, key: key)
        }
        factsTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        factsTask = nil
    }

    // The images a ready build may boot its builder from: those of the macOS major it is built on, or, when none is
    // known to be of it, those whose major is not known yet; never one known to run another. Images whose facts say
    // the builder's sudo works come first, then those not known, each in config order.
    func baseSources(_ image: String) -> [String] {
        guard let state = targets[image], let prepared = state.prepared else {
            return []
        }
        // A Linux image's sources are the served images of its Ubuntu whose facts say sudo works.
        guard let base = prepared.baseMajor else {
            return state.target.sources.map(\.resolvedSource)
        }
        let served = state.target.majors(facts: environment.facts, detector: environment.guestDetector)
        let matching = served.filter { $0.major == base }
        let candidates = matching.isEmpty ? served.filter { $0.major == nil } : matching
        return (candidates.filter { $0.sudo == true } + candidates.filter { $0.sudo == nil } + candidates.filter { $0.sudo == false }).map(\.source.resolvedSource)
    }

    func spec(_ image: String) -> ToolCacheBuildSpec? {
        targets[image]?.target.spec
    }

    nonisolated func isFirstBuild(_ image: String) -> Bool {
        toolCacheFileIdentity(image) == nil
    }

    // What a build must find free on its image's volume before it starts: room for what it writes, which is the image
    // it replaces, or 20 GB for a first one, and the builder's memory, which a suspend writes to disk; and above that 10
    // GB, or host.disk.reserve when that is more. The downloads are on disk by now.
    struct Space: Sendable, Equatable {
        let imageBytes: Int64
        let memoryBytes: Int64
        let spareBytes: Int64
        let freeBytes: Int64?
        let volume: String
        // Where the build writes its image, as `<folder>/<newImagePrefix><token>.<ext>`.
        let folder: URL
        let newImagePrefix: String

        var holdBytes: Int64 {
            imageBytes + memoryBytes
        }

        var needBytes: Int64 {
            holdBytes + spareBytes
        }

        var fits: Bool {
            freeBytes.map { $0 >= needBytes } ?? true
        }
    }

    func space(_ image: String, builderMb: Int) -> Space {
        var info = stat()
        let written = stat(image, &info) == 0 ? Int64(info.st_blocks) * 512 : Self.firstImageBytes
        let files = ToolCacheFiles(image: image)
        let folder = files.folder
        let volume = SystemDiskReading().volumePath(of: folder) ?? folder.path
        return Space(
            imageBytes: written,
            memoryBytes: Int64(builderMb) * 1_048_576,
            spareBytes: max(environment.limits.margin, environment.diskReserve),
            freeBytes: environment.capacity(folder),
            volume: volume,
            folder: folder,
            newImagePrefix: "\(files.stem).new-"
        )
    }

    // Never throws: a failed build is recorded and backs off, and the slot goes back to serving.
    func build(_ claim: Claim, base: Config.RunnerConfig, slot: String) async {
        guard targets[claim.image] != nil else {
            return
        }
        var cycle = cycle(claim.prepared.target)
        cycle.control = targets[claim.image]?.control
        targets[claim.image]?.base = base.vm.source.resolvedSource
        targets[claim.image]?.claimedAt = environment.clock()
        countSuspendedWait(claim.image)
        // A claim taken before a drain began reaches here after it: the drain does not wait for a whole build.
        guard !draining else {
            cycle.discard(claim.prepared)
            cancelled(claim.image, reason: nil)
            return
        }
        let task = Task<Void, Never> { [weak self] in
            do {
                let lock = try await cycle.build(claim.prepared, base: base, slot: slot)
                await self?.succeeded(claim.image, lock: lock)
            } catch is CancellationError {
                await self?.cancelled(claim.image, reason: nil)
            } catch let stopped as ToolCacheBuildStopped {
                await self?.stoppedPartWay(claim.image, stopped)
            } catch let failure as ToolCacheBuildFailure {
                await self?.recordFailure(claim.image, step: failure.step, reason: failure.reason, retryAfter: failure.retryAfter, contentKey: claim.prepared.contentKey, hint: failure.hint)
            } catch {
                await self?.recordFailure(claim.image, step: "build", reason: error.localizedDescription, retryAfter: nil, contentKey: claim.prepared.contentKey)
            }
        }
        targets[claim.image]?.buildTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        targets[claim.image]?.buildTask = nil
        targets[claim.image]?.control = nil
        targets[claim.image]?.base = nil
        targets[claim.image]?.claimedAt = nil
        scheduleTimer()
        kickPrepare()
    }

    // After a suspend or a resume that failed: no failure and no backoff, and the next build picks it up from its record.
    private func stoppedPartWay(_ image: String, _ stopped: ToolCacheBuildStopped) {
        cancelAttempt(image, stopped: stopped)
        releaseGuard(image)
        targets[image]?.phase = .due("stopped part way")
    }

    private func cancelAttempt(_ image: String, stopped: ToolCacheBuildStopped? = nil) {
        if var attempt = ToolCacheAttempt.read(directory(image)), attempt.state == .running {
            attempt.state = .cancelled
            attempt.retryAt = nil
            attempt.newImage = nil
            attempt.newInode = nil
            attempt.reason = stopped?.reason
            attempt.hint = stopped?.hint
            try? attempt.write(directory(image))
        }
    }

    // A suspended build that was stopped part way.
    struct Stopped: Sendable, Equatable {
        let name: String
        let platform: ToolCachePlatform
    }

    // Each suspended build of this process that `stops` names, by its platform and the image its builder boots from,
    // stops part way, the one in a place and one an earlier sand left: its builder goes with its saved state, and its
    // new image and build record stay for the next build to pick up, as after a stop of a running build, with no
    // backoff. Returns the builds it stopped.
    func stopSuspended(where stops: @Sendable (ToolCachePlatform, _ base: String) -> Bool) async -> [Stopped] {
        var stopped: [Stopped] = []
        for image in order {
            guard let state = targets[image] else {
                continue
            }
            let build = Stopped(name: state.target.spec.name, platform: state.target.spec.platform)
            if let task = state.buildTask {
                guard let control = state.control, stops(build.platform, state.base ?? "") else {
                    continue
                }
                let first = control.stopSuspended()
                if first || control.stopRequested {
                    await task.value
                }
                if first {
                    stopped.append(build)
                }
                continue
            }
            if case .building = state.phase {
                continue
            }
            guard let record = ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord), record.suspended, stops(build.platform, record.base) else {
                continue
            }
            if await stopLeftSuspended(image) {
                stopped.append(build)
            }
        }
        return stopped
    }

    private func stopLeftSuspended(_ image: String) async -> Bool {
        let files = ToolCacheFiles(image: image)
        guard var record = ToolCacheBuildRecord.read(files.buildRecord), record.suspended else {
            return false
        }
        var taken: ToolCacheGuard?
        if targets[image]?.held == nil {
            guard case .held(let held) = ToolCacheGuard.acquire(root: root, image: image, now: environment.now()) else {
                return false
            }
            taken = held
        }
        defer { taken?.release() }
        do {
            try await environment.tart.delete(name: record.builderVM)
        } catch {
            guard (try? await environment.tart.status(name: record.builderVM)) == .missing else {
                logger.warning("tool cache build of \(targets[image]?.target.spec.name ?? image): cannot delete its suspended builder \(record.builderVM): \(error.localizedDescription)")
                return false
            }
        }
        if let share = record.share.map(URL.init(fileURLWithPath:)), share.deletingLastPathComponent().standardizedFileURL == files.folder.standardizedFileURL,
           files.isShare(share.lastPathComponent) {
            try? FileManager.default.removeItem(at: share)
        }
        addSuspended(image, until: environment.now())
        record = ToolCacheBuildRecord.read(files.buildRecord) ?? record
        record.suspended = false
        record.suspendedAt = nil
        try? record.write(to: files.buildRecord)
        cancelAttempt(image)
        switch targets[image]?.phase {
        case .preparing, .ready:
            break
        default:
            targets[image]?.phase = .due("stopped part way")
        }
        return true
    }

    private func succeeded(_ image: String, lock: ToolCacheLock) {
        try? ToolCacheAttempt.remove(directory(image))
        releaseGuard(image)
        let next = targets[image]?.target.spec.refresh.seconds.map { lock.checkedAt.addingTimeInterval(TimeInterval($0)) }
        targets[image]?.phase = .idle(nextCheck: next)
    }

    private func releaseGuard(_ image: String) {
        targets[image]?.held?.release()
        targets[image]?.held = nil
        status.set(image, building: false)
    }

    private func recordFailure(_ image: String, step: String, reason: String, retryAfter: Date?, contentKey: String?, hint: String? = nil) {
        guard let state = targets[image] else {
            return
        }
        let now = environment.now()
        let fingerprint = state.target.spec.fingerprint
        var attempt = ToolCacheAttempt.read(directory(image)) ?? ToolCacheAttempt(image: image, state: .failed, fingerprint: fingerprint, startedAt: now, pid: getpid(), builderVM: state.target.builderVM, step: step)
        let counts = attempt.fingerprint == fingerprint && attempt.sandVersion == environment.sandVersion
        let sameFailure = counts && attempt.step == step && (contentKey == nil || attempt.contentKey == contentKey)
        attempt.failures = counts ? attempt.failures + 1 : 1
        attempt.fingerprint = fingerprint
        attempt.sandVersion = environment.sandVersion
        attempt.state = .failed
        attempt.step = step
        attempt.reason = reason
        attempt.contentKey = contentKey ?? attempt.contentKey
        attempt.writer = environment.writer
        attempt.newImage = nil
        attempt.newInode = nil
        attempt.parked = sameFailure && contentKey != nil && attempt.failures >= ToolCacheAttempt.parkAfter
        var retryAt = now.addingTimeInterval(ToolCacheAttempt.backoff(failures: attempt.failures))
        if let retryAfter, retryAfter > retryAt {
            retryAt = retryAfter
        }
        attempt.retryAt = retryAt
        try? attempt.write(directory(image))
        if attempt.parked, let kept = ToolCacheBuildRecord.read(state.target.files.buildRecord), kept.sealImage != nil {
            removeFiles(of: kept, image: image)
            log(.info, "\(kept.newImage) and its build record are removed, since sand tries this build again only once GitHub's list or the config changes, and then from an empty image")
        }
        targets[image]?.prepared.map { cycle(state.target).discard($0) }
        targets[image]?.prepared = nil
        releaseGuard(image)
        targets[image]?.phase = attempt.parked ? .parked : .waiting(until: retryAt)
        var line = "tool cache build \(ToolCacheBuildFailure.failed(step)): \(reason); \(state.target.spec.platform.title) VMs keep running without a new tool cache (the current image stays if there is one); next try at \(retryAt.formatted(.iso8601))"
        if let hint {
            line += ". To make the empty image once in a terminal: \(hint); sand then clones it and never runs diskutil"
        }
        logger.warning("\(line)")
    }

    private func cancelled(_ image: String, reason: String?) {
        guard targets[image] != nil else {
            return
        }
        cancelAttempt(image)
        if let prepared = targets[image]?.prepared, let target = targets[image]?.target {
            cycle(target).discard(prepared)
        }
        targets[image]?.prepared = nil
        releaseGuard(image)
        targets[image]?.phase = .due("cancelled")
        if let reason {
            log(.info, "cancelled for \(reason); it starts again after the restart if still due")
        }
    }

    // MARK: sand prepare

    // What a start of sand run cleans: every image's leftovers, a record of this config's build kept for the pick-up.
    func cleanForPrepare() async {
        started = true
        let fingerprints = targets.mapValues(\.target.spec.fingerprint)
        await leftovers.cleanAll(listed: nil) { fingerprints[$0].map { .matching($0) } ?? .nothing }
    }

    // Decides one image from disk and, when it is due, does its host work at once. Returns the phase it ends in:
    // ready to build, in place, or failed.
    func prepareNow(_ image: String) async -> Phase? {
        guard mode == .prepare, targets[image] != nil else {
            return nil
        }
        targets[image]?.phase = .idle(nextCheck: nil)
        await decide(image)
        if case .due = targets[image]?.phase {
            targets[image]?.basis = Self.basis(image)
            await prepare(image)
        }
        return targets[image]?.phase
    }

    // The served images a build of this macOS image draws its macOS versions from whose version sand does not know.
    func unknownSources(_ image: String) -> [Config.VMSource] {
        guard let state = targets[image], state.target.spec.platform == .macOS else {
            return []
        }
        return state.target.majors(facts: environment.facts, detector: environment.guestDetector).filter { $0.major == nil }.map(\.source)
    }

    // A prepared image that prepare does not build after all: its share goes, and its attempt is cancelled.
    func abandon(_ image: String) {
        cancelled(image, reason: nil)
    }

    // MARK: Draining and stopping

    // A build is optional work, and a drain takes no new jobs, so a build is stopped part way at once rather than waited
    // for. A drain to stop suspends a build that can be suspended now instead, for the next start to resume, and the
    // drain waits for that suspend.
    func cancelAll(reason: String, suspend: Bool = false) async {
        draining = true
        held = false
        factsTask?.cancel()
        unbuildableTask?.cancel()
        unbuildableTask = nil
        let preparing = prepareTask
        preparing?.cancel()
        var cancelledAny = preparing != nil
        var settlingImage: String?
        for image in order {
            guard let task = targets[image]?.buildTask else {
                continue
            }
            if suspend, settling == nil, let state = targets[image], let control = state.control, !control.isSuspended, control.blocker == nil || control.hasRequest {
                settlingImage = image
                settle(image, name: state.target.spec.name, control: control, task: task)
                continue
            }
            task.cancel()
            cancelledAny = true
        }
        await preparing?.value
        for image in order where image != settlingImage {
            await targets[image]?.buildTask?.value
            if targets[image]?.phase == .ready {
                cancelled(image, reason: nil)
                cancelledAny = true
            }
        }
        countSuspendedUntilNow()
        timer?.cancel()
        timer = nil
        if cancelledAny {
            log(.info, "cancelled for \(reason); it starts again after the restart if still due")
        }
    }

    private func settle(_ image: String, name: String, control: ToolCacheSuspendControl, task: Task<Void, Never>) {
        logger.info("drain to stop: suspending the tool cache build of \(name); the next start resumes it")
        let limit = environment.limits.drainSuspend
        let logger = logger
        settling = Task { [weak self] in
            // A suspend another request began, for a job or for a reload, is waited for, and a refusal that comes and
            // goes is asked again.
            let answer = try? await runWithTimeout(limit) {
                var answer = await control.requestSuspend()
                while answer == .refused(ToolCacheSuspendControl.underWay) || answer.isNotNow, !control.isSuspended {
                    try await Task.sleep(for: .milliseconds(100))
                    answer = await control.requestSuspend()
                }
                return control.isSuspended ? .suspended(running: 0) : answer
            }
            let refusal: String? = switch answer {
            case .suspended: nil
            case .refused(let why), .notNow(let why), .stopped(let why): why
            case nil: "no answer within \(DoctorJobs.describe(.seconds(Int(limit))))"
            }
            // A build that ended meanwhile, or that a stop now ended, was not stopped for want of a suspend.
            if let refusal, !control.hasEnded {
                logger.info("drain to stop: the tool cache build of \(name) could not be suspended (\(refusal)), so sand stops it part way; the next start picks it up from its record")
            }
            task.cancel()
            await task.value
            await self?.settled()
        }
    }

    private func settled() {
        settling = nil
    }

    // A drain to stop waits while a build is being suspended for it.
    var suspending: Int {
        settling == nil ? 0 : 1
    }

    // A reload that is called off serves again, and builds again.
    func endDrain() async {
        guard draining else {
            return
        }
        draining = false
        noteSuspended()
        repeatUnbuildable()
        await decideAll()
    }

    // MARK: A reload during a build

    // The build that holds a place now, as a reload weighs it.
    struct InSlot: Sendable, Equatable {
        let image: String
        let name: String
        let fingerprint: String
        // The image the builder boots from.
        let base: String
        // Seconds the builder has run, without the time it was suspended, and the limit those count toward.
        let running: Double
        let limit: TimeInterval
        let suspended: Bool
        // A suspend asked for is under way.
        let suspending: Bool
        // Why it cannot be suspended now, or nil when it can.
        let blocker: String?
        var platform: ToolCachePlatform = .macOS
    }

    func inSlot() -> InSlot? {
        for image in order {
            guard let state = targets[image], case .building = state.phase else {
                continue
            }
            let control = state.control
            let wall = state.claimedAt.map { ToolCacheBuildCycle.seconds(environment.clock() - $0) } ?? 0
            return InSlot(
                image: image, name: state.target.spec.name, fingerprint: state.target.spec.fingerprint, base: state.base ?? "",
                running: control?.runningSeconds ?? wall, limit: state.target.spec.buildTimeout, suspended: control?.isSuspended == true,
                suspending: control?.hasRequest == true, blocker: control.map(\.blocker) ?? ToolCacheBuildPlacer.noSuspension, platform: state.target.spec.platform
            )
        }
        return nil
    }

    func hold() {
        held = true
    }

    // What asked the build in a place to suspend no longer waits for it.
    func noRequestWaits() {
        guard let image = inSlot()?.image else {
            return
        }
        targets[image]?.control?.noRequestWaits()
    }

    // Why a build of this cache stopped part way now starts again from an empty image, or nil when it is picked up:
    // once the builder that ran the steps or the script ended, only the sealing is left.
    func startsAgain(_ name: String) -> String? {
        guard let (image, state) = targets.first(where: { $0.value.target.spec.name == name }), let reason = state.target.spec.halfWritten else {
            return nil
        }
        return ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord)?.sealerVM == nil ? reason : nil
    }

    func releaseHold() {
        guard held else {
            return
        }
        held = false
        kickPrepare()
        scheduleTimer()
        if !readyImages.isEmpty {
            onReady()
        }
    }

    // A suspended build is not resumed while a reload or a drain is under way.
    var mayResume: Bool {
        !held && !draining
    }

    func suspendInSlot() async -> ToolCacheSuspendControl.Answer {
        guard let image = inSlot()?.image, let control = targets[image]?.control else {
            return .refused(ToolCacheBuildPlacer.noSuspension)
        }
        return await control.requestSuspend()
    }

    // Stops the build under way part way, keeping its image and record for the next build to pick up, a suspended one
    // with its builder's saved state gone; or, for a build the config no longer wants as it is, removes them with the
    // builder, suspended or not.
    func stopInSlot(discard: Bool) async {
        guard let image = inSlot()?.image, let task = targets[image]?.buildTask else {
            return
        }
        if !discard, let control = targets[image]?.control, control.stopSuspended() || control.stopRequested {
            await task.value
            return
        }
        task.cancel()
        await task.value
        guard discard, case .held(let held) = ToolCacheGuard.acquire(root: root, image: image, now: environment.now()) else {
            return
        }
        await leftovers.clean(image: image, listed: nil, keep: .nothing)
        held.release()
    }

    // How a build that held a place ended, for the reload that waited for it.
    func ended(_ image: String) -> String {
        switch targets[image]?.phase {
        case .idle:
            if case .lock(let lock) = lock(image), let seconds = lock.runningSeconds {
                return "done in \(DoctorJobs.describe(.seconds(Int(seconds))))"
            }
            return "done"
        case .waiting, .parked:
            return "failed"
        case .due:
            return "stopped part way"
        default:
            return "ended"
        }
    }

    // MARK: A builder an earlier sand left suspended

    private func noteSuspended() {
        guard mode == .serve else {
            return
        }
        let now = environment.now()
        for image in order where suspendedSince[image] == nil && ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord)?.suspended == true {
            suspendedSince[image] = now
        }
    }

    private func addSuspended(_ image: String, until now: Date) {
        guard let since = suspendedSince.removeValue(forKey: image) else {
            return
        }
        let path = ToolCacheFiles(image: image).buildRecord
        guard var record = ToolCacheBuildRecord.read(path), record.suspended else {
            return
        }
        record.suspendedSeconds += max(0, now.timeIntervalSince(since))
        try? record.write(to: path)
    }

    // The build takes the time over from here, as it does for a pause of its own.
    private func countSuspendedWait(_ image: String) {
        addSuspended(image, until: environment.now())
    }

    // A stop adds the pause so far and leaves the builder suspended for the next start.
    private func countSuspendedUntilNow() {
        let now = environment.now()
        for image in Array(suspendedSince.keys) {
            addSuspended(image, until: now)
        }
    }

    // A build that is not picked up: its builder, suspended or not, its half-built image, its share and its record go.
    private func discard(_ record: ToolCacheBuildRecord, of image: String) async {
        try? await environment.tart.delete(name: ToolCacheBuildSpec.builderVM(image: image))
        removeFiles(of: record, image: image)
    }

    private func removeFiles(of record: ToolCacheBuildRecord, image: String) {
        let files = ToolCacheFiles(image: image)
        let newImage = URL(fileURLWithPath: record.newImage)
        if newImage.deletingLastPathComponent().standardizedFileURL == files.folder.standardizedFileURL, files.isNewImage(newImage.lastPathComponent) {
            unlink(record.newImage)
        }
        if let share = record.share.map(URL.init(fileURLWithPath:)), share.deletingLastPathComponent().standardizedFileURL == files.folder.standardizedFileURL,
           files.isShare(share.lastPathComponent) {
            try? FileManager.default.removeItem(at: share)
        }
        ToolCacheBuildRecord.remove(files.buildRecord)
    }

    private func suspendedDeadline(_ image: String) -> Date? {
        guard let since = suspendedSince[image], let record = ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord), record.suspended else {
            return nil
        }
        return since.addingTimeInterval(ToolCacheSuspension.totalLimit - record.suspendedSeconds)
    }

    // At every pass of the placer: a builder that stays suspended past 24 hours in all while sand serves goes with its
    // saved state, its half-built image and its record, and the build backs off like a failure, as a build's own pause does.
    func endLongSuspensions() async {
        let now = environment.now()
        for image in order {
            guard let deadline = suspendedDeadline(image), now > deadline else {
                continue
            }
            switch targets[image]?.phase {
            case .building, .preparing:
                continue
            default:
                break
            }
            if targets[image]?.held == nil {
                guard case .held(let taken) = ToolCacheGuard.acquire(root: root, image: image, now: now) else {
                    continue
                }
                targets[image]?.held = taken
            }
            suspendedSince[image] = nil
            if let record = ToolCacheBuildRecord.read(ToolCacheFiles(image: image).buildRecord) {
                await discard(record, of: image)
            }
            if let target = targets[image]?.target {
                logger.warning("tool cache build of \(target.spec.name) (\(target.files.stem)) has been suspended for more than 24 hours in all, so sand ends it; this Mac had too little idle time for it. It is tried again after the usual backoff, and sand prepare builds it while sand is stopped")
            }
            recordFailure(image, step: "suspended", reason: "suspended for more than 24 hours in all", retryAfter: nil, contentKey: nil)
        }
    }

    // MARK: The timer

    private func scheduleTimer() {
        timer?.cancel()
        timer = nil
        guard mode == .serve, !draining else {
            return
        }
        let now = environment.now()
        var wake: Date?
        for image in order {
            let at: Date?
            switch targets[image]?.phase {
            case .idle(let next):
                at = min(next ?? .distantFuture, now.addingTimeInterval(majorsPoll))
            case .waiting(let until):
                at = until
            case .parked:
                at = (ToolCacheAttempt.read(directory(image))?.retryAt) ?? now.addingTimeInterval(ToolCacheAttempt.backoff(failures: 5))
            case .elsewhere, .otherProcess:
                at = now.addingTimeInterval(elsewherePoll)
            case .due where prepareTask == nil && waitsForFacts(image):
                at = now.addingTimeInterval(factsPoll)
            default:
                at = nil
            }
            if let at {
                wake = min(wake ?? at, at)
            }
        }
        // A Linux VM's own boot can find out its image's facts too, which makes its images known.
        if source?.unknownLinux().isEmpty == false {
            let at = now.addingTimeInterval(factsPoll)
            wake = min(wake ?? at, at)
        }
        guard let wake else {
            return
        }
        let delay = max(0.05, wake.timeIntervalSince(now))
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else {
                return
            }
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timer = nil
        for image in order {
            if case .elsewhere = targets[image]?.phase {
                targets[image]?.phase = .idle(nextCheck: nil)
            }
            if case .otherProcess = targets[image]?.phase {
                targets[image]?.phase = .idle(nextCheck: nil)
            }
            if case .parked = targets[image]?.phase, let attempt = ToolCacheAttempt.read(directory(image)), let retryAt = attempt.retryAt, retryAt <= environment.now() {
                targets[image]?.phase = .due("a retry of a build that kept failing")
            }
        }
        await decideAll()
        if !readyImages.isEmpty {
            onReady()
        }
    }

    // MARK: Words for the first half

    func statusLine(_ image: String) -> String? {
        switch targets[image]?.phase {
        case .due, .preparing, .ready, .building, .elsewhere:
            return "the image is being built"
        default:
            return nil
        }
    }
}

extension ToolCacheBuilds {
    // The targets of the served on-demand routes and warm runners of a config.
    static func targets(
        config: Config, only: [String], guest: @escaping @Sendable (Config.VM) -> GuestOS?, facts: ImageFactsStore? = nil, detector: GuestOSDetector? = nil,
        token: (Config.Provisioner.GitHub) -> (@Sendable () async throws -> String?)?
    ) -> [ToolCacheBuildTarget] {
        let (vms, warm) = served(config: config, only: only, guest: guest)
        return targets(vms: vms, warm: warm, guest: guest, facts: facts, detector: detector, token: token)
    }

    // The VMs of the served on-demand routes, then those of the warm runners.
    static func served(config: Config, only: [String], guest: @escaping @Sendable (Config.VM) -> GuestOS?) -> (vms: [VMEntry], warm: [VMEntry]) {
        let served = ((try? ScheduledRoute.routes(config: config, only: only, guest: guest)) ?? []).filter(\.served)
        let vms = served.filter(\.onDemand).map { ($0.runnerConfig.vm, $0.runnerConfig.provisioner.github) }
        let warm = RunPlan(config: config, only: only, guest: guest).warm.map { ($0.config.vm, $0.config.provisioner.github) }
        return (vms, warm)
    }

    typealias VMEntry = (vm: Config.VM, github: Config.Provisioner.GitHub?)

    // The images of served routes whose version label sand does not know yet, or knows only from the copy before the
    // last pull, each once. A route whose labels switch the version off needs none.
    static func unknownVersions(
        config: Config, only: [String], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector?
    ) -> [Config.VMSource] {
        guard let facts, let detector else {
            return []
        }
        let types = config.resolvedRunnerTypes
        var found: [Config.VMSource] = []
        for route in config.routes(guest: guest, version: { facts.routeVersion($0, guest: $1, detector: detector) }) where Config.serves(route.name, only: only) {
            guard route.labels.keepsVersion, !route.version.isRead, let vm = types[route.source.type].vm, !found.contains(where: { $0.resolvedSource == vm.source.resolvedSource }) else {
                continue
            }
            found.append(vm.source)
        }
        return found
    }

    // The image a VM of this config clones: macOS for a macOS guest, and for a Linux guest the Ubuntu its image's facts
    // name, once they say it has passwordless sudo, which mounting a clone needs. nil until then.
    static func platform(of vm: Config.VM, guest: GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector?) -> ToolCachePlatform? {
        guard guest == .linux else {
            return .macOS
        }
        guard let facts, let detector else {
            return nil
        }
        return ImageFactsStore.key(for: vm.source, detector: detector).flatMap { facts.load($0) }?.toolCacheImagePlatform(guest: .linux)
    }

    // The served Linux images that take a cache sand builds and whose facts are not known yet, each with whether only
    // warm runners serve it, whose own first boot finds them out.
    static func unknownLinux(vms: [VMEntry], warm: [VMEntry], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore?, detector: GuestOSDetector?) -> [(source: Config.VMSource, warmOnly: Bool)] {
        guard let facts, let detector else {
            return []
        }
        var found: [(source: Config.VMSource, warmOnly: Bool)] = []
        for (vm, isWarm) in vms.map({ ($0.vm, false) }) + warm.map({ ($0.vm, true) }) where guest(vm) == .linux && vm.resolvedToolCaches.contains(where: \.builds) {
            let key = ImageFactsStore.key(for: vm.source, detector: detector)
            guard key.flatMap({ facts.load($0) })?.toolCachePlatform(guest: .linux) == nil else {
                continue
            }
            if let index = found.firstIndex(where: { $0.source.resolvedSource == vm.source.resolvedSource }) {
                found[index].warmOnly = found[index].warmOnly && isWarm
            } else {
                found.append((vm.source, isWarm))
            }
        }
        return found
    }

    // One target for each image of every cache the given VMs take, the implicit github included, with the GitHub hosts
    // of their runners in config order: the on-demand VMs first, then the warm ones. A Linux VM's images are those of
    // the Ubuntu its facts name, so they appear once its image has booted. An image only warm VMs take is built only in
    // a place no warm runner is owed, like any other. Each cache's images come in config order, macOS first and then
    // each Ubuntu by its version.
    static func targets(
        vms: [VMEntry], warm: [VMEntry] = [], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore? = nil, detector: GuestOSDetector? = nil,
        token: (Config.Provisioner.GitHub) -> (@Sendable () async throws -> String?)?
    ) -> [ToolCacheBuildTarget] {
        var order: [String] = []
        var names: [String] = []
        var specs: [String: ToolCacheBuildSpec] = [:]
        var runnerFolders: [String: String] = [:]
        var hosts: [String: [ToolCacheActionHost]] = [:]
        var sources: [String: [Config.VMSource]] = [:]
        var onDemand: [String: Set<String>] = [:]
        var listed: [String: Set<String>] = [:]
        for (entry, isWarm) in vms.map({ ($0, false) }) + warm.map({ ($0, true) }) {
            let vm = entry.vm
            guard let platform = platform(of: vm, guest: guest(vm), facts: facts, detector: detector) else {
                continue
            }
            let source = vm.source.resolvedSource
            for cache in vm.resolvedToolCaches where cache.builds {
                guard let spec = ToolCacheBuildSpec(cache, platform: platform) else {
                    continue
                }
                let image = spec.image
                if specs[image] == nil {
                    specs[image] = spec
                    runnerFolders[image] = vm.runnerCacheFolder
                    order.append(image)
                    if !names.contains(spec.name) {
                        names.append(spec.name)
                    }
                }
                if !(sources[image] ?? []).contains(where: { $0.resolvedSource == source }) {
                    sources[image, default: []].append(vm.source)
                }
                if !isWarm {
                    onDemand[image, default: []].insert(source)
                }
                if vm.toolCaches != nil || cache.name != Config.ToolCacheCatalog.builtIn {
                    listed[image, default: []].insert(source)
                }
                if let github = entry.github, let host = try? GitHubHost(serverUrl: github.serverUrl), let token = token(github),
                   !(hosts[image] ?? []).contains(where: { $0.apiRoot == host.apiURL }) {
                    hosts[image, default: []].append(ToolCacheActionHost(apiRoot: host.apiURL, label: URLComponents(string: host.webURL)?.host ?? host.webURL, token: token))
                }
            }
        }
        let ranked = order.sorted { a, b in
            guard let x = specs[a], let y = specs[b] else {
                return false
            }
            let (i, j) = (names.firstIndex(of: x.name) ?? 0, names.firstIndex(of: y.name) ?? 0)
            return i != j ? i < j : x.platform < y.platform
        }
        return ranked.compactMap { image in
            specs[image].map { spec in
                let all = Set((sources[image] ?? []).map(\.resolvedSource))
                var target = ToolCacheBuildTarget(
                    spec: spec, actionHosts: hosts[image] ?? [], sources: sources[image] ?? [],
                    warmSources: all.subtracting(onDemand[image] ?? []), implicitSources: all.subtracting(listed[image] ?? [])
                )
                if let folder = runnerFolders[image] {
                    target.runnerCacheFolder = folder
                }
                return target
            }
        }
    }
}
