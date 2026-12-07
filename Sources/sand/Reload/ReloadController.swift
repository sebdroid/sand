import Foundation
import Synchronization

protocol ReloadChecking: Sendable {
    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict
}

// `validate` run by the program a restart would start, against the candidate's exact bytes, so a broken or
// incompatible binary behind the launch path is found before sand gives up any runner.
struct ChildValidate: Sendable {
    static let limit: TimeInterval = 60
    static let fileName = "reload-check.yml"

    let launchPath: String
    let only: [String]
    let directory: URL
    let processRunner: ProcessRunning
    var limit: TimeInterval = ChildValidate.limit
    // What the restart passes, its program name first. An older sand exits on an option it does not know.
    let restartArguments: [String]

    func check(_ snapshot: ConfigSnapshot) async -> ReloadVerdict? {
        let file: URL
        do {
            file = try ReloadCarry.write(snapshot, directory: directory, name: Self.fileName)
        } catch {
            return .invalid(.environment, ["cannot write \(directory.path) for \(launchPath) validate: \(fileErrorReason(error))"])
        }
        defer { unlink(file.path) }
        let arguments = ["validate", "--config", file.path] + only.flatMap { ["--only", $0] }
        let runner = processRunner
        let program = launchPath
        func problems(in output: String, prefix: String, keep: Int) -> [String] {
            output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }.map {
                String($0.dropFirst(keep)).replacingOccurrences(of: file.path, with: snapshot.path)
            }
        }
        // An unknown key outside runnerTypes and github is only a warning, so validate exits 0 on it.
        func unknownKeys(in stdout: String) -> [String] {
            problems(in: stdout, prefix: "- [warning] ", keep: 12).filter { ConfigKeys.namesAnUnknownKey($0) }.map {
                ReloadCheck.unknownKeyProblem("[warning] \($0)", program: program)
            }
        }
        do {
            let result = try await runWithTimeout(limit) {
                try await runner.run(executable: program, arguments: arguments, wait: true)
            }
            let found = unknownKeys(in: result?.stdout ?? "")
            guard found.isEmpty else {
                return .invalid(.content, found)
            }
            return await unknownRestartOptions()
        } catch ProcessRunnerError.failed(let exitCode, let stdout, let stderr, _) where exitCode == 1 {
            let found = problems(in: stdout, prefix: "- [error] ", keep: 2) + unknownKeys(in: stdout) + problems(in: stderr, prefix: "Error: ", keep: 7)
            guard found.isEmpty else {
                return .invalid(.content, found)
            }
            return .invalid(.environment, ["\(launchPath) validate exited 1 without naming a problem"])
        } catch ProcessRunnerError.failed(let exitCode, _, let stderr, _) {
            let detail = stderr.split(whereSeparator: \.isNewline).first.map { ": \($0)" } ?? ""
            return .invalid(.environment, ["\(launchPath) validate exited \(exitCode)\(detail)"])
        } catch {
            return .invalid(.environment, ["\(launchPath) validate failed: \(ReloadCheck.describe(error).joined(separator: "; "))"])
        }
    }
}

extension ChildValidate {
    // The test the launch wrapper makes before it passes --watch-config: the option is in the program's `run --help`.
    func unknownRestartOptions() async -> ReloadVerdict? {
        let options = Self.longOptions(in: restartArguments)
        guard !options.isEmpty else {
            return nil
        }
        let runner = processRunner
        let program = launchPath
        let help: String
        do {
            help = try await runWithTimeout(limit) {
                try await runner.run(executable: program, arguments: ["run", "--help"], wait: true)
            }?.stdout ?? ""
        } catch ProcessRunnerError.failed(let exitCode, _, let stderr, _) {
            let detail = stderr.split(whereSeparator: \.isNewline).first.map { ": \($0)" } ?? ""
            return .invalid(.environment, ["\(launchPath) run --help exited \(exitCode)\(detail)"])
        } catch {
            return .invalid(.environment, ["\(launchPath) run --help failed: \(ReloadCheck.describe(error).joined(separator: "; "))"])
        }
        let unknown = options.filter { !help.contains($0) }
        guard unknown.isEmpty else {
            return .invalid(.environment, ["\(launchPath) does not know \(unknown.joined(separator: ", ")), which the restart passes (its run --help does not list it), so sand does not restart with it"])
        }
        return nil
    }

    static func longOptions(in arguments: [String]) -> [String] {
        var options: [String] = []
        for argument in arguments.dropFirst() {
            if argument == "--" {
                break
            }
            guard argument.hasPrefix("--"), argument.count > 2 else {
                continue
            }
            let option = String(argument.prefix { $0 != "=" })
            if !options.contains(option) {
                options.append(option)
            }
        }
        return options
    }
}

// The checks a reload runs before it drains and again before it restarts.
struct FullReloadCheck: ReloadChecking {
    let base: ReloadCheck
    let child: ChildValidate?

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
        let verdict = await base.check(snapshot, holdsStateLock: holdsStateLock)
        guard case .valid = verdict, let child else {
            return verdict
        }
        return await child.check(snapshot) ?? verdict
    }
}

struct ReloadTarget: Sendable {
    let snapshot: ConfigSnapshot
    let config: Config
}

// A file content that was checked and not applied, by the controller or by a start that fell back to a carried config.
struct ReloadRejection: Sendable {
    let snapshot: ConfigSnapshot
    let kind: ReloadProblemKind
    let problems: [String]
}

// Decides when sand reloads its config. Serving, a SIGHUP or a valid change to what sand serves starts a drain; once
// no job runs and the file passes a last check, serve returns the config to restart on. A valid change that leaves
// what sand serves alone, with the program at the launch path still the one that runs, becomes the running config at
// once, with the keys and script secrets its check loaded. A change back to the running config, or to an invalid one,
// calls the drain off and sand serves on as before. SIGUSR1 or the first SIGINT starts a drain to stop at once, which
// takes over a reload under way, cannot be called off, and ends with serve returning `.stop` once no job runs.
// A tool cache build that holds a place when a reload comes is settled first: one the new config does not want as it
// is is cancelled; one it wants is stopped part way when the new config's warm runners need its slot, suspended or not,
// and otherwise suspended when it can be now, for the new process to resume, or else waited for while the running
// config serves on.
actor ReloadController {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    enum Reason: Sendable, Equatable {
        case fileChanged
        case signal
    }

    enum State: Sendable {
        case serving
        case waitingForBuild(ReloadTarget, Reason)
        case draining(ReloadTarget, Reason)
        case restarting
        case drainingToStop
        case stopped
    }

    enum Event: Sendable {
        case tick
        case hangup
        case drainToStop(StopSignal)
        case workEnded
    }

    enum Outcome: Sendable {
        case ended
        case restart(ReloadTarget)
        // workEnded: the runners had ended by themselves, so the work's own result is the run's.
        case stop(workEnded: Bool)
    }

    static let tickInterval: Duration = .seconds(5)
    static let settle: Duration = .seconds(1)
    static let waitingInterval: Duration = .seconds(60)
    static let environmentRetry: Duration = .seconds(60)
    static let missingWait = 10
    static let stoppedReminder: Duration = .seconds(3_600)
    // A build that refused a suspend for a reason that comes and goes is not asked again sooner.
    static let suspendRetry: Duration = .seconds(300)

    // The drain to stop is a flag as well as an event: an event sent between two serve calls would be lost, and the
    // serve loop reads the flag before it restarts. The SIGINT handler reads the rest without waiting for the actor.
    private final class Events: Sendable {
        private struct Current {
            var continuation: AsyncStream<Event>.Continuation?
            var drain: ReloadDrain?
            var pendingHangups = 0
            var stopRequested = false
            var stopSignal: StopSignal?
            var stopAnnounced = false
            var interrupted = false
            var interruptAnnounced = false
            var ended = false
        }

        private let state = Mutex(Current())

        func attach(_ continuation: AsyncStream<Event>.Continuation) -> (hangups: Int, stop: StopSignal?) {
            state.withLock { current in
                current.continuation = continuation
                defer { current.pendingHangups = 0 }
                return (current.pendingHangups, current.stopRequested ? current.stopSignal : nil)
            }
        }

        func attach(_ drain: ReloadDrain) {
            state.withLock { $0.drain = drain }
        }

        func detach() {
            state.withLock {
                $0.continuation = nil
                $0.drain = nil
            }
        }

        var stopRequested: Bool {
            state.withLock { $0.stopRequested }
        }

        var stopAnnounced: Bool {
            state.withLock { $0.stopAnnounced }
        }

        var stopSignal: StopSignal? {
            state.withLock { $0.stopSignal }
        }

        var interrupted: Bool {
            state.withLock { $0.interrupted }
        }

        func takeInterrupt() -> Bool {
            state.withLock { current in
                guard !current.interrupted, !current.ended else {
                    return false
                }
                current.interrupted = true
                return true
            }
        }

        // True once for a SIGINT whose line has not been logged.
        func takeInterruptAnnouncement() -> Bool {
            state.withLock { current in
                guard current.interrupted, !current.interruptAnnounced else {
                    return false
                }
                current.interruptAnnounced = true
                return true
            }
        }

        func end() {
            state.withLock { $0.ended = true }
        }

        func send(_ event: Event) {
            state.withLock {
                if let continuation = $0.continuation {
                    continuation.yield(event)
                } else if case .hangup = event {
                    $0.pendingHangups += 1
                }
            }
        }

        // The drain begins here and not when the event's turn comes, which can be after a check or a settle sleep
        // already under way, so no runner takes a job after the request. True when the first request comes while
        // nothing serves, which no event answers until a setup is served, so the caller logs its start line now.
        func requestStop(announced: Bool, signal: StopSignal) -> Bool {
            state.withLock { current in
                let first = !current.stopRequested
                let unanswered = first && !announced && current.drain == nil
                if first {
                    current.stopAnnounced = announced || unanswered
                    current.stopSignal = signal
                }
                current.stopRequested = true
                if signal == .sigint {
                    current.interrupted = true
                    current.interruptAnnounced = current.interruptAnnounced || unanswered
                }
                if let drain = current.drain {
                    Task { await drain.begin(.stop) }
                }
                current.continuation?.yield(.drainToStop(signal))
                return unanswered
            }
        }
    }

    // The build a reload waits for, and whether it has asked it to suspend.
    private struct BuildWait {
        let image: String
        let name: String
        var suspending = false
        var refused: (reason: String, at: ContinuousClock.Instant)?
        // The last answer refused for a reason that comes and goes, so the suspend is asked again without a line.
        var notNow = false
        var announced = false
    }

    private struct EnvironmentRejection {
        let snapshot: ConfigSnapshot
        let problems: [String]
        let trigger: Reason
        var at: ContinuousClock.Instant
    }

    let path: String
    private let watch: Bool
    private let read: @Sendable (String) -> ConfigRead
    private let checker: ReloadChecking
    private let launchPath: String
    private let program: RunningProgram?
    private let adopted: @Sendable (ConfigSnapshot) -> Void
    private let clock: DemandClock
    private let sleep: Sleep
    private let logger: Logger
    private let events = Events()

    private(set) var running: ConfigSnapshot
    private(set) var state: State = .serving
    private var drain: ReloadDrain?
    private var builds: ReloadBuilds?
    private var buildWait: BuildWait?
    private var holdsStateLock = false
    private var runningKeys = GitHubAppKeys()
    private var runningSecrets = ScriptInputs()
    private var parks: TypeParks?
    private var lastSeen: String
    private var contentRejected: Set<String> = []
    private var environmentRejection: EnvironmentRejection?
    private var lastWaitingLine: ContinuousClock.Instant?
    private var lastReminder: ContinuousClock.Instant?
    private var unreadReads = 0

    init(
        running: ConfigSnapshot,
        watch: Bool = false,
        read: @escaping @Sendable (String) -> ConfigRead = { ConfigFile.read(path: $0) },
        checker: ReloadChecking,
        launchPath: String,
        program: RunningProgram?,
        adopted: @escaping @Sendable (ConfigSnapshot) -> Void,
        clock: DemandClock = .system,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        rejected: ReloadRejection? = nil,
        logger: Logger
    ) {
        path = running.path
        self.running = running
        self.watch = watch
        self.read = read
        self.checker = checker
        self.launchPath = launchPath
        self.program = program
        self.adopted = adopted
        self.clock = clock
        self.sleep = sleep
        self.logger = logger
        lastSeen = running.sha256
        if let rejected {
            switch rejected.kind {
            case .content:
                contentRejected.insert(rejected.snapshot.sha256)
            case .environment:
                environmentRejection = EnvironmentRejection(snapshot: rejected.snapshot, problems: rejected.problems, trigger: .fileChanged, at: clock.instant())
            }
        }
    }

    var isDraining: Bool {
        if case .draining = state {
            return true
        }
        return false
    }

    var isWaitingForBuild: Bool {
        if case .waitingForBuild = state {
            return true
        }
        return false
    }

    var isDrainingToStop: Bool {
        if case .drainingToStop = state {
            return true
        }
        return false
    }

    // From the SIGHUP handler. One that comes while no setup is served is handled once the next one is.
    nonisolated func hangup() {
        events.send(.hangup)
    }

    // From the SIGUSR1 or SIGINT handler, or at the start for a request an earlier sand kept, whose start line is
    // logged already. Nothing in this process serves again once it has come.
    nonisolated func drainToStop(announced: Bool = false, signal: StopSignal = .sigusr1) {
        if events.requestStop(announced: announced, signal: signal) {
            let second = signal == .sigint ? Self.secondInterrupt(jobs: 0) : ""
            logger.info("drain to stop: started by \(signal.rawValue) while no runner serves; no runner starts\(second)")
        }
    }

    nonisolated var stopRequested: Bool {
        events.stopRequested
    }

    // The signal of the first drain to stop request, if one has come.
    nonisolated var stopSignal: StopSignal? {
        events.stopSignal
    }

    // A SIGINT has started or joined the drain to stop.
    nonisolated var interrupted: Bool {
        events.interrupted
    }

    // From the SIGINT handler: true when this SIGINT is the drain's, and false when the drain has had one already or the
    // runners have ended, and the SIGINT stops now.
    nonisolated func takeInterrupt() -> Bool {
        events.takeInterrupt()
    }

    // Once the runners have ended or are stopping for good, so a SIGINT has nothing left to drain.
    nonisolated func drainEnded() {
        events.end()
    }

    private static func secondInterrupt(jobs: Int) -> String {
        jobs > 0 ? "; a second Ctrl-C stops now and fails them" : "; a second Ctrl-C stops now"
    }

    // MARK: Serving

    func serve(
        drain: ReloadDrain,
        holdsStateLock: Bool,
        keys: GitHubAppKeys = GitHubAppKeys(),
        secrets: ScriptInputs = ScriptInputs(),
        parks: TypeParks? = nil,
        builds: ReloadBuilds? = nil,
        work: Task<Void, Error>
    ) async -> Outcome {
        attach(drain: drain, holdsStateLock: holdsStateLock, keys: keys, secrets: secrets, parks: parks, builds: builds)
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        let pending = events.attach(continuation)
        if let signal = pending.stop {
            continuation.yield(.drainToStop(signal))
            if pending.hangups > 0 {
                logIgnoredHangup()
            }
        } else if pending.hangups > 0 {
            continuation.yield(.hangup)
        }
        let sleep = sleep
        let ticker = Task {
            while !Task.isCancelled {
                do {
                    try await sleep(Self.tickInterval)
                } catch {
                    return
                }
                continuation.yield(.tick)
            }
        }
        let watcher = Task {
            _ = await work.result
            continuation.yield(.workEnded)
        }
        defer {
            ticker.cancel()
            watcher.cancel()
            events.detach()
            continuation.finish()
        }
        for await event in stream {
            if let outcome = await handle(event) {
                return outcome
            }
        }
        return .ended
    }

    func attach(
        drain: ReloadDrain, holdsStateLock: Bool, keys: GitHubAppKeys = GitHubAppKeys(), secrets: ScriptInputs = ScriptInputs(), parks: TypeParks? = nil,
        builds: ReloadBuilds? = nil
    ) {
        self.drain = drain
        self.builds = builds
        buildWait = nil
        self.holdsStateLock = holdsStateLock
        runningKeys = keys
        runningSecrets = secrets
        self.parks = parks
        state = .serving
        events.attach(drain)
    }

    // After a restart in this process: the target is now what runs.
    func restarted(on snapshot: ConfigSnapshot) {
        running = snapshot
        lastSeen = snapshot.sha256
        state = .serving
        environmentRejection = nil
    }

    func handle(_ event: Event) async -> Outcome? {
        let outcome = await outcome(of: event)
        switch outcome {
        case .ended, .stop:
            events.end()
        case .restart, nil:
            break
        }
        return outcome
    }

    private func outcome(of event: Event) async -> Outcome? {
        switch event {
        case .workEnded:
            if isDrainingToStop {
                logger.info("drain to stop: the runners finished on their own")
                state = .stopped
                return .stop(workEnded: true)
            }
            if isDraining || isWaitingForBuild {
                logger.info("reload dropped: the runners finished on their own")
            }
            return .ended
        case .hangup:
            if stopRequested {
                logIgnoredHangup()
            } else {
                await receivedHangup()
            }
            return nil
        case .drainToStop(let signal):
            // With no job running, the drain ends now instead of at the next tick.
            guard await receivedDrainToStop(signal) else {
                return nil
            }
            return await checkDrainToStop()
        case .tick:
            return await tick()
        }
    }

    private func tick() async -> Outcome? {
        if case .drainingToStop = state {
            return await tickDrainingToStop()
        }
        if watch {
            await watchFile()
        }
        switch state {
        case .serving:
            await retryEnvironment()
        case .waitingForBuild(let target, let reason):
            await settleBuild(target, reason: reason)
        case .draining(let target, let reason):
            guard let drain else {
                return nil
            }
            let status = await drain.status()
            guard status.quiet else {
                logWaiting(status)
                return nil
            }
            return await lastCheck(target, reason: reason)
        case .restarting, .drainingToStop, .stopped:
            break
        }
        return nil
    }

    // MARK: Triggers

    // A file that is missing or unreadable for a moment is no change; after two reads in a row it is worth a word.
    private func watchFile() async {
        if case .restarting = state {
            return
        }
        switch read(path) {
        case .missing:
            unreadReads += 1
            if unreadReads == 2 {
                logger.warning("config file \(path) is missing; keeping the running config")
            }
        case .unreadable(let reason):
            unreadReads += 1
            if unreadReads == 2 {
                logger.warning("cannot read config file \(path): \(reason); keeping the running config")
            }
        case .present(let first):
            unreadReads = 0
            guard first.sha256 != lastSeen else {
                return
            }
            try? await sleep(Self.settle)
            guard case .present(let again) = read(path), again.sha256 == first.sha256 else {
                return
            }
            lastSeen = again.sha256
            await consider(again, trigger: .fileChanged)
        }
    }

    private func receivedHangup() async {
        switch state {
        case .drainingToStop, .stopped:
            return
        case .restarting:
            logger.info("SIGHUP: the reload is already restarting")
            return
        case .draining(let target, _):
            let jobs = await drain?.status().runningJobs ?? 0
            logger.info("SIGHUP: already reloading; \(jobs) running jobs left")
            state = .draining(target, .signal)
        case .waitingForBuild(let target, _):
            if let wait = buildWait {
                logger.info("reload: cancelling the tool cache build of \(wait.name): SIGHUP during the wait")
            }
            await builds?.stop(discard: false)
            await startDrain(target, reason: .signal)
        case .serving:
            break
        }
        let candidate: ConfigSnapshot
        switch await settledRead(attempts: Self.missingWait) {
        case .read(let snapshot):
            candidate = snapshot
        case .failed(let problem):
            if isDraining || isWaitingForBuild {
                logger.warning("SIGHUP: \(problem); the reload under way goes on")
            } else {
                logger.warning("reload refused: \(problem)")
            }
            return
        }
        lastSeen = candidate.sha256
        if case .serving = state {
            logger.info("SIGHUP: reloading \(path) (sha256 \(candidate.shortSHA))")
        }
        await consider(candidate, trigger: .signal)
    }

    private enum SettledRead {
        case read(ConfigSnapshot)
        case failed(String)
    }

    // Two reads one settle apart that agree, so a file still being written is not taken. A SIGHUP waits a while for a
    // file that is missing or changing; the watch looks again at its next tick.
    private func settledRead(attempts: Int) async -> SettledRead {
        var last: ConfigRead = .missing
        for _ in 0..<max(attempts, 1) {
            let first = read(path)
            last = first
            if case .present(let snapshot) = first {
                try? await sleep(Self.settle)
                if case .present(let again) = read(path), again.sha256 == snapshot.sha256 {
                    return .read(again)
                }
            } else {
                try? await sleep(Self.settle)
            }
        }
        switch last {
        case .missing:
            return .failed("\(path) is missing")
        case .unreadable(let reason):
            return .failed("cannot read \(path): \(reason)")
        case .present:
            return .failed("\(path) kept changing while sand read it")
        }
    }

    private func consider(_ candidate: ConfigSnapshot, trigger: Reason, retry: Bool = false) async {
        switch state {
        case .restarting, .drainingToStop, .stopped:
            return
        case .serving where candidate.sha256 == running.sha256 && trigger == .fileChanged:
            return
        case .draining(_, .fileChanged) where candidate.sha256 == running.sha256 && trigger == .fileChanged,
             .waitingForBuild(_, .fileChanged) where candidate.sha256 == running.sha256 && trigger == .fileChanged:
            await callOff("\(path) is back to the running config")
            return
        case .draining(let target, _) where target.snapshot.sha256 == candidate.sha256,
             .waitingForBuild(let target, _) where target.snapshot.sha256 == candidate.sha256:
            return
        default:
            break
        }
        if trigger == .fileChanged, contentRejected.contains(candidate.sha256) {
            return
        }
        let verdict = await checker.check(candidate, holdsStateLock: holdsStateLock)
        // A SIGUSR1 that came during the check is the next event, and the drain to stop it starts makes this moot.
        guard !stopRequested else {
            return
        }
        switch verdict {
        case .invalid(let kind, let problems):
            reject(candidate, kind: kind, problems: problems, trigger: trigger, retry: retry)
            if isDraining || isWaitingForBuild {
                await callOff("\(path) is no longer valid")
            }
        case .valid(let config, let keys, let secrets):
            if environmentRejection?.snapshot.sha256 == candidate.sha256 {
                environmentRejection = nil
            }
            let change = change(to: config)
            if trigger == .fileChanged, change.isEmpty, !forced {
                if await ranInPlace(candidate, change, keys: keys, secrets: secrets) {
                    return
                }
            } else {
                logChange(to: candidate, change)
            }
            let target = ReloadTarget(snapshot: candidate, config: config)
            switch state {
            case .serving:
                await beginReload(target, reason: trigger)
            case .waitingForBuild(_, let reason):
                await retarget(target, reason: trigger == .signal ? .signal : reason)
            case .draining(_, let reason):
                state = .draining(target, trigger == .signal ? .signal : reason)
            case .restarting, .drainingToStop, .stopped:
                break
            }
        }
    }

    // A drain a SIGHUP started or joined stays a full reload whatever the file says.
    private var forced: Bool {
        switch state {
        case .draining(_, .signal), .waitingForBuild(_, .signal):
            return true
        default:
            return false
        }
    }

    private func change(to config: Config) -> ConfigChange {
        guard let current = try? Config.load(data: running.data) else {
            return ConfigChange(unreadable: true)
        }
        return ConfigChange.between(old: current, new: config)
    }

    // False when a newer sand at the launch path, or one sand cannot read, takes the full reload all the same.
    private func ranInPlace(_ candidate: ConfigSnapshot, _ change: ConfigChange, keys: GitHubAppKeys, secrets: ScriptInputs) async -> Bool {
        if let replaced = program?.replaced() {
            logChange(to: candidate, change)
            logger.info("reload: \(replaced), so sand reloads all the same")
            return false
        }
        logChange(to: candidate, change, inPlace: true)
        if isDraining || isWaitingForBuild {
            await callOff("\(path) no longer changes what sand serves")
        }
        await runInPlace(candidate, keys: keys, secrets: secrets)
        return true
    }

    // The setup serves on untouched, so the stopAfter counts, the parks and what a restart would carry stay as they
    // are. A request signed with an old key that GitHub rejects is sent again with the new one, and installation tokens
    // already minted are used until they are due for renewal. A script command already running keeps the values it
    // got. A new secret value is what a script entry parked for a rejected token waits for, so it lifts that park; a
    // new key lifts nothing, since GitHub refusing a key never counts toward a park.
    private func runInPlace(_ candidate: ConfigSnapshot, keys loaded: GitHubAppKeys, secrets: ScriptInputs) async {
        running = candidate
        for key in runningKeys.adopt(loaded) {
            logger.info("loaded a new key from \(key); sand signs App tokens with it from now on")
        }
        let changed = runningSecrets.adopt(secrets)
        for secret in changed {
            logger.info("loaded a new value from \(secret.setting); the VMs that entry starts from now on get it")
        }
        if let parks {
            for (entry, secrets) in Dictionary(grouping: changed, by: \.entry).sorted(by: { $0.key < $1.key }) {
                await parks.lift(.script(entry), reason: ParkText.secretsLoaded(secrets.map(\.secret)))
            }
        }
        adopted(candidate)
    }

    private func retryEnvironment() async {
        guard let rejection = environmentRejection, clock.instant() - rejection.at >= Self.environmentRetry else {
            return
        }
        environmentRejection?.at = clock.instant()
        guard case .present(let current) = read(path), current.sha256 == rejection.snapshot.sha256 else {
            environmentRejection = nil
            return
        }
        await consider(current, trigger: rejection.trigger, retry: true)
    }

    // MARK: Draining and the restart

    private func startDrain(_ target: ReloadTarget, reason: Reason) async {
        state = .draining(target, reason)
        buildWait = nil
        await drain?.begin(.reload)
        let jobs = await drain?.status().runningJobs ?? 0
        logger.info("draining for reload: no new jobs; \(jobs) running jobs finish first")
        lastWaitingLine = clock.instant()
    }

    private func callOff(_ reason: String) async {
        let waited = isWaitingForBuild
        let refusedForNow = buildWait?.notNow == true
        state = .serving
        buildWait = nil
        if waited {
            if refusedForNow {
                await builds?.noRequestWaits()
            }
            await builds?.releaseHold()
        } else {
            await drain?.callOff()
        }
        logger.info("reload called off: \(reason)")
    }

    // MARK: A tool cache build when a reload comes

    private func beginReload(_ target: ReloadTarget, reason: Reason) async {
        guard let builds else {
            await startDrain(target, reason: reason)
            return
        }
        guard let build = await builds.inSlot() else {
            for stopped in await builds.stopSuspended(leavingNoPlace: target.config) {
                await logStopForWarm(stopped.name, platform: stopped.platform)
            }
            await startDrain(target, reason: reason)
            return
        }
        if let unwanted = builds.unwanted(build, by: target.config) {
            logger.info("reload: cancelling the tool cache build of \(build.name): \(unwanted)")
            await builds.stop(discard: true)
            await startDrain(target, reason: reason)
            return
        }
        state = .waitingForBuild(target, reason)
        buildWait = BuildWait(image: build.image, name: build.name)
        await builds.hold()
        await settleBuild(target, reason: reason)
    }

    // A change while the reload waits for a build is weighed again: the wait goes on only while the build is still
    // wanted as it is.
    private func retarget(_ target: ReloadTarget, reason: Reason) async {
        state = .waitingForBuild(target, reason)
        if let builds, let build = await builds.inSlot(), let unwanted = builds.unwanted(build, by: target.config) {
            logger.info("reload: cancelling the tool cache build of \(build.name): \(unwanted)")
            await builds.stop(discard: true)
            await startDrain(target, reason: reason)
            return
        }
        await settleBuild(target, reason: reason)
    }

    // When the reload comes and at every tick of the wait: a build that has ended, or is suspended, no longer holds the
    // drain back. One the new config's warm runners need the slot of is stopped part way, suspended or not, since the
    // new process could never resume it while it serves, and a suspend under way is let finish first, as one cut short
    // could leave Tart writing the saved state of a builder being deleted. Otherwise a suspended one is left for the new
    // process, one that can be suspended now is, and one that cannot is waited for.
    private func settleBuild(_ target: ReloadTarget, reason: Reason) async {
        guard let builds, let wait = buildWait else {
            await startDrain(target, reason: reason)
            return
        }
        guard let build = await builds.inSlot(), build.image == wait.image else {
            let ended = await builds.ended(wait.image)
            logger.info("reload: the tool cache build of \(wait.name) ended (\(ended)); draining for reload")
            await startDrain(target, reason: reason)
            return
        }
        if build.suspended {
            if needsItsPlace(target, build) {
                await logStopForWarm(build)
                await builds.stop(discard: false)
            } else if !wait.suspending {
                logger.info("reload: the tool cache build of \(build.name) is suspended, and the new config still wants it as it is; the new process resumes it")
            }
            await startDrain(target, reason: reason)
            return
        }
        guard !wait.suspending, !build.suspending else {
            return
        }
        if needsItsPlace(target, build) {
            await logStopForWarm(build)
            await builds.stop(discard: false)
            await startDrain(target, reason: reason)
            return
        }
        let now = clock.instant()
        let refused = wait.refused.flatMap { now - $0.at < Self.suspendRetry ? $0.reason : nil }
        if build.blocker == nil, refused == nil {
            if !wait.notNow {
                logger.info("reload: suspending the tool cache build of \(build.name), which the new config still wants as it is; the new process resumes it")
            }
            buildWait?.suspending = true
            Task {
                let answer = await builds.suspend()
                await self.suspendAnswered(answer, image: build.image)
            }
            return
        }
        let left = max(1, Int(((build.limit - build.running) / 60).rounded(.up)))
        let times = "running \(Int(build.running / 60))m, at most \(left)m more"
        if !wait.announced {
            buildWait?.announced = true
            lastWaitingLine = now
            logger.info("reload: waiting for the tool cache build of \(build.name), which the new config still wants as it is; the running config serves until it ends (\(times)), then the drain begins; send SIGHUP to cancel the build and drain now")
        } else if lastWaitingLine.map({ now - $0 >= Self.waitingInterval }) ?? true {
            lastWaitingLine = now
            logger.info("reload: still waiting for the tool cache build of \(build.name) (\(times))")
        }
    }

    private func needsItsPlace(_ target: ReloadTarget, _ build: ToolCacheBuilds.InSlot?) -> Bool {
        builds?.warmLeavesNoPlace(build, by: target.config) ?? false
    }

    private func logStopForWarm(_ build: ToolCacheBuilds.InSlot) async {
        await logStopForWarm(build.name, platform: build.platform)
    }

    private func logStopForWarm(_ name: String, platform: ToolCachePlatform) async {
        let next = await builds?.startsAgain(name).map { "the next build starts again from an empty image, because \($0)" } ?? "its new image and build record stay, so sand prepare or a later idle moment picks it up"
        let need = platform == .macOS ? "need its macOS slot" : "leave its builder no memory or cores in the host budget"
        logger.info("reload: stopping the tool cache build of \(name) part way, because the new config's warm runners \(need); \(next)")
    }

    private func suspendAnswered(_ answer: ToolCacheSuspendControl.Answer, image: String) async {
        guard case .waitingForBuild(let target, let reason) = state, buildWait?.image == image else {
            return
        }
        buildWait?.suspending = false
        switch answer {
        case .suspended:
            // A change while the suspend was under way that needs every slot: the next tick stops the build, so a tick
            // already stopping it does not stop it twice.
            guard !needsItsPlace(target, await builds?.inSlot()) else {
                return
            }
            if buildWait?.notNow == true {
                logger.info("reload: suspended the tool cache build of \(buildWait?.name ?? image) at a moment it could be suspended; the new process resumes it")
            }
            await startDrain(target, reason: reason)
        case .refused(let why):
            buildWait?.refused = (why, clock.instant())
            await settleBuild(target, reason: reason)
        case .notNow(let why):
            if buildWait?.notNow == false {
                logger.info("reload: the tool cache build of \(buildWait?.name ?? image) cannot be suspended at this moment (\(why)); sand asks again at its next polls")
            }
            buildWait?.notNow = true
            await settleBuild(target, reason: reason)
        case .stopped:
            logger.info("reload: the tool cache build of \(buildWait?.name ?? image) ended (stopped part way); draining for reload")
            await startDrain(target, reason: reason)
        }
    }

    private func logWaiting(_ status: DrainStatus, purpose: DrainPurpose = .reload) {
        let now = clock.instant()
        guard lastWaitingLine.map({ now - $0 >= Self.waitingInterval }) ?? true else {
            return
        }
        lastWaitingLine = now
        var line = "\(purpose.name) waiting for \(status.runningJobs) running jobs (\(status.warmJobs) warm, \(status.onDemandJobs) on-demand)"
        if status.leftoverJobs > 0 {
            line += "; \(status.leftoverJobs) of the warm jobs run in VMs an earlier sand left"
        }
        if status.waitingForGitHub > 0 {
            line += "; \(status.waitingForGitHub) runners wait for GitHub to confirm their removal"
        }
        if status.stopping > 0 {
            line += "; \(status.stopping) runners still stopping"
        }
        if status.leftBehind > 0 {
            line += "; \(status.leftBehind) recorded runners stay for the next start"
        }
        if status.suspendingBuilds > 0 {
            line += "; a tool cache build is being suspended"
        }
        logger.info(line)
    }

    // Still serving: a failure here calls the reload off and needs no restart. Content changed since the drain began
    // becomes the target, and a missing file keeps the checked target, whose bytes cross the restart anyway.
    private func lastCheck(_ target: ReloadTarget, reason: Reason) async -> Outcome? {
        var candidate = target.snapshot
        if case .read(let current) = await settledRead(attempts: 1), current.sha256 != target.snapshot.sha256 {
            if current.sha256 == running.sha256, reason == .fileChanged {
                await callOff("\(path) is back to the running config")
                return nil
            }
            candidate = current
        }
        let verdict = await checker.check(candidate, holdsStateLock: holdsStateLock)
        guard !stopRequested else {
            return nil
        }
        switch verdict {
        case .invalid(let kind, let problems):
            reject(candidate, kind: kind, problems: problems, trigger: reason, retry: false)
            await callOff("the last check before the restart failed")
            return nil
        case .valid(let config, let keys, let secrets):
            if candidate.sha256 != target.snapshot.sha256 {
                let change = change(to: config)
                if reason == .fileChanged, change.isEmpty {
                    if await ranInPlace(candidate, change, keys: keys, secrets: secrets) {
                        return nil
                    }
                } else {
                    logChange(to: candidate, change)
                }
            }
            state = .restarting
            logger.info("reload: no job is running; restarting on \(path) (sha256 \(candidate.shortSHA)) with \(launchPath)")
            return .restart(ReloadTarget(snapshot: candidate, config: config))
        }
    }

    // MARK: Draining to stop

    // True when this request began the drain to stop. A SIGINT's line says that a second one stops now.
    private func receivedDrainToStop(_ signal: StopSignal) async -> Bool {
        var began = false
        switch state {
        case .serving, .waitingForBuild, .draining:
            let duringReload = isDraining || isWaitingForBuild
            buildWait = nil
            state = .drainingToStop
            began = true
            await drain?.begin(.stop)
            let jobs = await drain?.status().runningJobs ?? 0
            if !events.stopAnnounced {
                let started = "started by \(signal.rawValue)" + (duringReload ? " during a reload, which is dropped" : "")
                let second = signal == .sigint && events.takeInterruptAnnouncement() ? Self.secondInterrupt(jobs: jobs) : ""
                logger.info("drain to stop: \(started); no new jobs, \(jobs) running jobs finish first\(second)")
            }
            lastWaitingLine = clock.instant()
            // Only a change after this point is news; the content a dropped reload targeted was logged already.
            if case .present(let current) = read(path) {
                lastSeen = current.sha256
            }
        case .drainingToStop where signal == .sigusr1:
            let jobs = await drain?.status().runningJobs ?? 0
            logger.info("drain to stop: SIGUSR1 again; \(jobs) running jobs left")
        case .stopped where signal == .sigusr1:
            logger.info("drain to stop: SIGUSR1 again; sand is already stopped")
        case .drainingToStop, .stopped:
            break
        case .restarting:
            return false
        }
        if events.takeInterruptAnnouncement() {
            let jobs = await drain?.status().runningJobs ?? 0
            logger.info("drain to stop: SIGINT; \(jobs) running jobs left\(Self.secondInterrupt(jobs: jobs))")
        }
        return began
    }

    private func tickDrainingToStop() async -> Outcome? {
        if watch {
            await noteIgnoredChange()
        }
        return await checkDrainToStop()
    }

    private func checkDrainToStop() async -> Outcome? {
        guard let drain else {
            return nil
        }
        let status = await drain.status()
        guard status.quiet else {
            logWaiting(status, purpose: .stop)
            return nil
        }
        logger.info("drain to stop: no job is running; stopping the VMs")
        state = .stopped
        return .stop(workEnded: false)
    }

    // The file is not applied while sand drains to stop, but an edit should not pass without a word.
    private func noteIgnoredChange() async {
        guard case .present(let first) = read(path), first.sha256 != lastSeen else {
            return
        }
        try? await sleep(Self.settle)
        guard case .present(let again) = read(path), again.sha256 == first.sha256 else {
            return
        }
        lastSeen = again.sha256
        logger.info("drain to stop: config change in \(path) ignored; the next start reads it")
    }

    // After the drain to stop has ended and the VMs are stopped, under a supervisor that would start sand again if it
    // exited. Holds nothing and only answers signals; a signal shutdown ends the process.
    func stayStopped() async {
        state = .stopped
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        if events.attach(continuation).hangups > 0 {
            logIgnoredHangup()
        }
        lastReminder = clock.instant()
        let sleep = sleep
        let ticker = Task {
            while !Task.isCancelled {
                do {
                    try await sleep(Self.tickInterval)
                } catch {
                    return
                }
                continuation.yield(.tick)
            }
        }
        defer {
            ticker.cancel()
            events.detach()
            continuation.finish()
        }
        for await event in stream {
            switch event {
            case .hangup:
                logIgnoredHangup()
            case .drainToStop(let signal):
                _ = await receivedDrainToStop(signal)
            case .tick:
                let now = clock.instant()
                if let lastReminder, now - lastReminder >= Self.stoppedReminder {
                    self.lastReminder = now
                    logger.info("drain to stop: done; sand serves nothing and waits to be stopped")
                }
            case .workEnded:
                break
            }
        }
    }

    private func logIgnoredHangup() {
        logger.info("drain to stop: SIGHUP ignored; sand does not reload while it drains to stop or after it")
    }

    // MARK: Logs

    private func logChange(to candidate: ConfigSnapshot, _ change: ConfigChange, inPlace: Bool = false) {
        logger.info("config change in \(path) (sha256 \(candidate.shortSHA)): \(change.summary)\(inPlace ? "; running it without a reload" : "")")
    }

    // Content problems are logged once per content; environment problems again only when they change. A SIGHUP
    // always gets its answer.
    private func reject(_ candidate: ConfigSnapshot, kind: ReloadProblemKind, problems: [String], trigger: Reason, retry: Bool) {
        let repeated = environmentRejection.map { $0.snapshot.sha256 == candidate.sha256 && $0.problems == problems } ?? false
        if !(kind == .environment && repeated && (retry || trigger == .fileChanged)) {
            Self.logRejection(ReloadRejection(snapshot: candidate, kind: kind, problems: problems), logger: logger)
        }
        if trigger == .signal, !retry {
            logger.warning("reload refused: \(path) (sha256 \(candidate.shortSHA)) is not valid: \(problems.joined(separator: "; "))")
        }
        remember(ReloadRejection(snapshot: candidate, kind: kind, problems: problems), trigger: trigger)
    }

    private func remember(_ rejection: ReloadRejection, trigger: Reason) {
        switch rejection.kind {
        case .content:
            contentRejected.insert(rejection.snapshot.sha256)
            if environmentRejection?.snapshot.sha256 == rejection.snapshot.sha256 {
                environmentRejection = nil
            }
        case .environment:
            environmentRejection = EnvironmentRejection(snapshot: rejection.snapshot, problems: rejection.problems, trigger: trigger, at: clock.instant())
        }
    }

    // The bootstrap script finds these lines by the full sha256.
    static func logRejection(_ rejection: ReloadRejection, logger: Logger) {
        let path = rejection.snapshot.path
        for problem in rejection.problems {
            logger.error("config \(path) (sha256 \(rejection.snapshot.sha256)) not applied: \(problem)")
        }
        switch rejection.kind {
        case .content:
            logger.warning("config \(path) stays unapplied until it changes again or sand gets SIGHUP")
        case .environment:
            logger.warning("sand checks \(path) again every minute")
        }
    }
}
