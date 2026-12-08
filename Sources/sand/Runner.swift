import Foundation
import Synchronization

enum WarmPhase: Sendable, Equatable {
    case booting
    case started(runnerName: String)
    case listening
    case busy
    case finished(jobSeen: Bool, exitCode: Int32?)
}

protocol RunnerObserver: Sendable {
    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async
    func warmRunner(_ vm: String, registeredWith labels: [String]) async
}

extension RunnerObserver {
    func warmRunner(_ vm: String, registeredWith labels: [String]) async {}
}

enum IterationOutcome: Sendable, Equatable {
    case ran
    // Stopped for a drain before it took a job; it is no run and no failure.
    case drained
}

struct WarmRunnerInfo: Sendable {
    let vm: String
    let routeIndex: Int
    let apiURL: String
    let scope: RunnerScope
}

// The park book a warm loop reports to, with its unit and the unit its runner feeds when run.sh never listened.
struct WarmParking: Sendable {
    let parks: TypeParks
    let unit: ParkUnit
    var listenUnit: ParkUnit? = nil

    var units: [ParkUnit] {
        [unit] + (listenUnit.map { $0 == unit ? [] : [$0] } ?? [])
    }
}

struct Runner: Sendable {
    let tart: Tart
    let github: GitHubService?
    let provisioner: GitHubProvisioner
    let runnerVersionResolver: GitHubRunnerVersionResolver
    let runnerCache: RunnerCache
    let imageRefresh: ImageRefreshCoordinator?
    let config: Config.RunnerConfig
    let shutdownCoordinator: VMShutdownCoordinator
    let control: RunnerControl
    let vmName: String
    let macOSSlots: MacOSSlots?
    let memory: MemoryBudget?
    let hostLive: HostLive?
    let hostDisk: HostDisk?
    let observer: RunnerObserver?
    let drain: WarmDrainHandle?
    let leftovers: WarmLeftovers?
    let stopRegistrations: WarmRegistrations?
    let scriptInput: ScriptInputHolder
    let budget: RunBudget?
    let parking: WarmParking?
    // Set when every warm loop has a stopAfter and nothing boots on demand. Once the other loops used up their runs,
    // sand would sit with nothing left to run, so a park until a reload ends the loop, and sand exits once the others
    // have ended too.
    let parkEndsRun: Bool
    private let guestDetector: GuestOSDetector
    private let iteration = WarmIteration()
    private let attempt = WarmAttempt()
    private let slotSettled = Flag()
    private let logger: Logger
    private let vmLogger: Logger
    private let restartBackoff: RestartBackoff
    private let lifecycle: VMLifecycle
    private let scriptWorkingSleep: WarmLeftovers.Sleep
    static let defaultSSHRetryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30, 30, 30, 30, 30]
    static let defaultSSHWaitInterval: TimeInterval = 1
    // ConnectTimeout only covers the TCP connect and the ssh handshake, not authentication or the command.
    static let defaultHealthCheckProbeTimeout: TimeInterval = 60
    static let healthCheckMaxProbeErrors = 3
    static let sleep: WarmLeftovers.Sleep = { duration in try await Task.sleep(for: duration) }
    // How long run.sh may take to exit once its runner has said the job ended and GitHub has let the runner go.
    static let jobEndGrace: Duration = .seconds(30)
    // A refused agent can retry for minutes before it exits, and a health check pass cannot tell that from work, so a
    // script VM whose command has not exited 0 works only once the command has run this long.
    static let scriptWorkingAfter: Duration = .seconds(300)

    var sshFiles: SSHFileStore? {
        lifecycle.sshFiles
    }

    enum RunnerError: LocalizedError {
        case missingGitHub
        case missingScript
        case invalidMountHostPath(String)
        case cannotCreateDirectory(path: String, reason: String)
        case vmExitedBeforeIP
        case unsupportedRunnerPlatform(String)

        var errorDescription: String? {
            switch self {
            case .missingGitHub:
                return "the github provisioner has no GitHub App configured"
            case .missingScript:
                return "the script provisioner has no run command"
            case let .invalidMountHostPath(path):
                return "mount host path is not a directory: \(path)"
            case let .cannotCreateDirectory(path, reason):
                return "cannot create directory \(path): \(reason)"
            case .vmExitedBeforeIP:
                return "the VM exited before it got an IP address"
            case let .unsupportedRunnerPlatform(output):
                return "unsupported runner platform: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
        }
    }

    init(
        tart: Tart,
        github: GitHubService?,
        provisioner: GitHubProvisioner,
        runnerVersionResolver: GitHubRunnerVersionResolver,
        runnerCache: RunnerCache,
        config: Config.RunnerConfig,
        shutdownCoordinator: VMShutdownCoordinator,
        control: RunnerControl,
        vmName: String,
        logLabel: String,
        logLevel: LogLevel,
        logSink: LogFileSink?,
        imageRefresh: ImageRefreshCoordinator? = nil,
        sshRetryDelays: [TimeInterval] = Runner.defaultSSHRetryDelays,
        sshWaitInterval: TimeInterval = Runner.defaultSSHWaitInterval,
        healthCheckProbeTimeout: TimeInterval = Runner.defaultHealthCheckProbeTimeout,
        macOSSlots: MacOSSlots? = nil,
        memory: MemoryBudget? = nil,
        hostLive: HostLive? = nil,
        hostDisk: HostDisk? = nil,
        guestDetector: GuestOSDetector = GuestOSDetector(),
        observer: RunnerObserver? = nil,
        drain: WarmDrainHandle? = nil,
        leftovers: WarmLeftovers? = nil,
        registrations: WarmRegistrations? = nil,
        restartBackoff: RestartBackoffPolicy = .standard,
        sshFiles: SSHFileStore? = nil,
        scriptInput: ScriptInputHolder = ScriptInputHolder(),
        budget: RunBudget? = nil,
        toolCacheAttachment: ToolCacheAttachment = .flockOnly,
        parking: WarmParking? = nil,
        limitRefusals: MacOSLimitRefusals = .shared,
        parkEndsRun: Bool = false,
        // The suspending clock stops while the Mac sleeps, as the guest and its command do.
        scriptWorkingSleep: @escaping WarmLeftovers.Sleep = { duration in try await Task.sleep(for: duration, clock: .suspending) }
    ) {
        self.parking = parking
        self.parkEndsRun = parkEndsRun
        self.scriptWorkingSleep = scriptWorkingSleep
        self.tart = tart
        self.scriptInput = scriptInput
        self.budget = budget
        self.restartBackoff = RestartBackoff(policy: restartBackoff)
        self.github = github
        self.provisioner = provisioner
        self.runnerVersionResolver = runnerVersionResolver
        self.runnerCache = runnerCache
        self.imageRefresh = imageRefresh
        self.config = config
        self.shutdownCoordinator = shutdownCoordinator
        self.control = control
        self.vmName = vmName
        self.macOSSlots = macOSSlots
        self.memory = memory
        self.hostLive = hostLive
        self.hostDisk = hostDisk
        self.observer = observer
        self.drain = drain
        self.leftovers = leftovers
        stopRegistrations = registrations ?? github.map(WarmRegistrations.init)
        self.guestDetector = guestDetector
        let logger = Logger(label: "host.\(logLabel)", minimumLevel: logLevel, sink: logSink)
        let vmLogger = Logger(label: "vm.\(logLabel)", minimumLevel: logLevel, sink: logSink)
        self.logger = logger
        self.vmLogger = vmLogger
        var lifecycle = VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: imageRefresh,
            runnerVersionResolver: runnerVersionResolver,
            runnerCache: runnerCache,
            guestDetector: guestDetector,
            coordinator: shutdownCoordinator,
            control: control,
            toolCache: ToolCacheDisk(detector: guestDetector, attachment: toolCacheAttachment),
            sshRetryDelays: sshRetryDelays,
            sshWaitInterval: sshWaitInterval,
            healthCheckProbeTimeout: healthCheckProbeTimeout,
            logger: logger,
            vmLogger: vmLogger,
            sshFiles: sshFiles
        )
        lifecycle.limitRefusals = limitRefusals
        self.lifecycle = lifecycle
    }

    func run() async throws {
        let asking = leftovers.map { leftovers in
            Task {
                while true {
                    do {
                        try await leftovers.askSleep(WarmRecords.retryInterval)
                    } catch {
                        return
                    }
                    await leftovers.askVMGone()
                }
            }
        }
        do {
            try await runIterations()
        } catch {
            asking?.cancel()
            await leftovers?.end()
            await drain?.ended()
            await releaseHolds()
            throw error
        }
        asking?.cancel()
        await leftovers?.end()
        await drain?.ended()
        await releaseHolds()
    }

    private func releaseHolds() async {
        await macOSSlots?.release(.warm(vmName))
        await memory?.release(.warm(vmName))
        await hostDisk?.forget(vmName)
    }

    // A drained or failed iteration counts as no run, so stopAfter counts only runs that completed, here or before a
    // reload, and a failed run is tried again after the restart backoff, as in a loop without a stopAfter. The budget
    // is shared by every warm loop of a runner type.
    private func runIterations() async throws {
        if let budget {
            while await budget.hasRoom {
                try Task.checkCancellation()
                try await leftovers?.settle()
                try await drain?.parkWhileDraining()
                if let unit = await parkedUnit() {
                    try await sitOutPark(unit)
                    continue
                }
                guard await budget.claim() else {
                    return
                }
                let outcome: IterationOutcome
                do {
                    outcome = try await runOnce()
                } catch where error is CancellationError || Task.isCancelled {
                    await budget.finish(counted: false)
                    await reportFinished()
                    throw CancellationError()
                } catch let parked as UnitParked {
                    await budget.finish(counted: false)
                    try await sitOutPark(parked.unit)
                    continue
                } catch let refusal as TartSizeRefusal {
                    await budget.finish(counted: false)
                    try await waitForConfigChange(Self.parkLine(refusal, vm: vmName))
                } catch let parked as WarmParked {
                    await budget.finish(counted: false)
                    try await waitForConfigChange(parked.line)
                } catch {
                    await budget.finish(counted: false)
                    await handleStageFailure(error, stage: "runOnce", healthCheckState: nil)
                    await shutdownCoordinator.cleanup(reason: "runOnce failed")
                    await drain?.iterationFinished()
                    await reportFinished()
                    continue
                }
                await reportFinished()
                guard !Task.isCancelled else {
                    await budget.finish(counted: false)
                    throw CancellationError()
                }
                guard outcome == .ran else {
                    await budget.finish(counted: false)
                    await drain?.iterationFinished()
                    continue
                }
                if let reason = await restartBackoff.snapshot().pendingReason, reason != .provisionerExited {
                    await budget.finish(counted: false)
                    await drain?.iterationFinished()
                    logger.warning("run did not complete (vm=\(vmName)): \(reason); it does not count toward stopAfter")
                    continue
                }
                await budget.finish(counted: true)
                await drain?.iterationFinished()
            }
            return
        }
        while true {
            // A finished run can schedule a zero backoff, so the backoff sleep alone doesn't see cancellation.
            try Task.checkCancellation()
            try await leftovers?.settle()
            try await drain?.parkWhileDraining()
            if let unit = await parkedUnit() {
                try await sitOutPark(unit)
                continue
            }
            do {
                try await runOnce()
                await drain?.iterationFinished()
            } catch where error is CancellationError || Task.isCancelled {
                // A cancelled tart or GitHub call can surface as its own error type; report it as cancellation, not a failure.
                await reportFinished()
                throw CancellationError()
            } catch let parked as UnitParked {
                try await sitOutPark(parked.unit)
                continue
            } catch let refusal as TartSizeRefusal {
                try await waitForConfigChange(Self.parkLine(refusal, vm: vmName))
            } catch let parked as WarmParked {
                try await waitForConfigChange(parked.line)
            } catch {
                // A transient failure (e.g. two slots cloning the same image at once) must not
                // retire this slot for good: sand keeps running the other slots, so launchd never restarts it.
                // The next runOnce waits out the backoff, which grows while the same failure repeats.
                await handleStageFailure(error, stage: "runOnce", healthCheckState: nil)
                // No-op when the failing stage already cleaned up; otherwise don't keep the VM through the backoff.
                await shutdownCoordinator.cleanup(reason: "runOnce failed")
                await drain?.iterationFinished()
            }
            await reportFinished()
        }
    }

    private func report(_ phase: WarmPhase) async {
        await observer?.warmRunner(vmName, didEnter: phase)
    }

    // Every iteration ends here, with its VM gone, so a boot that failed before its runner started gives its disk
    // allowance back before the restart backoff.
    private func reportFinished() async {
        await hostDisk?.forget(vmName)
        guard observer != nil else {
            return
        }
        let (jobSeen, exitCode) = iteration.take()
        await report(.finished(jobSeen: jobSeen, exitCode: exitCode))
    }

    // Only with an observer, a drain handle or a listening hook: the markers are read from run.sh's output and
    // passed on in order.
    private func runListener(
        _ commands: [String],
        input: CommandInput?,
        ssh: SSHClient,
        healthCheckState: HealthCheckState,
        healthCheckWait: HealthCheckWait,
        secret: String,
        listening: (@Sendable () async -> Void)? = nil
    ) async -> ProvisionerSequenceOutcome {
        let ticket = attempt.ticket
        guard observer != nil || drain != nil || listening != nil || ticket != nil else {
            return await lifecycle.runCommands(commands, ssh: ssh, healthCheckState: healthCheckState, secrets: [secret], input: input, healthCheckWait: healthCheckWait)
        }
        let stream = RunnerMarkerStream()
        let forwarding = Task { [vmName, iteration, observer, drain] in
            for await marker in stream.markers {
                await drain?.marker(marker)
                switch marker {
                case .listening:
                    await ticket?.succeeded("printed Listening for Jobs")
                    await listening?()
                    await observer?.warmRunner(vmName, didEnter: .listening)
                case .runningJob:
                    iteration.sawJob()
                    await ticket?.succeeded("took a job")
                    await observer?.warmRunner(vmName, didEnter: .busy)
                }
            }
        }
        let outcome = await lifecycle.runCommands(commands, ssh: ssh, healthCheckState: healthCheckState, secrets: [secret], lines: stream.lines, input: input, healthCheckWait: healthCheckWait)
        stream.finish()
        await forwarding.value
        // Every outcome sets the code, so a step that completed before a later one failed leaves no 0 behind.
        switch outcome {
        case .completed:
            iteration.exited(0)
        case .failed(ProcessRunnerError.failed(let exitCode, _, _, _)):
            iteration.exited(exitCode)
        case .failed, .healthCheckFailed:
            iteration.exited(nil)
        }
        return outcome
    }

    // A guest too busy to answer the health check may still finish its job, so while the VM runs and GitHub calls its
    // runner busy, neither the session nor the VM ends, and GitHub is asked again every round. Returns once the VM may go.
    private func waitWhileBusy(after message: String, live: LiveRegistration) async {
        let teardown = VMTeardown(tart: tart, logger: logger, runnerTrees: runnerCache.trees)
        guard await control.sessionHoldsJob, await teardown.isRunning(vmName) else {
            return
        }
        logger.info("health check of \(vmName) failed during a job (\(message)); asking GitHub before the VM goes")
        var wait = BusyWait(runner: live.name, vm: vmName)
        while !Task.isCancelled {
            let outcome = await live.ask()
            guard outcome != .gone else {
                // GitHub lets a runner go a few seconds before run.sh exits after its job, and that exit, which
                // cancels this wait, makes it a finished run.
                if await control.sessionJobEnded, await teardown.isRunning(vmName) {
                    try? await live.sleep(Self.jobEndGrace)
                }
                return
            }
            wait.answered(outcome, at: live.clock.instant(), logger: logger)
            do {
                try await live.sleep(WarmRecords.retryInterval)
            } catch {
                return
            }
            wait.remind(at: live.clock.instant(), logger: logger)
            guard await teardown.isRunning(vmName) else {
                return
            }
        }
    }

    // After the prepare, so a pulled image's guest and size are known. The slot and the memory are kept until run()
    // ends, and the memory is asked for again before every boot, since an image refresh can change the image's size.
    private func takeHolds() async throws {
        let size = try memory.map { $0.limitsMemory ? try memorySize() : 0 }
        let cores = memory?.coreBudget == nil ? 0 : guestDetector.cpuCount(for: config.vm) ?? 0
        do {
            if let macOSSlots, !slotSettled.isSet {
                let guest = guestDetector.guest(for: config.vm)
                if let memory, let size, guest != .linux {
                    // On-demand boots stop waiting for the size now. An entry past the macOS slots waits for another
                    // warm entry to end, so it reserves nothing until it has its slot.
                    if await macOSSlots.isInLine(vmName) {
                        try await memory.setWarmSize(vmName, mb: size, cores: cores)
                    } else {
                        await memory.release(.warm(vmName))
                    }
                }
                _ = try await macOSSlots.acquireWarm(vmName, guest: guest, logger: logger)
                slotSettled.set()
            }
            if let memory, let size {
                try await memory.acquireWarm(vmName, mb: size, cores: cores, logger: logger)
                try await hostLive?.waitForRoom(vmName, mb: size, cores: cores, budget: memory, logger: logger)
            }
        } catch let never as MemoryNeverFits {
            throw WarmParked(line: "\(vmName) needs \(MemoryText.describe(never.needMb)), more than the \(MemoryText.describe(never.budgetMb)) for guests on this Mac; it boots nothing until the config is reloaded or sand restarts")
        } catch let never as CoresNeverFit {
            throw WarmParked(line: "\(vmName) needs \(never.need) cores, more than the \(never.budget) cores for guests on this Mac; it boots nothing until the config is reloaded or sand restarts")
        }
        try await hostDisk?.waitForBoot(vmName, runnerCache: config.vm.runnerCacheFolder, logger: logger)
    }

    private func memorySize() throws -> Int {
        let unreadable: String
        switch guestDetector.memoryMb(for: config.vm) {
        case .known(let mb, _):
            return MemoryLimit.counted(mb)
        case .notPulled:
            unreadable = guestDetector.configURL(for: config.vm.source)?.path ?? config.vm.source.resolvedSource
        case .unreadable(let path):
            unreadable = path
        }
        throw WarmParked(line: "cannot read the memory size of \(config.vm.source.resolvedSource) from Tart's config.json (\(unreadable)); set vm.hardware.ramGb on \(vmName), or host.memory: unlimited; \(vmName) boots no VM until the config is reloaded or sand restarts")
    }

    // A pull that keeps failing would otherwise hold every on-demand boot back for as long as it fails.
    private func prepareSource() async throws {
        do {
            try await prepareWhenThereIsRoom()
        } catch {
            if !(error is CancellationError), !Task.isCancelled, let memory, await memory.forgetUnknownSize(vmName) {
                logger.warning("cannot pull the image of \(vmName), so its memory size stays unknown and on-demand VMs no longer wait for it; set vm.hardware.ramGb on \(vmName) to count it from the start")
            }
            throw error
        }
    }

    // A pull that would leave less than host.disk.reserve free starts nothing; the entry reads the disk again every
    // 15 seconds and logs once.
    private func prepareWhenThereIsRoom() async throws {
        while true {
            do {
                try await lifecycle.prepareSource()
                return
            } catch let refused as PullRefused {
                guard let hostDisk else {
                    throw refused
                }
                try await hostDisk.waitForPull(config.vm.source.resolvedSource, logger: logger)
            }
        }
    }

    @discardableResult
    private func runOnce() async throws -> IterationOutcome {
        let stopAfterLabel = config.stopAfter.map(String.init) ?? "nil"
        logger.debug("runOnce start (vm=\(vmName), stopAfter=\(stopAfterLabel))")
        attempt.begin(parking.map { ParkTicket(parks: $0.parks, unit: $0.unit, listenUnit: $0.listenUnit, vm: vmName) })
        guard try await applyRestartBackoffIfNeeded() else {
            return .drained
        }
        let name = vmName
        let provisionerConfig = config.provisioner
        try await prepareSource()
        try await takeHolds()
        // Another loop or the scheduler can park the unit while this one waits out its backoff, a pull or a hold.
        try await throwIfParked()
        if let drain, !(await drain.enterBooting()) {
            logger.info("not booting \(name): sand is \(await drain.purpose.draining)")
            return .drained
        }
        await report(.booting)
        let share = try await lifecycle.prepareRunnerShare(name: name)
        attempt.enter(.clone)
        var attachments = try await lifecycle.cloneFresh(name: name, deleteLeftover: true)
        attachments.mounts += share.map { [$0.mount] } ?? []
        attempt.enter(.boot)
        let ssh: SSHClient
        switch try await lifecycle.boot(name: name, attachments: attachments) {
        case let .ready(_, _, readySSH):
            ssh = readySSH
        case .ipNotReady:
            let parked = await recordFailure("boot: \(OnDemandRunnerError.ipNotReady)")
            await scheduleRestart(reason: .ipNotReady, endsLoop: parked)
            await shutdownCoordinator.cleanup(reason: "resolve VM IP failed")
            return .ran
        case .sshNotReady:
            let parked = await recordFailure("boot: \(OnDemandRunnerError.sshNotReady)")
            await scheduleRestart(reason: .sshNotReady, endsLoop: parked)
            await shutdownCoordinator.cleanup(reason: "ssh not ready")
            return .ran
        case .untrusted(let reason):
            let parked = await recordFailure("boot: \(OnDemandRunnerError.untrusted(reason))")
            await scheduleRestart(reason: .stageFailed("ssh verify"), endsLoop: parked)
            await shutdownCoordinator.cleanup(reason: "ssh verify failed")
            return .ran
        case .refusedBesideSuspendedBuilder:
            await lifecycle.limitRefusals.refusedBesideSuspendedBuilder()
            let parked = await recordFailure("boot: \(OnDemandRunnerError.refusedBesideSuspendedBuilder)", counts: .uncounted)
            await scheduleRestart(reason: .ipNotReady, endsLoop: parked)
            await shutdownCoordinator.cleanup(reason: "refused at Apple's limit")
            return .ran
        }
        if let drain, await drain.draining {
            await shutdownCoordinator.cleanup(reason: "\(await drain.purpose.name): not running preRun")
            return .drained
        }
        attempt.enter(.preRun)
        do {
            try await lifecycle.runPreRun(ssh: ssh)
        } catch {
            await handleStageFailure(error, stage: "preRun", healthCheckState: nil)
            await shutdownCoordinator.cleanup(reason: "preRun failed")
            return .ran
        }
        let healthCheckState = HealthCheckState()
        logger.debug("healthCheck task preparing (vm=\(name))")
        let work = provisionerConfig.type == .script
            ? attempt.ticket.map { ScriptWork(ticket: $0, how: "ran its command for \(DoctorJobs.describe(Self.scriptWorkingAfter)) and passed its health check") }
            : nil
        let healthCheckTask = lifecycle.startHealthCheck(name: name, state: healthCheckState, identity: ssh.identity, onPass: {
            work?.passed()
        })
        await control.setHealthCheckTask(healthCheckTask)
        func stopHealthCheck(_ task: Task<Void, Never>) async {
            logger.debug("healthCheck task cancel requested")
            task.cancel()
            await control.clearHealthCheckTask()
        }
        do {
            switch provisionerConfig.type {
            case .script:
                guard let script = provisionerConfig.script else {
                    throw RunnerError.missingScript
                }
                var scriptDrain: WarmDrainHandle.ScriptDrain?
                if let command = script.drain {
                    scriptDrain = { [lifecycle] attempt in await lifecycle.runDrainCommand(command, ssh: ssh, attempt: attempt) }
                }
                if let drain, !(await drain.beginRegistering(.script, scriptDrain: scriptDrain)) {
                    return await stopForDrain(healthCheckTask, reason: "\(await drain.purpose.name): not starting the script")
                }
                logger.info("run script provisioner")
                await hostDisk?.settle(vmName)
                attempt.enter(.script)
                let values = scriptInput.current
                let input = values.commandInput(vm: name, names: script.secretNames)
                work?.commandStarted(after: Self.scriptWorkingAfter, sleep: scriptWorkingSleep)
                let outcome = await lifecycle.runCommands([script.run], ssh: ssh, healthCheckState: healthCheckState, secrets: values.values, input: input, healthCheckWait: .endsCommand)
                await work?.end()
                if let drain, await drain.settleScriptDrain() {
                    return await stopForDrain(healthCheckTask, reason: "\(await drain.purpose.name): the script exited after its drain command")
                }
                switch outcome {
                case .completed:
                    // The command's exit ends the VM, so no probe after it counts, such as one that looks for an agent
                    // that has just exited.
                    await stopHealthCheck(healthCheckTask)
                    await attempt.ticket?.succeeded("'s command exited 0")
                    logger.info("script provisioner finished")
                case let .failed(error):
                    await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner failed")
                    return .ran
                case let .healthCheckFailed(message):
                    let parked = await recordFailure("health check: \(message)", counts: .vm)
                    await scheduleRestart(reason: .healthCheckFailed(message), endsLoop: parked)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "health check failed: \(message)")
                    return .ran
                }
            case .github:
                guard let github, let githubConfig = provisionerConfig.github else {
                    throw RunnerError.missingGitHub
                }
                logger.info("run github provisioner")
                attempt.enter(.github)
                var registrationToken: String?
                if githubConfig.resolvedRegistration == .token {
                    registrationToken = try await github.runnerRegistrationToken()
                }
                let runnerName = GitHubProvisioner.uniqueRunnerName(base: githubConfig.runnerName)
                logger.info("register runner as \(runnerName) on \(github.host.webURL)")
                let live = LiveRegistration(
                    name: runnerName,
                    registrations: stopRegistrations ?? WarmRegistrations(service: github),
                    sleep: leftovers?.sleep ?? Runner.sleep,
                    clock: leftovers?.clock ?? .system,
                    logger: logger
                )
                // The coordinator tries again once the VM is gone.
                await shutdownCoordinator.setDeregistration {
                    await live.deregister()
                }
                if let drain, await drain.draining {
                    return await stopForDrain(healthCheckTask, reason: "\(await drain.purpose.name): not installing the runner")
                }
                attempt.enter(.installRunner)
                let install = try await lifecycle.installRunner(name: name, ssh: ssh, share: share)
                if let drain, !(await drain.beginRegistering(registrationToken == nil ? .jit : .token)) {
                    return await stopForDrain(healthCheckTask, reason: "\(await drain.purpose.name): not registering")
                }
                await live.setStore(await leftovers?.record(live.record(vm: name, base: githubConfig.runnerName, guest: guestDetector.guest(for: config.vm), at: Date())))
                // Separate calls, so that each failure counts by its stage: unpacking the runner, the token path's
                // registration in config.sh, and run.sh. Only config.sh is given the token.
                var steps: [(stage: WarmAttempt.Stage, commands: [String], input: CommandInput?)] = install.assembled ? [] : [(.installRunner, provisioner.extractCommands, nil)]
                let labels = githubConfig.labels.resolved(RunnerFacts(platform: install.platform, system: install.system))
                let secret: String
                var idLookup: Task<Void, Never>?
                if let registrationToken {
                    let configure = provisioner.configureCommand(config: githubConfig, host: github.host, runnerName: runnerName, labels: labels)
                    steps.append((.github, [configure], GitHubProvisioner.tokenInput(registrationToken)))
                    steps.append((.github, [GitHubProvisioner.configuredCommand], nil))
                    steps.append((.listen, [GitHubProvisioner.runCommand], nil))
                    secret = registrationToken
                    await drain?.registered(name: runnerName, id: nil)
                    if await live.recorded {
                        idLookup = Task {
                            do {
                                try await live.sleep(TrackedRunner.listeningFallback)
                            } catch {
                                return
                            }
                            await live.lookUpID()
                        }
                    }
                } else {
                    let runner: JITRunner
                    attempt.enter(.github)
                    do {
                        runner = try await github.jitRunner(
                            name: runnerName,
                            labels: labels,
                            runnerGroup: githubConfig.runnerGroup
                        )
                    } catch GitHubServiceError.httpError(status: 409, let url, let body) {
                        // Another runner holds the name, so it is not sand's to look up or delete.
                        await live.nameTaken()
                        throw GitHubServiceError.httpError(status: 409, url: url, body: body)
                    }
                    await live.registered(id: runner.id)
                    secret = runner.encodedConfig
                    steps.append((.listen, [GitHubProvisioner.runCommand], GitHubProvisioner.jitConfigInput(secret)))
                    await drain?.registered(name: runnerName, id: runner.id)
                }
                await hostDisk?.settle(vmName)
                await observer?.warmRunner(vmName, registeredWith: labels)
                await report(.started(runnerName: runnerName))
                var listening: (@Sendable () async -> Void)?
                if idLookup != nil {
                    listening = { await live.lookUpID() }
                }
                let healthCheckWait = HealthCheckWait.endsCommandAfter { message in
                    await waitWhileBusy(after: message, live: live)
                }
                var outcome = ProvisionerSequenceOutcome.completed
                for step in steps {
                    attempt.enter(step.stage)
                    outcome = await runListener(step.commands, input: step.input, ssh: ssh, healthCheckState: healthCheckState, healthCheckWait: healthCheckWait, secret: secret, listening: listening)
                    guard case .completed = outcome else {
                        break
                    }
                }
                idLookup?.cancel()
                // Cancelled work, such as a stop's, does not restart; a stop may have told the runner to report its job first.
                if Task.isCancelled {
                    logger.info("runner session ended after the work was cancelled")
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "cancelled")
                    throw StoppedDuringRun()
                }
                if let drain, await drain.endedByDrain() {
                    return await stopForDrain(healthCheckTask, reason: "\(await drain.purpose.name): idle runner removed")
                }
                switch outcome {
                case .completed:
                    let parked = await recordFailure("run.sh: exited 0 without printing Listening for Jobs")
                    let lastRun = await budget?.hasRoom == false
                    logger.warning("\(Self.runnerExitedLine(parked: parked, lastRun: lastRun))")
                    await scheduleRestart(reason: .provisionerExited, endsLoop: parked || lastRun)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner exited")
                    return .ran
                case let .failed(error):
                    await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner failed")
                    return .ran
                case let .healthCheckFailed(message):
                    let parked = await recordFailure("health check: \(message)", counts: .vm)
                    await scheduleRestart(reason: .healthCheckFailed(message), endsLoop: parked)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "health check failed: \(message)")
                    return .ran
                }
            }
        } catch is StoppedDuringRun {
            throw CancellationError()
        } catch {
            await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState)
            await stopHealthCheck(healthCheckTask)
            await shutdownCoordinator.cleanup(reason: "provisioner failed")
            return .ran
        }
        attempt.enter(.postRun)
        do {
            try await lifecycle.runPostRun(ssh: ssh)
        } catch {
            await handleStageFailure(error, stage: "postRun", healthCheckState: nil)
            await shutdownCoordinator.cleanup(reason: "postRun failed")
            return .ran
        }
        await restartBackoff.reset()
        await shutdownCoordinator.cleanup(reason: "runOnce complete")
        logger.debug("runOnce complete (vm=\(vmName))")
        return .ran
    }

    // The guest's login profile can print anything before uname runs, so only the last two lines are uname's.
    static func runnerPlatform(unameOutput: String) -> String? {
        let lines = Array(
            unameOutput
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .suffix(2)
        )
        guard lines.count == 2 else {
            return nil
        }
        return RunnerAsset.platform(os: lines[0], arch: lines[1])
    }

    static func redact(_ text: String, secrets: [String]) -> String {
        secrets
            .filter { !$0.isEmpty }
            .reduce(text) { $0.replacingOccurrences(of: $1, with: "[REDACTED]") }
    }

    static func shouldRetrySSH(_ error: Error) -> Bool {
        guard case let .failed(exitCode, _, _, command)? = error as? ProcessRunnerError,
              exitCode == 255,
              ["ssh", "scp"].contains(command.first) else {
            return false
        }
        return !isSSHLoginRejected(error) && !isHostKeyRejected(error)
    }

    // OpenSSH's words when the VM presents a key other than the pinned one. Asking again would only ask the same machine.
    static func isHostKeyRejected(_ error: Error) -> Bool {
        guard case let .failed(exitCode, _, stderr, command)? = error as? ProcessRunnerError else {
            return false
        }
        return exitCode == 255 && ["ssh", "scp"].contains(command.first) && stderr.contains("Host key verification failed")
    }

    static func isSSHLoginRejected(_ error: Error) -> Bool {
        guard case let .failed(exitCode, _, stderr, _)? = error as? ProcessRunnerError else {
            return false
        }
        return exitCode == 255 && stderr.contains("Permission denied")
    }

    // A parked unit's loop sits out the park instead of restarting, and a run that uses up stopAfter ends the loop. The
    // backoff is still scheduled, since a run under stopAfter reads its pending reason and a park that ends waits it out.
    private func scheduleRestart(reason: RestartReason, endsLoop: Bool) async {
        logger.debug("restart requested (\(reason))")
        let delay = await restartBackoff.schedule(reason: reason)
        let snapshot = await restartBackoff.snapshot()
        logger.debug("restart backoff state: \(snapshot)")
        guard !endsLoop else {
            return
        }
        if delay > 0 {
            logger.warning("restart scheduled in \(delay)s (\(reason))")
        } else {
            logger.warning("restart scheduled (\(reason))")
        }
    }

    static func parkLine(_ refusal: TartSizeRefusal, vm: String) -> String {
        "\(refusal.localizedDescription); \(vm) boots no VM until the config is reloaded or sand restarts"
    }

    // A reload starts sand again, so the slot waits for that or for the end without a VM, a macOS slot or memory, and
    // a drain counts it as quiet.
    private func waitForConfigChange(_ line: String) async throws -> Never {
        logger.error(line)
        await reportFinished()
        await drain?.iterationFinished()
        await releaseHolds()
        if let budget, parkEndsRun {
            throw BoundedRunParked(unit: parking?.unit.label ?? vmName, line: line, budget: budget)
        }
        while true {
            try await Task.sleep(for: .seconds(3_600))
        }
    }

    private func stopForDrain(_ healthCheckTask: Task<Void, Never>, reason: String) async -> IterationOutcome {
        healthCheckTask.cancel()
        await control.clearHealthCheckTask()
        await shutdownCoordinator.cleanup(reason: reason)
        return .drained
    }

    // False when a drain began during the wait, so the iteration boots nothing.
    private func applyRestartBackoffIfNeeded() async throws -> Bool {
        let (delay, reason) = await restartBackoff.takePending()
        guard delay > 0 else {
            logger.debug("restart backoff: none pending")
            return true
        }
        if let reason {
            logger.debug("restart backoff pending \(delay)s (\(reason))")
        } else {
            logger.debug("restart backoff pending \(delay)s (no reason)")
        }
        if let reason {
            logger.warning("restart backoff \(delay)s (\(reason))")
        } else {
            logger.warning("restart backoff \(delay)s")
        }
        if let drain {
            return try await drain.waitOutBackoff(delay)
        }
        try await Task.sleep(nanoseconds: VMLifecycle.nanos(from: delay))
        return true
    }

    private func handleStageFailure(_ error: Error, stage: String, healthCheckState: HealthCheckState?) async {
        if let healthCheckState, let message = await healthCheckState.failureMessage() {
            logger.debug("\(stage) failed while healthCheck already failed: \(message)")
            let parked = await recordFailure("health check: \(message)", counts: .vm)
            await scheduleRestart(reason: .healthCheckFailed(message), endsLoop: parked)
            return
        }
        logStageFailure(error, stage: stage)
        let parked = await recordFailure(failureText(error), counts: (error as? RunnerDownloadError)?.isOutage == true ? .uncounted : nil)
        logger.warning("\(Self.stageFailedLine(stage, parked: parked))")
        await scheduleRestart(reason: .stageFailed(stage), endsLoop: parked)
    }

    static func stageFailedLine(_ stage: String, parked: Bool) -> String {
        parked ? "\(stage) failed; its unit is parked, so the VM is not restarted" : "\(stage) failed, restarting VM"
    }

    static func runnerExitedLine(parked: Bool, lastRun: Bool) -> String {
        let line = "github provisioner completed; runner exited"
        if parked {
            return "\(line); its unit is parked, so the VM is not restarted"
        }
        return lastRun ? "\(line); stopAfter has no run left, so the VM is not restarted" : "\(line), restarting VM"
    }

    // In the on-demand runner's words, so that a park line reads alike whichever kind of VM failed last.
    private func failureText(_ error: Error) -> String {
        let stage = attempt.stage
        let processFailure = error as? ProcessRunnerError
        if stage == .listen, case let .failed(exitCode, _, _, _)? = processFailure {
            return "run.sh: exit \(exitCode) before Listening for Jobs"
        }
        guard case let .failed(exitCode, _, stderr, _)? = processFailure else {
            return "\(stage.name): \(error.localizedDescription)"
        }
        let last = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        return "\(stage.name): exit \(exitCode)" + (last.map { ": \($0)" } ?? "")
    }

    // A failure counts from the clone on, unless it is GitHub's answer or the VM had already worked. counts is given
    // only for a health check, whose failure is the VM's own at any stage, and for a failure outside the VM. True when
    // its unit is parked after it.
    private func recordFailure(_ text: String, counts: ParkCount? = nil) async -> Bool {
        guard let ticket = attempt.ticket, !Task.isCancelled else {
            return false
        }
        let stage = attempt.stage
        if counts == nil, stage == .beforeVM || stage == .github {
            return false
        }
        return await ticket.failed(text, counts: counts ?? (stage == .listen ? .listen : .vm)) != nil
    }

    private func parkedUnit() async -> ParkUnit? {
        guard let parking else {
            return nil
        }
        for unit in parking.units {
            if await parking.parks.park(of: unit) != nil {
                return unit
            }
        }
        return nil
    }

    private func throwIfParked() async throws {
        if let unit = await parkedUnit() {
            throw UnitParked(unit: unit)
        }
    }

    // Like waitForConfigChange, until the park ends: the slot, the memory and the disk allowance go back first, so the
    // scheduler pass that the report starts can boot an on-demand VM in them, and a drain counts the loop as quiet.
    // A loop with a stopAfter stops waiting once the other loops have taken its last run, and finds none left.
    private func sitOutPark(_ unit: ParkUnit) async throws {
        guard let parks = parking?.parks else {
            return
        }
        logger.info("not booting \(vmName): \(unit.label) is parked")
        await releaseHolds()
        await reportFinished()
        await drain?.iterationFinished()
        slotSettled.clear()
        var parked: ParkUnit? = unit
        while let unit = parked {
            guard let budget else {
                try await parks.waitUntilClear(unit)
                parked = await parkedUnit()
                continue
            }
            if parkEndsRun, let park = await parks.park(of: unit), park.until == nil {
                throw BoundedRunParked(unit: unit.label, line: "\(unit.label) is parked \(ParkText.cause(park))", budget: budget)
            }
            guard try await Self.waitUntilClear(unit, parks: parks, orSpent: budget) else {
                return
            }
            parked = await parkedUnit()
        }
    }

    // False when the budget was spent first.
    private static func waitUntilClear(_ unit: ParkUnit, parks: TypeParks, orSpent budget: RunBudget) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await parks.waitUntilClear(unit)
                return true
            }
            group.addTask {
                try await budget.waitUntilSpent()
                return false
            }
            defer { group.cancelAll() }
            guard let cleared = try await group.next() else {
                throw CancellationError()
            }
            return cleared
        }
    }

    private func logStageFailure(_ error: Error, stage: String) {
        if let runnerError = error as? ProcessRunnerError {
            switch runnerError {
            case let .failed(exitCode, stdout, stderr, _):
                logger.error("\(stage) failed with exit code \(exitCode)")
                lifecycle.logIfNonEmpty(label: "stdout", text: stdout)
                lifecycle.logIfNonEmpty(label: "stderr", text: stderr)
            case .invalidCommand:
                logger.error("\(stage) failed: invalid command")
            }
            return
        }
        logger.error("\(stage) failed: \(String(describing: error))")
    }
}

private struct StoppedDuringRun: Error {}

private struct UnitParked: Error {
    let unit: ParkUnit
}

// What keeps a warm entry from booting until the config is reloaded or sand restarts, as its log line.
private struct WarmParked: Error {
    let line: String
}

private final class Flag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }

    func clear() {
        state.withLock { $0 = false }
    }
}

// A script VM's report that it works, made once its command has run long enough and its health check has passed. Once
// end() returns no report is left in flight, so a failure recorded after it either counts or finds the VM latched as
// working, and is never counted and then cleared.
private final class ScriptWork: Sendable {
    private struct State {
        var passed = false
        var ranLong = false
        var ended = false
        var timer: Task<Void, Never>?
        var report: Task<Void, Never>?
    }

    private let ticket: ParkTicket
    private let how: String
    private let state = Mutex(State())

    init(ticket: ParkTicket, how: String) {
        self.ticket = ticket
        self.how = how
    }

    func commandStarted(after: Duration, sleep: @escaping WarmLeftovers.Sleep) {
        state.withLock { state in
            state.timer = Task { [self] in
                guard (try? await sleep(after)) != nil else {
                    return
                }
                mark { $0.ranLong = true }
            }
        }
    }

    func passed() {
        mark { $0.passed = true }
    }

    func end() async {
        let (timer, report) = state.withLock { state in
            state.ended = true
            return (state.timer, state.report)
        }
        timer?.cancel()
        await report?.value
    }

    private func mark(_ change: (inout State) -> Void) {
        state.withLock { state in
            guard !state.ended else {
                return
            }
            change(&state)
            if state.passed, state.ranLong, state.report == nil {
                state.report = Task { [ticket, how] in await ticket.succeeded(how) }
            }
        }
    }
}

// How far the current VM has come, which decides whether its failure counts, and its reports to the park book.
private final class WarmAttempt: Sendable {
    enum Stage: Sendable {
        case beforeVM, clone, boot, preRun, github, installRunner, listen, script, postRun

        var name: String {
            switch self {
            case .beforeVM: "prepare"
            case .clone: "clone"
            case .boot: "boot"
            case .preRun: "preRun"
            case .github: "github"
            case .installRunner: "install runner"
            case .listen: "run.sh"
            case .script: "script"
            case .postRun: "postRun"
            }
        }
    }

    private let state = Mutex<(stage: Stage, ticket: ParkTicket?)>((.beforeVM, nil))

    var stage: Stage {
        state.withLock { $0.stage }
    }

    var ticket: ParkTicket? {
        state.withLock { $0.ticket }
    }

    func begin(_ ticket: ParkTicket?) {
        state.withLock { $0 = (.beforeVM, ticket) }
    }

    func enter(_ stage: Stage) {
        state.withLock { $0.stage = stage }
    }
}

private final class WarmIteration: Sendable {
    private let state = Mutex<(jobSeen: Bool, exitCode: Int32?)>((false, nil))

    func sawJob() {
        state.withLock { $0.jobSeen = true }
    }

    func exited(_ code: Int32?) {
        state.withLock { $0.exitCode = code }
    }

    func take() -> (jobSeen: Bool, exitCode: Int32?) {
        state.withLock {
            let taken = $0
            $0 = (false, nil)
            return taken
        }
    }
}

// The warm iteration's registration as its record and the stop rule see it. A JIT runner is deleted by its ID, a
// token runner by its exact name until a lookup once it listens finds its ID, and the record goes once GitHub
// agrees the runner is gone.
private actor LiveRegistration {
    let name: String
    let registrations: WarmRegistrations
    nonisolated let sleep: @Sendable (Duration) async throws -> Void
    nonisolated let clock: DemandClock
    private let logger: Logger
    private var store: WarmRecordStore?
    private var id: Int?
    private var gone = false
    private var lookedUp = false

    init(name: String, registrations: WarmRegistrations, sleep: @escaping @Sendable (Duration) async throws -> Void, clock: DemandClock, logger: Logger) {
        self.name = name
        self.registrations = registrations
        self.sleep = sleep
        self.clock = clock
        self.logger = logger
    }

    var recorded: Bool {
        store != nil
    }

    nonisolated func record(vm: String, base: String, guest: GuestOS?, at date: Date) -> OnDemandRecord {
        let identity = registrations.scope
        return OnDemandRecord(
            vm: vm, route: vm, type: base, guest: guest?.rawValue ?? "unknown", apiURL: identity.apiURL, app: identity.app,
            scope: identity.scope, runnerName: name, runnerId: nil, phase: "registering", registrationGone: false,
            createdAt: date, phaseSince: date
        )
    }

    func setStore(_ store: WarmRecordStore?) {
        self.store = store
    }

    func registered(id: Int) async {
        self.id = id
        await saveID()
    }

    func nameTaken() async {
        gone = true
        await store?.remove(vm: "")
        store = nil
    }

    // Once: the runner listens, or two minutes have passed since run.sh started.
    func lookUpID() async {
        guard !lookedUp, id == nil, !gone else {
            return
        }
        lookedUp = true
        if case .found(let ids) = await registrations.find(registration), ids.count == 1, !gone {
            id = ids[0]
            await saveID()
        }
    }

    // GitHub refuses to delete a runner for a few seconds after its job ends. Such a runner keeps its record, which
    // the slot's next round asks about again once the VM is gone.
    func deregister() async {
        switch await ask() {
        case .gone:
            break
        case .busy(let message), .retry(let message):
            logger.warning("failed to deregister runner \(name): \(message)")
        }
    }

    func ask() async -> StopOutcome {
        guard !gone else {
            return .gone
        }
        let outcome = await StopRule.apply(registration, registrations: registrations)
        if outcome == .gone {
            gone = true
            logger.info("deregistered runner \(name)")
            await store?.remove(vm: "")
        }
        return outcome
    }

    private var registration: RecordedRegistration {
        let identity = registrations.scope
        return RecordedRegistration(apiURL: identity.apiURL, app: identity.app, scope: identity.scope, runnerName: name, runnerId: id)
    }

    private func saveID() async {
        guard !gone, let store, let id, var record = await store.lastWritten, !gone else {
            return
        }
        record.runnerId = id
        record.phase = "registered"
        record.phaseSince = Date()
        await store.put(record)
    }
}
