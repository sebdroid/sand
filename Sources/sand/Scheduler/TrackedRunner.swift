import Foundation

enum RunnerReport: Sendable, Equatable {
    case phase(RunnerPhase)
    // Any recheck answer but queued: the slot is already released.
    case rechecked(JobRecheck)
    // counts says which park count the failure feeds, if any.
    case typeFailed(String, counts: ParkCount)
    // tart refused a size in the route's config: the route boots nothing more until a reload or a restart.
    case refused(TartSizeRefusal)
    // The image had to be pulled and host.disk.reserve left no room: no failure of the type.
    case pullRefused(String)
    // Listening for Jobs, which clears the type backoff.
    case markerSeen
    case listeningWithoutMarker
    case registrationFailed(String)
    case registered
    case scopeHeld(Hold)
    // A job seen and run.sh ended 0, which clears the route's boot delays.
    case finishedJob
}

protocol TrackedRunnerDelegate: Sendable {
    func runner(_ vm: String, reported report: RunnerReport) async
}

struct TrackedRunnerView: Sendable {
    let phase: RunnerPhase
    let record: OnDemandRecord
    // What its runner registered with, nil until it registers: a VM of an older copy of the image carries its version.
    var labels: [String]? = nil
}

// One on-demand runner's state from the scheduler's side: its phase, its record, its slot and memory, and every way it
// stops.
// The registration is always deleted before the VM is stopped, and a VM is gone only when Tart no longer lists it.
actor TrackedRunner: OnDemandRunnerEvents {
    static let vetoWindow: Duration = .seconds(10)
    static let listeningFallback: Duration = .seconds(120)
    // GitHub refuses to delete a runner for a few seconds after its job ends.
    static let retryAfterJobEnd: Duration = .seconds(5)
    static let vmGoneLimit: TimeInterval = 24 * 60 * 60

    nonisolated let vm: String
    private(set) var phase: RunnerPhase
    private(set) var record: OnDemandRecord
    private(set) var jobSeen = false
    private var recordWritten: Bool
    private var slot: MacOSSlots.Holder?
    private let slots: MacOSSlots?
    private var memoryHolder: MemoryBudget.Holder?
    private let memory: MemoryBudget?
    private let records: any RunnerRecordStore
    private let registrations: RunnerRegistrations
    private let teardown: VMTeardown
    private let control: RunnerControl
    private let delegate: TrackedRunnerDelegate
    private let clock: DemandClock
    private let retryInterval: Duration
    private let logger: Logger

    private var task: Task<Void, Never>?
    private var stopWanted = false
    private var operating = false
    private var sessionAlive = false
    private var sessionEnded = false
    private var retriedSoonAfterEnd = false
    private var startedAt: ContinuousClock.Instant?
    private var lastJobSign: ContinuousClock.Instant?
    private var deleteSentAt: ContinuousClock.Instant?
    private var vetoUntil: ContinuousClock.Instant?
    private var nextRetry: ContinuousClock.Instant?
    private var lastAnswer = "no answer yet"
    private var busyWait: BusyWait?
    private let waits: Bool
    private var answered = false
    private var namesTaken = 0
    private var shuttingDown = false
    private var tellDeadline: ContinuousClock.Instant?
    private var tellStarting = false
    private var tell: Task<JobEnd, Never>?
    // A job that ran when sand shut down: the stop cut it off, even when the runner reported it.
    private(set) var cutJobAtShutdown = false
    private var registrationWaiters: [CheckedContinuation<Void, Never>] = []
    private var labels: [String]?

    init(
        record: OnDemandRecord,
        phase: RunnerPhase,
        recordWritten: Bool,
        slot: MacOSSlots.Holder?,
        slots: MacOSSlots?,
        records: any RunnerRecordStore,
        registrations: RunnerRegistrations,
        teardown: VMTeardown,
        control: RunnerControl,
        delegate: TrackedRunnerDelegate,
        clock: DemandClock,
        retryInterval: Duration,
        waits: Bool = true,
        memoryHolder: MemoryBudget.Holder? = nil,
        memory: MemoryBudget? = nil,
        logger: Logger
    ) {
        vm = record.vm
        self.record = record
        self.phase = phase
        self.recordWritten = recordWritten
        self.slot = slot
        self.slots = slots
        self.records = records
        self.registrations = registrations
        self.teardown = teardown
        self.control = control
        self.delegate = delegate
        self.clock = clock
        self.retryInterval = retryInterval
        self.waits = waits
        self.memoryHolder = memoryHolder
        self.memory = memory
        self.logger = logger
    }

    var view: TrackedRunnerView {
        TrackedRunnerView(phase: phase, record: record, labels: labels)
    }

    func attach(_ task: Task<Void, Never>) {
        self.task = task
    }

    // MARK: Events from the OnDemandRunner

    func rechecked(_ answer: JobRecheck) async -> Bool {
        guard phase == .chosen, !stopWanted, !shuttingDown else {
            return false
        }
        guard case .queued = answer else {
            // Reported before gone, since the scheduler forgets a runner once it is gone.
            await releaseHolds()
            await report(.rechecked(answer))
            await setPhase(.gone)
            return false
        }
        stamp("cloning")
        guard await records.put(record) else {
            await records.discard(vm: vm)
            await releaseHolds()
            await setPhase(.gone)
            return false
        }
        recordWritten = true
        // A stop during the write already released the slot and let the runner go, and no Tart call was made.
        guard phase == .chosen, !stopWanted else {
            await records.remove(vm: vm)
            return false
        }
        await setPhase(.cloning)
        return true
    }

    func booting() async {
        if phase == .cloning, !stopWanted {
            await setPhase(.booting)
        }
    }

    func failed(stage: String, error: String) async {
        // An image pull fails before the VM exists, which a registry outage would otherwise turn into a park.
        await failed(stage: stage, error: error, counts: stage == "prepare" ? .uncounted : .vm)
    }

    func failedOutsideTheVM(stage: String, error: String) async {
        await failed(stage: stage, error: error, counts: .uncounted)
    }

    private func failed(stage: String, error: String, counts: ParkCount) async {
        guard phase == .cloning || phase == .booting, !stopWanted, !shuttingDown else {
            return
        }
        logger.warning("\(vm) failed during \(stage): \(error)")
        await report(.typeFailed("\(stage): \(error)", counts: counts))
        await destroy()
    }

    // The scheduler logs the refusal once for its route, so the runner logs nothing and only goes.
    func refused(_ refusal: TartSizeRefusal) async {
        guard phase == .cloning, !stopWanted, !shuttingDown else {
            return
        }
        await report(.refused(refusal))
        await destroy()
    }

    // The scheduler logs the refusal once for its image, so the runner logs nothing and only goes.
    func pullRefused(_ refusal: PullRefused) async {
        guard phase == .cloning, !stopWanted, !shuttingDown else {
            return
        }
        await report(.pullRefused(refusal.line))
        await destroy()
    }

    func healthCheckFailed(_ message: String) async {
        guard !shuttingDown else {
            return
        }
        switch phase {
        case .cloning, .booting:
            logger.warning("health check of \(vm) failed: \(message)")
            await report(.typeFailed("health check: \(message)", counts: .vm))
            await stopBooting()
        case .registering:
            logger.warning("health check of \(vm) failed: \(message); removing it when its registration answers")
            stopWanted = true
            await report(.typeFailed("health check: \(message)", counts: .vm))
        case .starting, .listening, .busy:
            guard !record.registrationGone else {
                return
            }
            logger.warning("health check of \(vm) failed: \(message); deleting its runner")
            await remove()
        default:
            return
        }
    }

    func registering(name: String) async -> Bool {
        guard phase == .booting || phase == .registering, !stopWanted, !shuttingDown else {
            await giveUpRegistering()
            return false
        }
        record.runnerName = name
        stamp("registering")
        guard await records.put(record) else {
            record.runnerName = nil
            await destroy()
            return false
        }
        guard phase == .booting || phase == .registering, !stopWanted, !shuttingDown else {
            await giveUpRegistering()
            return false
        }
        if phase != .registering {
            await setPhase(.registering)
        }
        return true
    }

    func registering(name: String, labels: [String]) async -> Bool {
        self.labels = labels
        return await registering(name: name)
    }

    func registered(_ answer: RegistrationAnswer) async -> RegistrationNext {
        defer {
            resumeRegistrationWaiters()
        }
        guard phase == .registering else {
            return .end
        }
        if shuttingDown {
            await registeredDuringShutdown(answer)
            return .end
        }
        switch answer {
        case .registered(let runner):
            await report(.registered)
            record.runnerId = runner.id
            stamp("registered")
            let written = await records.put(record)
            if !written {
                logger.error("not starting run.sh on \(vm): runner \(runner.id) could not be recorded")
            }
            guard written, !stopWanted else {
                await remove()
                return .end
            }
            logger.info("registered runner \(runner.name) (\(runner.id)) on \(vm)")
            sessionAlive = true
            startedAt = clock.instant()
            await setPhase(.starting)
            return .run(runner)
        case .nameTaken:
            // A 409 means another runner holds the name, so it is not sand's to look up or delete.
            namesTaken += 1
            record.runnerName = nil
            if namesTaken < 2, !stopWanted {
                return .retry
            }
            if namesTaken >= 2 {
                await report(.registrationFailed("generate-jitconfig answered 409 Conflict for two names"))
            }
            await destroy()
            return .end
        case .held(let hold):
            await report(.scopeHeld(hold))
            await remove()
            return .end
        case .heldBeforeSending(let hold):
            // No runner exists, so there is nothing to delete before the VM goes.
            await report(.scopeHeld(hold))
            record.runnerName = nil
            await destroy()
            return .end
        case .failed(let message):
            logger.warning("registration on \(vm) failed: \(message)")
            await report(.registrationFailed(message))
            await remove()
            return .end
        }
    }

    func marker(_ marker: RunnerMarker) async {
        switch marker {
        case .listening:
            switch phase {
            case .starting:
                await report(.markerSeen)
                await setPhase(.listening(since: clock.instant(), fromMarker: true))
            case let .listening(since, false):
                await report(.markerSeen)
                await setPhase(.listening(since: since, fromMarker: true))
            default:
                return
            }
        case .runningJob:
            await sawJob(at: clock.instant())
        }
    }

    func sessionEnded(exitCode: Int32?) async {
        sessionAlive = false
        sessionEnded = true
        guard !shuttingDown else {
            return
        }
        let code = exitCode.map(String.init) ?? "unknown"
        // A teardown by sand ends the session too, which is no loss.
        if exitCode == 255, phase != .destroying, phase != .vmGone, phase != .gone {
            logger.warning("session to \(vm) lost; runner state unknown")
        }
        switch phase {
        case .starting, .listening, .busy:
            var listened = phase == .busy
            if case .listening(_, true) = phase {
                listened = true
            }
            if jobSeen, exitCode == 0 {
                await report(.finishedJob)
            } else if jobSeen {
                logger.warning("run.sh on \(vm) ended (exit \(code)) after a job")
            } else {
                await report(.typeFailed("run.sh ended (exit \(code)) without a job", counts: listened ? .uncounted : .listen))
            }
            if record.registrationGone {
                await destroy()
            } else {
                await remove()
            }
        case .removing where vetoUntil != nil:
            vetoUntil = nil
            await destroy()
        default:
            return
        }
    }

    // MARK: Calls from the scheduler

    func stop() async {
        guard !shuttingDown else {
            return
        }
        switch phase {
        case .chosen:
            stopWanted = true
            task?.cancel()
            await releaseHolds()
            await setPhase(.gone)
        case .cloning, .booting:
            await stopBooting()
        case .registering:
            stopWanted = true
        case .starting, .listening:
            await remove()
        default:
            return
        }
    }

    // The runner's name in a snapshot taken at `takenAt`, which counts for the veto only when taken after the DELETE.
    func seenBusy(takenAt: ContinuousClock.Instant) async {
        await sawJob(at: takenAt)
    }

    func tick() async {
        guard !operating, !shuttingDown else {
            return
        }
        let now = clock.instant()
        switch phase {
        case .starting:
            if let startedAt, now - startedAt >= Self.listeningFallback {
                await setPhase(.listening(since: now, fromMarker: false))
                await report(.listeningWithoutMarker)
            }
        case .removing:
            if let vetoUntil {
                if now >= vetoUntil {
                    self.vetoUntil = nil
                    await destroy()
                }
            } else if isDue(now) {
                await remove()
            }
        case .kept:
            busyWait?.remind(at: now, logger: logger)
            if isDue(now) {
                await remove()
            }
        case .vmGone:
            // GitHub is asked at least once by this process, so a host that was off for a day gives up nothing
            // GitHub would have agreed to delete.
            if answered, clock.date().timeIntervalSince(record.phaseSince) >= Self.vmGoneLimit {
                let id = record.runnerId.map { "\($0) " } ?? ""
                logger.error("gave up deleting runner \(id)(\(record.runnerName ?? "")) at \(DoctorJobs.describe(record.scope)): \(lastAnswer); delete it in GitHub's runner settings")
                await records.remove(vm: vm)
                await setPhase(.gone)
            } else if isDue(now) {
                await remove()
            }
        case .destroying:
            await destroy()
        default:
            return
        }
    }

    // MARK: Stopping

    // No request went out under the name just written. A stop that waits for a registration answer has nobody
    // else to end the VM, while a stop in booting ends it itself.
    private func giveUpRegistering() async {
        record.runnerName = nil
        resumeRegistrationWaiters()
        if phase == .registering, !shuttingDown {
            await destroy()
        }
    }

    private var pendingRegistration: RecordedRegistration? {
        guard let name = record.runnerName, !record.registrationGone else {
            return nil
        }
        return RecordedRegistration(apiURL: record.apiURL, app: record.app, scope: record.scope, runnerName: name, runnerId: record.runnerId)
    }

    private func isDue(_ now: ContinuousClock.Instant) -> Bool {
        nextRetry.map { now >= $0 } ?? true
    }

    private func sawJob(at instant: ContinuousClock.Instant) async {
        jobSeen = true
        await control.sawJob()
        lastJobSign = max(lastJobSign ?? instant, instant)
        switch phase {
        case .starting, .listening:
            await setPhase(.busy)
        case .removing where vetoUntil != nil && sessionAlive:
            if let deleteSentAt, instant >= deleteSentAt {
                vetoUntil = nil
                logger.warning("\(vm) took a job after its runner was deleted; keeping the VM until the job ends")
                await setPhase(.busy)
            }
        default:
            return
        }
    }

    // A teardown while a clone still runs could miss the VM the clone then creates, so it waits for the task.
    private func stopBooting() async {
        stopWanted = true
        operating = true
        await setPhase(.destroying)
        task?.cancel()
        await task?.value
        operating = false
        await destroy()
    }

    private func remove() async {
        guard !operating else {
            return
        }
        guard let registration = pendingRegistration else {
            await destroy()
            return
        }
        operating = true
        switch phase {
        case .registering, .starting, .listening, .busy:
            deleteSentAt = clock.instant()
            await setPhase(.removing)
        default:
            break
        }
        // A job sign counts from the first DELETE of this removal: a retry's 204 may only confirm an earlier one.
        let sentAt = deleteSentAt ?? clock.instant()
        deleteSentAt = sentAt
        let endedBeforeDelete = sessionEnded && !retriedSoonAfterEnd
        let outcome = await StopRule.apply(registration, registrations: registrations)
        operating = false
        answered = true
        if shuttingDown {
            await recordDuringShutdown(outcome, of: registration)
            return
        }
        switch outcome {
        case .gone:
            lastAnswer = "deleted"
            logger.info("deleted runner \(registration.runnerName) of \(vm)")
            record.registrationGone = true
            if phase == .vmGone {
                await records.remove(vm: vm)
                await setPhase(.gone)
            } else if sessionAlive {
                if let lastJobSign, lastJobSign >= sentAt {
                    await records.put(record)
                    logger.warning("\(vm) took a job as its runner was deleted; keeping the VM until the job ends")
                    await setPhase(.busy)
                } else {
                    // A job GitHub handed over just before the delete shows as Running job: within these seconds.
                    vetoUntil = clock.instant() + Self.vetoWindow
                    await records.put(record)
                }
            } else {
                await records.put(record)
                await destroy()
            }
        case .busy(let message):
            lastAnswer = "busy: \(message)"
            jobSeen = true
            await control.sawJob()
            if sessionAlive {
                log(outcome, of: registration)
                nextRetry = nil
                await setPhase(.busy)
            } else {
                // Only the first 422 after the session ended is retried soon; a job that runs on is retried per poll.
                retriedSoonAfterEnd = retriedSoonAfterEnd || endedBeforeDelete
                await keepOrDestroy(retryIn: endedBeforeDelete ? Self.retryAfterJobEnd : retryInterval, after: outcome, of: registration)
            }
        case .retry(let message):
            lastAnswer = message
            if sessionAlive {
                log(outcome, of: registration)
                nextRetry = clock.instant() + retryInterval
            } else {
                await keepOrDestroy(retryIn: retryInterval, after: outcome, of: registration)
            }
        }
    }

    private func log(_ outcome: StopOutcome, of registration: RecordedRegistration) {
        switch outcome {
        case .gone:
            return
        case .busy(let message):
            logger.info("runner \(registration.runnerName) of \(vm) is busy: \(message)")
        case .retry(let message):
            logger.warning("runner \(registration.runnerName) of \(vm) is not deleted yet: \(message)")
        }
    }

    // With no session sand cannot tell whether the runner holds a job, so a running VM is kept until GitHub agrees.
    private func keepOrDestroy(retryIn delay: Duration, after outcome: StopOutcome, of registration: RecordedRegistration) async {
        nextRetry = clock.instant() + delay
        guard phase != .vmGone else {
            log(outcome, of: registration)
            return
        }
        guard await teardown.isRunning(vm) else {
            log(outcome, of: registration)
            await destroy()
            return
        }
        if record.phase != "kept" {
            stamp("kept")
            await records.put(record)
        }
        if phase != .kept {
            await setPhase(.kept)
        }
        guard waits else {
            log(outcome, of: registration)
            return
        }
        if busyWait == nil {
            busyWait = BusyWait(runner: registration.runnerName, vm: vm)
        }
        busyWait?.answered(outcome, at: clock.instant(), logger: logger)
    }

    private func destroy() async {
        guard !operating else {
            return
        }
        operating = true
        if phase != .destroying {
            await setPhase(.destroying)
        }
        if recordWritten, record.phase != "destroying" {
            stamp("destroying")
            await records.put(record)
        }
        let confirmed = await teardown.destroy(vm)
        operating = false
        guard confirmed else {
            logger.warning("VM \(vm) is still listed after its teardown; retrying")
            return
        }
        await releaseHolds()
        // ssh to a stopped guest would otherwise wait out its keepalive.
        await control.terminateProvisioning()
        if pendingRegistration != nil {
            stamp("vmGone")
            await records.put(record)
            nextRetry = clock.instant() + retryInterval
            await setPhase(.vmGone)
            return
        }
        if recordWritten {
            await records.remove(vm: vm)
        }
        await setPhase(.gone)
    }

    // MARK: Shutdown

    // True when the runner holds a job and was told to stop it. The teardown waits for its report.
    func shutdownTell(by deadline: ContinuousClock.Instant) async -> Bool {
        shuttingDown = true
        tellDeadline = deadline
        if phase == .busy || (jobSeen && sessionAlive) {
            cutJobAtShutdown = true
        }
        return await startTell()
    }

    private func startTell() async -> Bool {
        guard tell == nil, !tellStarting, sessionAlive, let tellDeadline else {
            return false
        }
        tellStarting = true
        let holds = await control.holdForStop()
        tellStarting = false
        guard holds else {
            return false
        }
        cutJobAtShutdown = true
        let control = control
        tell = Task { await control.endJob(by: tellDeadline) }
        return true
    }

    // One DELETE for a runner with an ID that holds no job. A runner still registering is left to its answer,
    // which the caller waits for no longer than its own limit.
    func shutdownDelete() async {
        shuttingDown = true
        if phase == .registering {
            await withCheckedContinuation { registrationWaiters.append($0) }
            return
        }
        guard phase != .busy, !operating, let registration = pendingRegistration, registration.runnerId != nil else {
            return
        }
        operating = true
        let outcome = await StopRule.apply(registration, registrations: registrations)
        operating = false
        await recordDuringShutdown(outcome, of: registration)
    }

    // Every VM goes at shutdown, whatever its registration answered. A record that still names a registration
    // stays for the next start.
    func shutdownTeardown() async {
        shuttingDown = true
        defer {
            resumeRegistrationWaiters()
        }
        let jobEnd = await tell?.value
        switch phase {
        case .gone:
            return
        case .vmGone:
            if pendingRegistration == nil {
                await records.remove(vm: vm)
                await setPhase(.gone)
            }
            return
        case .chosen:
            task?.cancel()
            await releaseHolds()
            await setPhase(.gone)
            return
        case .cloning, .booting:
            task?.cancel()
            await task?.value
        default:
            break
        }
        if phase != .destroying {
            await setPhase(.destroying)
        }
        if recordWritten, record.phase != "destroying" {
            stamp("destroying")
            await records.put(record)
        }
        // The runner reported its job, so GitHub may let it go now rather than at the next start. The DELETE runs
        // while the VM stops, so that both fit the signal's cleanup limit.
        let reported = jobEnd == .reported ? pendingRegistration.flatMap { $0.runnerId == nil ? nil : $0 } : nil
        let deletion = reported.map { registration in
            Task { [registrations] in await StopRule.apply(registration, registrations: registrations) }
        }
        let stopTimeout = VMDestroyer.stopTimeout(by: tellDeadline.map { $0 + RunnerControl.vmStopWindow })
        guard await teardown.destroy(vm, stopTimeout: stopTimeout) else {
            logger.warning("VM \(vm) is still listed after its teardown at shutdown")
            if let deletion, let reported {
                await recordDuringShutdown(await deletion.value, of: reported)
            }
            return
        }
        await releaseHolds()
        await control.terminateProvisioning()
        if let registration = pendingRegistration {
            stamp("vmGone")
            await records.put(record)
            await setPhase(.vmGone)
            if let deletion {
                await recordDuringShutdown(await deletion.value, of: registration)
            }
        } else {
            if recordWritten {
                await records.remove(vm: vm)
            }
            await setPhase(.gone)
        }
    }

    private func registeredDuringShutdown(_ answer: RegistrationAnswer) async {
        switch answer {
        case .registered(let runner):
            record.runnerId = runner.id
            stamp("registered")
            await records.put(record)
            await remove()
        case .nameTaken, .heldBeforeSending:
            record.runnerName = nil
            await records.put(record)
        case .held, .failed:
            return
        }
    }

    private func recordDuringShutdown(_ outcome: StopOutcome, of registration: RecordedRegistration) async {
        switch outcome {
        case .gone:
            logger.info("deleted runner \(registration.runnerName) of \(vm)")
            record.registrationGone = true
            if phase == .vmGone {
                await records.remove(vm: vm)
                await setPhase(.gone)
            } else {
                await records.put(record)
            }
        case .busy(let message):
            lastAnswer = message
            logger.warning("runner \(registration.runnerName) of \(vm) is not deleted at shutdown: \(message)")
            cutJobAtShutdown = true
            // A job GitHub handed over before Running job: showed: its runner is told as the busy ones were.
            await control.sawJob()
            _ = await startTell()
        case .retry(let message):
            lastAnswer = message
            logger.warning("runner \(registration.runnerName) of \(vm) is not deleted at shutdown: \(message)")
        }
    }

    private func resumeRegistrationWaiters() {
        let waiters = registrationWaiters
        registrationWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: Helpers

    private func stamp(_ recordPhase: String) {
        record.phase = recordPhase
        record.phaseSince = clock.date()
    }

    // Once the VM is gone, or was never made.
    private func releaseHolds() async {
        if let slot {
            self.slot = nil
            await slots?.release(slot)
        }
        if let memoryHolder {
            self.memoryHolder = nil
            await memory?.release(memoryHolder)
        }
    }

    private func setPhase(_ next: RunnerPhase) async {
        guard phase != .gone else {
            return
        }
        phase = next
        await report(.phase(next))
    }

    private func report(_ report: RunnerReport) async {
        await delegate.runner(vm, reported: report)
    }
}
