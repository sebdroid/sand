import Foundation

struct DrainStatus: Sendable, Equatable {
    var warmJobs = 0
    var onDemandJobs = 0
    var waitingForGitHub = 0
    var stopping = 0
    // Warm jobs, counted in warmJobs, that run in a VM an earlier sand left, which a drain to stop waits for too.
    var leftoverJobs = 0
    // Recorded runners this process cannot act on, which stay for the next start. They never hold the drain up.
    var leftBehind = 0

    var runningJobs: Int {
        warmJobs + onDemandJobs
    }

    var quiet: Bool {
        runningJobs == 0 && waitingForGitHub == 0 && stopping == 0
    }
}

// Why sand drains: to restart on a new config, or to stop and stay stopped. It changes only what the log says, and
// for a stop, what counts as quiet.
enum DrainPurpose: Sendable, Equatable {
    case reload
    case stop

    var name: String {
        self == .reload ? "reload" : "drain to stop"
    }

    var goal: String {
        self == .reload ? "the reload" : "the drain to stop"
    }

    var draining: String {
        self == .reload ? "draining for a reload" : "draining to stop"
    }

    var shutdown: String {
        self == .reload ? "the restart's shutdown" : "the shutdown that ends the drain"
    }
}

protocol ReloadDrain: Sendable {
    func begin(_ purpose: DrainPurpose) async
    func callOff() async
    func status() async -> DrainStatus
    func completedRuns() async -> [String: Int]
}

// While a reload waits for running jobs, sand takes no new ones: warm loops are not replaced and idle runners are
// removed by the stop rule. Calling it off lets everything serve again as before.
actor Drain: ReloadDrain {
    // How long a drain waits for GitHub to confirm a runner's removal before it leaves the runner to the restart's
    // shutdown, as a normal shutdown would, so a GitHub that keeps failing cannot hold the reload for ever.
    static let removalLimit: Duration = .seconds(300)

    private let handles: [WarmDrainHandle]
    private let scheduler: OnDemandScheduler?
    private(set) var draining = false
    private(set) var purpose = DrainPurpose.reload

    init(handles: [WarmDrainHandle], scheduler: OnDemandScheduler? = nil) {
        self.handles = handles
        self.scheduler = scheduler
    }

    // A drain to stop that begins during a reload's drain takes it over as it is, and is never called off or turned
    // back. The SIGUSR1 handler begins it at once, so it can come while a begin or a call-off waits on one of the parts;
    // that one then goes on with the purpose and the state that hold by then.
    func begin(_ purpose: DrainPurpose = .reload) async {
        guard !draining || (purpose == .stop && self.purpose == .reload) else {
            return
        }
        draining = true
        self.purpose = purpose
        await scheduler?.beginDrain(purpose: self.purpose)
        for handle in handles {
            await handle.drain(purpose: self.purpose)
        }
    }

    func callOff() async {
        guard draining, purpose == .reload else {
            return
        }
        draining = false
        for handle in handles {
            guard !draining else {
                return
            }
            await handle.callOff()
        }
        guard !draining else {
            return
        }
        await scheduler?.endDrain()
    }

    func status() async -> DrainStatus {
        var status = await scheduler?.drainStatus() ?? DrainStatus()
        for handle in handles {
            switch await handle.advance() {
            case .quiet:
                break
            case .busy:
                status.warmJobs += 1
            case .keptLeftover:
                status.warmJobs += 1
                status.leftoverJobs += 1
            case .waitingForGitHub:
                status.waitingForGitHub += 1
            case .stopping:
                status.stopping += 1
            }
        }
        return status
    }

    func completedRuns() async -> [String: Int] {
        var runs: [String: Int] = [:]
        for handle in handles {
            runs[handle.label] = await handle.completedRuns
        }
        return runs
    }
}

enum WarmRegistrationKind: Sendable, Equatable {
    case jit
    case token
    case script
}

enum WarmDrainState: Sendable, Equatable {
    case quiet
    case busy
    case keptLeftover
    case waitingForGitHub
    case stopping
}

// One warm loop as a drain sees it. The loop asks at its gates whether it may go on, and reports its runner and
// markers; the drain removes the runner by the stop rule once it is registered and idle. Every check and change
// happens on this actor, so a drain never stops a runner between a gate and run.sh.
actor WarmDrainHandle {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    enum Phase: Sendable, Equatable {
        case idle
        case parked
        case booting
        case registering
        case listening
        case busy
        case ended
    }

    static let retryInterval: Duration = .seconds(30)

    nonisolated let label: String
    private let control: RunnerControl
    private let registrations: RunnerRegistrations?
    private let registrationScope: (apiURL: String, app: GitHubApp, scope: RunnerScope)?
    private let leftovers: WarmLeftovers?
    private let clock: DemandClock
    private let sleep: Sleep
    private let logger: Logger

    private(set) var phase: Phase = .idle
    private(set) var draining = false
    private(set) var purpose = DrainPurpose.reload
    private(set) var completedRuns: Int
    private var parked: CheckedContinuation<Void, Error>?

    private var kind: WarmRegistrationKind?
    private var runnerName: String?
    private var runnerId: Int?
    private var runStartedAt: ContinuousClock.Instant?
    private var lastJobSign: ContinuousClock.Instant?
    private var jobHeld = false
    private var drainedMark = false
    private var deleteSentAt: ContinuousClock.Instant?
    private var vetoUntil: ContinuousClock.Instant?
    private var nextRetry: ContinuousClock.Instant?
    private var stopInFlight = false
    private var registrationGone = false
    private var removalGivenUp = false
    private var iteration = 0

    init(
        label: String,
        control: RunnerControl,
        registrations: RunnerRegistrations?,
        registrationScope: (apiURL: String, app: GitHubApp, scope: RunnerScope)?,
        completedRuns: Int = 0,
        leftovers: WarmLeftovers? = nil,
        clock: DemandClock = .system,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        logger: Logger
    ) {
        self.label = label
        self.control = control
        self.registrations = registrations
        self.registrationScope = registrationScope
        self.leftovers = leftovers
        self.completedRuns = completedRuns
        self.clock = clock
        self.sleep = sleep
        self.logger = logger
    }

    // MARK: Gates the loop passes

    // Holds the loop between iterations while a drain is on. Cancellation of the work task still ends it.
    func parkWhileDraining() async throws {
        guard draining else {
            return
        }
        phase = .parked
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !draining {
                    continuation.resume()
                } else {
                    parked = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelPark() }
        }
        if phase == .parked {
            phase = .idle
        }
    }

    // The restart backoff, cut short when a drain begins. False means the iteration should not boot.
    func waitOutBackoff(_ seconds: TimeInterval) async throws -> Bool {
        var remaining = seconds
        while remaining > 0 {
            guard !draining else {
                return false
            }
            let step = min(remaining, 1)
            try await sleep(.seconds(step))
            remaining -= step
        }
        return !draining
    }

    func enterBooting() -> Bool {
        guard !draining else {
            return false
        }
        phase = .booting
        return true
    }

    // The last point at which the loop stops for a drain: past it, the runner is removed by the stop rule.
    func beginRegistering(_ kind: WarmRegistrationKind) -> Bool {
        guard !draining else {
            return false
        }
        self.kind = kind
        phase = kind == .script ? .busy : .registering
        return true
    }

    // Right before run.sh starts. A JIT runner is registered by now; a token runner registers in config.sh.
    func registered(name: String, id: Int?) async {
        runnerName = name
        runnerId = id
        runStartedAt = clock.instant()
        if kind == .jit, phase == .registering {
            phase = .listening
        }
        await advanceStop()
    }

    func marker(_ marker: RunnerMarker) async {
        let now = clock.instant()
        switch marker {
        case .listening:
            if phase == .registering {
                phase = .listening
            }
            await advanceStop()
        case .runningJob:
            lastJobSign = max(lastJobSign ?? now, now)
            if phase == .registering || phase == .listening {
                if vetoUntil != nil {
                    logger.warning("\(runnerName ?? label) took a job as its runner was deleted for \(purpose.goal); keeping the VM until the job ends")
                }
                vetoUntil = nil
                phase = .busy
            }
        }
    }

    // Asked when run.sh ends, before its outcome is looked at: the drain removed an idle runner that took no job.
    func endedByDrain() -> Bool {
        drainedMark && lastJobSign == nil && !jobHeld
    }

    func iterationFinished(counted: Bool) {
        if counted {
            completedRuns += 1
        }
        iteration += 1
        kind = nil
        runnerName = nil
        runnerId = nil
        runStartedAt = nil
        lastJobSign = nil
        jobHeld = false
        drainedMark = false
        deleteSentAt = nil
        vetoUntil = nil
        nextRetry = nil
        registrationGone = false
        removalGivenUp = false
        phase = .idle
    }

    func ended() {
        phase = .ended
    }

    // MARK: Calls from the drain

    func drain(purpose: DrainPurpose = .reload) async {
        draining = true
        self.purpose = purpose
        await advanceStop()
    }

    func callOff() {
        draining = false
        let continuation = parked
        parked = nil
        continuation?.resume()
    }

    // A loop that waits for a leftover VM's job holds a drain to stop, which would otherwise cut that job off. A
    // reload leaves the leftover to the restarted process instead.
    @discardableResult
    func advance() async -> WarmDrainState {
        checkVeto()
        await advanceStop()
        giveUpOnSlowRemoval()
        if draining, purpose == .stop, phase == .idle, await leftovers?.keepsLeftoverForJob() == true {
            return .keptLeftover
        }
        return state
    }

    var state: WarmDrainState {
        switch phase {
        case .idle, .parked, .ended:
            return .quiet
        case .busy:
            return .busy
        case .booting:
            return .stopping
        case .registering, .listening:
            guard drainedMark else {
                return .stopping
            }
            return removalGivenUp ? .quiet : .waitingForGitHub
        }
    }

    // Only while no job was seen: a runner that took one is busy, and its job is never cut short.
    private func giveUpOnSlowRemoval() {
        guard draining, drainedMark, !removalGivenUp, !registrationGone, lastJobSign == nil, !jobHeld, let deleteSentAt,
              clock.instant() - deleteSentAt >= Drain.removalLimit else {
            return
        }
        removalGivenUp = true
        logger.warning("\(purpose.name): GitHub has not confirmed the removal of runner \(runnerName ?? label) for \(DoctorJobs.describe(Drain.removalLimit)); \(purpose.shutdown) stops it")
    }

    // MARK: Stopping an idle runner

    private func cancelPark() {
        let continuation = parked
        parked = nil
        continuation?.resume(throwing: CancellationError())
    }

    // A token runner is known to be registered only once it listens, or two minutes after run.sh started.
    private func advanceStop() async {
        guard draining, !stopInFlight, !registrationGone, let registrations, let registrationScope, let runnerName else {
            return
        }
        let now = clock.instant()
        if phase == .registering, kind == .token, let runStartedAt, now - runStartedAt >= TrackedRunner.listeningFallback {
            phase = .listening
        }
        guard phase == .listening, nextRetry.map({ now >= $0 }) ?? true else {
            return
        }
        stopInFlight = true
        drainedMark = true
        let sentAt = deleteSentAt ?? now
        deleteSentAt = sentAt
        let registration = RecordedRegistration(apiURL: registrationScope.apiURL, app: registrationScope.app, scope: registrationScope.scope, runnerName: runnerName, runnerId: runnerId)
        let current = iteration
        Task {
            let outcome = await StopRule.apply(registration, registrations: registrations)
            self.stopAnswered(outcome, iteration: current)
        }
    }

    private func stopAnswered(_ outcome: StopOutcome, iteration answered: Int) {
        stopInFlight = false
        guard answered == iteration, let runnerName else {
            return
        }
        let now = clock.instant()
        switch outcome {
        case .gone:
            registrationGone = true
            logger.info("deleted runner \(runnerName) for \(purpose.goal)")
            if let lastJobSign, let deleteSentAt, lastJobSign >= deleteSentAt {
                logger.warning("\(runnerName) took a job as its runner was deleted for \(purpose.goal); keeping the VM until the job ends")
                phase = .busy
            } else if phase == .listening {
                // A job GitHub handed over just before the delete shows as Running job: within these seconds.
                let until = now + TrackedRunner.vetoWindow
                vetoUntil = until
                Task {
                    try? await sleep(TrackedRunner.vetoWindow)
                    self.checkVeto()
                }
            }
        case .busy(let message):
            jobHeld = true
            phase = .busy
            logger.info("runner \(runnerName) is busy: \(message); keeping it until its job ends")
            let control = control
            Task { await control.sawJob() }
        case .retry(let message):
            nextRetry = now + Self.retryInterval
            logger.warning("runner \(runnerName) is not deleted yet: \(message); trying again in \(DoctorJobs.describe(Self.retryInterval))")
        }
    }

    private func checkVeto() {
        guard let vetoUntil, clock.instant() >= vetoUntil else {
            return
        }
        self.vetoUntil = nil
        logger.info("stopping the idle runner \(runnerName ?? label) for \(purpose.goal)")
        let control = control
        Task { await control.terminateProvisioning() }
    }
}

// The stop rule's view of a warm entry's runners. Its GitHubService skips the URL cache, as GitHubRegistrations
// does, so a lookup always asks GitHub.
struct WarmRegistrations: RunnerRegistrations {
    let service: GitHubService

    var scope: (apiURL: String, app: GitHubApp, scope: RunnerScope) {
        let scope: RunnerScope = service.repository.map { .repository("\(service.organization)/\($0)") } ?? .organization(service.organization)
        return (service.host.apiURL, service.auth.app, scope)
    }

    func register(apiURL: String, app: GitHubApp, scope: RunnerScope, name: String, labels: [String], runnerGroup: String?) async -> RegistrationAnswer {
        .failed("a warm runner registers itself")
    }

    func delete(_ registration: RecordedRegistration) async -> DeleteAnswer {
        guard let id = registration.runnerId else {
            return .failed("runner \(registration.runnerName) has no id")
        }
        return await service.deleteRunner(id: id)
    }

    func check(_ registration: RecordedRegistration) async -> RunnerCheck {
        guard let id = registration.runnerId else {
            return .failed("runner \(registration.runnerName) has no id")
        }
        return await service.runner(id: id)
    }

    func find(_ registration: RecordedRegistration) async -> NameLookup {
        await service.runnerIDs(named: registration.runnerName)
    }
}
