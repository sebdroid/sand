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
        let builderVM: String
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

    // How often a process that waits for another one's build looks again, and tries to take the guard over.
    static let defaultElsewherePoll: TimeInterval = 60

    private struct Target {
        let target: ToolCacheBuildTarget
        var phase: Phase = .idle(nextCheck: nil)
        var held: ToolCacheGuard?
        var prepared: ToolCachePrepared?
        var buildTask: Task<Void, Never>?
        var said: Set<String> = []
        // The image and lock file a due decision was made from.
        var basis: String?
    }

    static func basis(_ image: String) -> String {
        let lockFile = ToolCacheFiles(image: image).lockFile
        let lock = (try? Data(contentsOf: URL(fileURLWithPath: lockFile))).map { ToolCacheBuildSpec.sha256Hex($0) } ?? "-"
        return "\(toolCacheFileIdentity(image).map { "\($0.inode)" } ?? "-") \(lock)"
    }

    private var targets: [String: Target] = [:]
    private let order: [String]
    private let environment: ToolCacheBuildEnvironment
    private let root: URL
    private let status: ToolCacheBuildStatus
    private var onReady: @Sendable () -> Void = {}
    private var prepareTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var draining = false
    private var started = false
    private let elsewherePoll: TimeInterval

    init(targets: [ToolCacheBuildTarget], environment: ToolCacheBuildEnvironment, root: URL, status: ToolCacheBuildStatus = .shared, elsewherePoll: TimeInterval = ToolCacheBuilds.defaultElsewherePoll) {
        self.elsewherePoll = elsewherePoll
        var map: [String: Target] = [:]
        for target in targets where map[target.image] == nil {
            map[target.image] = Target(target: target)
        }
        self.targets = map
        order = targets.map(\.image).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        self.environment = environment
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
            }
        )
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
        await leftovers.cleanAll(listed: nil)
        await decideAll()
    }

    private func decideAll() async {
        for image in order {
            await decide(image)
        }
        kickPrepare()
        scheduleTimer()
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
        await refreshCheck(image, lock: current)
    }

    // A failure of this config waits out its backoff; four at one step for one content key wait for either to change.
    private func backoff(_ image: String, fingerprint: String, now: Date) -> Phase? {
        guard let attempt = ToolCacheAttempt.read(directory(image)), attempt.state == .failed, attempt.fingerprint == fingerprint else {
            return nil
        }
        if let retryAt = attempt.retryAt, retryAt > now {
            return attempt.parked ? .parked : .waiting(until: retryAt)
        }
        return nil
    }

    // Resolution only, with no slot and no VM: a build is due only when it would install something else.
    private func refreshCheck(_ image: String, lock: ToolCacheLock) async {
        guard let state = targets[image] else {
            return
        }
        let plan: ToolCachePlan
        do {
            plan = try await cycle(state.target).resolver().resolve(state.target.spec)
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
                fresh.checkedAt = environment.now()
                try? fresh.write(to: ToolCacheFiles(image: image).lockFile)
                let next = state.target.spec.refresh.seconds.map { fresh.checkedAt.addingTimeInterval(TimeInterval($0)) }
                targets[image]?.phase = .idle(nextCheck: next)
                log(.info, "refresh check found nothing new; next check \(next.map { $0.formatted(.iso8601) } ?? "never")")
            }
            return
        }
        let changes = plan.changes(since: lock)
        targets[image]?.phase = .due("GitHub's list moved (\(changes.isEmpty ? "content changed" : changes.joined(separator: ", ")))")
    }

    // MARK: Preparing, one target at a time

    private func kickPrepare() {
        guard prepareTask == nil, !draining else {
            return
        }
        guard let image = order.first(where: { if case .due = targets[$0]?.phase { true } else { false } }) else {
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
        await leftovers.clean(image: image, listed: nil)
        log(.info, "\(image) is due: \(reason)")
        targets[image]?.phase = .preparing
        targets[image]?.held = held
        status.set(image, building: true)
        let fingerprint = state.target.spec.fingerprint
        var attempt = ToolCacheAttempt.read(directory(image)) ?? ToolCacheAttempt(image: image, state: .running, fingerprint: fingerprint, startedAt: environment.now(), pid: getpid(), builderVM: state.target.builderVM, step: "resolve")
        if attempt.fingerprint != fingerprint {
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
        attempt.newImage = nil
        attempt.newInode = nil
        try? attempt.write(directory(image))
        let previous: ToolCacheLock? = if case .lock(let lock) = lock(image) { lock } else { nil }
        let cycle = cycle(state.target)
        do {
            let prepared = try await cycle.prepare(previous: previous)
            if wasParked, prepared.contentKey == parkedKey {
                cycle.discard(prepared)
                restoreParked(image)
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

    private func restoreParked(_ image: String) {
        guard var attempt = ToolCacheAttempt.read(directory(image)) else {
            return
        }
        attempt.state = .failed
        attempt.retryAt = environment.now().addingTimeInterval(ToolCacheAttempt.backoff(failures: ToolCacheAttempt.parkAfter + 1))
        try? attempt.write(directory(image))
        releaseGuard(image)
        targets[image]?.phase = .parked
        log(.info, "\(image) keeps failing at \(attempt.step) and GitHub's list has not moved; the next try waits for a change")
    }

    // MARK: Claims

    // A warm runner's slot, or a free slot the scheduler found, for a target whose host work is done.
    func claim(for vm: Config.VM, by holder: String) -> Claim? {
        guard let image = vm.toolCache?.activeImage, vm.toolCache?.builds == true else {
            return nil
        }
        return claim(image: image, by: holder)
    }

    func claim(image: String, by holder: String) -> Claim? {
        guard !draining, var state = targets[image], state.phase == .ready, let prepared = state.prepared else {
            return nil
        }
        state.phase = .building(holder)
        state.prepared = nil
        targets[image] = state
        return Claim(image: image, builderVM: state.target.builderVM, prepared: prepared)
    }

    var readyImages: [String] {
        order.filter { targets[$0]?.phase == .ready }
    }

    // Never throws: a failed build is recorded and backs off, and the slot goes back to serving.
    func build(_ claim: Claim, base: Config.RunnerConfig, slot: String) async {
        guard targets[claim.image] != nil else {
            return
        }
        let cycle = cycle(claim.prepared.target)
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
        scheduleTimer()
        kickPrepare()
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
        let sameFailure = attempt.fingerprint == fingerprint && attempt.step == step && (contentKey == nil || attempt.contentKey == contentKey)
        attempt.failures = attempt.fingerprint == fingerprint ? attempt.failures + 1 : 1
        attempt.fingerprint = fingerprint
        attempt.state = .failed
        attempt.step = step
        attempt.reason = reason
        attempt.contentKey = contentKey ?? attempt.contentKey
        attempt.newImage = nil
        attempt.newInode = nil
        attempt.parked = sameFailure && contentKey != nil && attempt.failures >= ToolCacheAttempt.parkAfter
        var retryAt = now.addingTimeInterval(ToolCacheAttempt.backoff(failures: attempt.failures))
        if let retryAfter, retryAfter > retryAt {
            retryAt = retryAfter
        }
        attempt.retryAt = retryAt
        try? attempt.write(directory(image))
        targets[image]?.prepared.map { cycle(state.target).discard($0) }
        targets[image]?.prepared = nil
        releaseGuard(image)
        targets[image]?.phase = attempt.parked ? .parked : .waiting(until: retryAt)
        var line = "tool cache build failed at \(step): \(reason); macOS VMs keep running without a new tool cache (the current image stays if there is one); next try at \(retryAt.formatted(.iso8601))"
        if let hint {
            line += ". To make the empty image once in a terminal: \(hint); sand then clones it and never runs diskutil"
        }
        logger.warning("\(line)")
    }

    private func cancelled(_ image: String, reason: String?) {
        guard targets[image] != nil else {
            return
        }
        if var attempt = ToolCacheAttempt.read(directory(image)), attempt.state == .running {
            attempt.state = .cancelled
            attempt.retryAt = nil
            attempt.newImage = nil
            attempt.newInode = nil
            try? attempt.write(directory(image))
        }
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

    // MARK: Draining and stopping

    // A build is optional work, and a drain takes no new jobs, so a build is cancelled at once rather than waited for.
    func cancelAll(reason: String) async {
        draining = true
        let preparing = prepareTask
        preparing?.cancel()
        var cancelledAny = preparing != nil
        for image in order {
            if let task = targets[image]?.buildTask {
                task.cancel()
                cancelledAny = true
            }
        }
        await preparing?.value
        for image in order {
            await targets[image]?.buildTask?.value
            if targets[image]?.phase == .ready {
                cancelled(image, reason: nil)
                cancelledAny = true
            }
        }
        timer?.cancel()
        timer = nil
        if cancelledAny {
            log(.info, "cancelled for \(reason); it starts again after the restart if still due")
        }
    }

    // A reload that is called off serves again, and builds again.
    func endDrain() async {
        guard draining else {
            return
        }
        draining = false
        await decideAll()
    }

    // MARK: The timer

    private func scheduleTimer() {
        timer?.cancel()
        timer = nil
        guard !draining else {
            return
        }
        let now = environment.now()
        var wake: Date?
        for image in order {
            let at: Date?
            switch targets[image]?.phase {
            case .idle(let next?):
                at = next
            case .waiting(let until):
                at = until
            case .parked:
                at = (ToolCacheAttempt.read(directory(image))?.retryAt) ?? now.addingTimeInterval(ToolCacheAttempt.backoff(failures: 5))
            case .elsewhere, .otherProcess:
                at = now.addingTimeInterval(elsewherePoll)
            default:
                at = nil
            }
            if let at {
                wake = min(wake ?? at, at)
            }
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
    // One target for each image the served macOS VMs build, with the GitHub hosts of their runners in config order.
    static func targets(
        vms: [(vm: Config.VM, github: Config.Provisioner.GitHub?)],
        guest: (Config.VM) -> GuestOS?,
        token: (Config.Provisioner.GitHub) -> (@Sendable () async throws -> String?)?
    ) -> [ToolCacheBuildTarget] {
        var order: [String] = []
        var specs: [String: ToolCacheBuildSpec] = [:]
        var hosts: [String: [ToolCacheActionHost]] = [:]
        for entry in vms where guest(entry.vm) != .linux {
            guard let spec = ToolCacheBuildSpec(entry.vm.toolCache) else {
                continue
            }
            if specs[spec.image] == nil {
                specs[spec.image] = spec
                order.append(spec.image)
            }
            if let github = entry.github, let host = try? GitHubHost(serverUrl: github.serverUrl), let token = token(github),
               !(hosts[spec.image] ?? []).contains(where: { $0.apiRoot == host.apiURL }) {
                hosts[spec.image, default: []].append(ToolCacheActionHost(apiRoot: host.apiURL, label: URLComponents(string: host.webURL)?.host ?? host.webURL, token: token))
            }
        }
        return order.compactMap { image in
            specs[image].map { ToolCacheBuildTarget(spec: $0, actionHosts: hosts[image] ?? []) }
        }
    }
}
