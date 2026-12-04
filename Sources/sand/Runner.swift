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
}

struct WarmRunnerInfo: Sendable {
    let vm: String
    let routeIndex: Int
    let apiURL: String
    let scope: RunnerScope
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
    let observer: RunnerObserver?
    private let guestDetector: GuestOSDetector
    private let iteration = WarmIteration()
    private let slotSettled = SlotSettled()
    private let logger: Logger
    private let vmLogger: Logger
    private let restartBackoff = RestartBackoff()
    private let lifecycle: VMLifecycle
    static let defaultSSHRetryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30, 30, 30, 30, 30]
    static let defaultSSHWaitInterval: TimeInterval = 1
    // ConnectTimeout only covers the TCP connect and the ssh handshake, not authentication or the command.
    static let defaultHealthCheckProbeTimeout: TimeInterval = 60
    static let healthCheckMaxProbeErrors = 3

    enum RunnerError: LocalizedError {
        case missingGitHub
        case missingScript
        case invalidMountHostPath(String)
        case cannotCreateDirectory(path: String, reason: String)
        case vmExitedBeforeIP
        case unsupportedRunnerPlatform(String)
        case iterationFailed(RestartReason)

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
            case let .iterationFailed(reason):
                return "run did not complete: \(reason)"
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
        guestDetector: GuestOSDetector = GuestOSDetector(),
        observer: RunnerObserver? = nil
    ) {
        self.tart = tart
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
        self.observer = observer
        self.guestDetector = guestDetector
        let logger = Logger(label: "host.\(logLabel)", minimumLevel: logLevel, sink: logSink)
        let vmLogger = Logger(label: "vm.\(logLabel)", minimumLevel: logLevel, sink: logSink)
        self.logger = logger
        self.vmLogger = vmLogger
        self.lifecycle = VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: imageRefresh,
            runnerVersionResolver: runnerVersionResolver,
            runnerCache: runnerCache,
            coordinator: shutdownCoordinator,
            control: control,
            sshRetryDelays: sshRetryDelays,
            sshWaitInterval: sshWaitInterval,
            healthCheckProbeTimeout: healthCheckProbeTimeout,
            logger: logger,
            vmLogger: vmLogger
        )
    }

    func run() async throws {
        do {
            try await runIterations()
        } catch {
            await macOSSlots?.release(.warm(vmName))
            throw error
        }
        await macOSSlots?.release(.warm(vmName))
    }

    private func runIterations() async throws {
        if let stopAfter = config.stopAfter {
            guard stopAfter > 0 else {
                return
            }
            for _ in 0..<stopAfter {
                do {
                    try await runOnce()
                } catch where error is CancellationError || Task.isCancelled {
                    await reportFinished()
                    throw CancellationError()
                } catch {
                    logger.error("runOnce failed (vm=\(vmName)): \(String(describing: error))")
                    await reportFinished()
                    throw error
                }
                await reportFinished()
                try Task.checkCancellation()
                if let reason = await restartBackoff.snapshot().pendingReason, reason != .provisionerExited {
                    logger.error("run did not complete (vm=\(vmName)): \(reason); stopAfter is set, exiting")
                    throw RunnerError.iterationFailed(reason)
                }
            }
            return
        }
        while true {
            // A finished run can schedule a zero backoff, so the backoff sleep alone doesn't see cancellation.
            try Task.checkCancellation()
            do {
                try await runOnce()
            } catch where error is CancellationError || Task.isCancelled {
                // A cancelled tart or GitHub call can surface as its own error type; report it as cancellation, not a failure.
                await reportFinished()
                throw CancellationError()
            } catch {
                // A transient failure (e.g. two slots cloning the same image at once) must not
                // retire this slot for good: sand keeps running the other slots, so launchd never restarts it.
                // The next runOnce waits out the backoff, which grows while the same failure repeats.
                _ = await handleStageFailure(error, stage: "runOnce", healthCheckState: nil)
                // No-op when the failing stage already cleaned up; otherwise don't keep the VM through the backoff.
                await shutdownCoordinator.cleanup(reason: "runOnce failed")
            }
            await reportFinished()
        }
    }

    private func report(_ phase: WarmPhase) async {
        await observer?.warmRunner(vmName, didEnter: phase)
    }

    private func reportFinished() async {
        guard observer != nil else {
            return
        }
        let (jobSeen, exitCode) = iteration.take()
        await report(.finished(jobSeen: jobSeen, exitCode: exitCode))
    }

    // Only with an observer: the markers are read from run.sh's output and passed on in order.
    private func runListener(_ commands: [String], ssh: SSHClient, healthCheckState: HealthCheckState, secret: String) async -> ProvisionerSequenceOutcome {
        guard let observer else {
            return await lifecycle.runCommands(commands, ssh: ssh, healthCheckState: healthCheckState, secrets: [secret], healthCheckWait: .endsCommand)
        }
        let stream = RunnerMarkerStream()
        let forwarding = Task { [vmName, iteration] in
            for await marker in stream.markers {
                switch marker {
                case .listening:
                    await observer.warmRunner(vmName, didEnter: .listening)
                case .runningJob:
                    iteration.sawJob()
                    await observer.warmRunner(vmName, didEnter: .busy)
                }
            }
        }
        let outcome = await lifecycle.runCommands(commands, ssh: ssh, healthCheckState: healthCheckState, secrets: [secret], lines: stream.lines, healthCheckWait: .endsCommand)
        stream.finish()
        await forwarding.value
        switch outcome {
        case .completed:
            iteration.exited(0)
        case .failed(ProcessRunnerError.failed(let exitCode, _, _, _)):
            iteration.exited(exitCode)
        case .failed, .healthCheckFailed:
            break
        }
        return outcome
    }

    // After the prepare, so a pulled image's guest is known. The slot is kept until run() ends.
    private func takeMacOSSlot() async throws {
        guard let macOSSlots, !slotSettled.value else {
            return
        }
        _ = try await macOSSlots.acquireWarm(vmName, guest: guestDetector.guest(for: config.vm), logger: logger)
        slotSettled.settle()
    }

    private func runOnce() async throws {
        let stopAfterLabel = config.stopAfter.map(String.init) ?? "nil"
        logger.debug("runOnce start (vm=\(vmName), stopAfter=\(stopAfterLabel))")
        try await applyRestartBackoffIfNeeded()
        let name = vmName
        let provisionerConfig = config.provisioner
        try await lifecycle.prepareSource()
        try await takeMacOSSlot()
        await report(.booting)
        let directoryMounts = try await lifecycle.cloneFresh(name: name, deleteLeftover: true)
        let ssh: SSHClient
        switch try await lifecycle.boot(name: name, mounts: directoryMounts) {
        case let .ready(_, _, readySSH):
            ssh = readySSH
        case .ipNotReady:
            await scheduleRestart(reason: .ipNotReady)
            await shutdownCoordinator.cleanup(reason: "resolve VM IP failed")
            return
        case .sshNotReady:
            await scheduleRestart(reason: .sshNotReady)
            await shutdownCoordinator.cleanup(reason: "ssh not ready")
            return
        }
        do {
            try await lifecycle.runPreRun(ssh: ssh)
        } catch {
            if await handleStageFailure(error, stage: "preRun", healthCheckState: nil) {
                await shutdownCoordinator.cleanup(reason: "preRun failed")
                return
            }
            await shutdownCoordinator.cleanup(reason: "preRun failed")
            throw error
        }
        let healthCheckState = HealthCheckState()
        logger.debug("healthCheck task preparing (vm=\(name))")
        let healthCheckTask = lifecycle.startHealthCheck(name: name, state: healthCheckState) { [control] _ in
            await control.terminateProvisioning()
        }
        await control.setHealthCheckTask(healthCheckTask)
        func stopHealthCheck(_ task: Task<Void, Never>) async {
            logger.debug("healthCheck task cancel requested")
            task.cancel()
            await control.clearHealthCheckTask()
        }
        do {
            switch provisionerConfig.type {
            case .script:
                guard let run = provisionerConfig.script?.run else {
                    throw RunnerError.missingScript
                }
                logger.info("run script provisioner")
                let outcome = await lifecycle.runCommands([run], ssh: ssh, healthCheckState: healthCheckState, healthCheckWait: .endsCommand)
                switch outcome {
                case .completed:
                    logger.info("script provisioner finished")
                case let .failed(error):
                    if await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState) {
                        await stopHealthCheck(healthCheckTask)
                        await shutdownCoordinator.cleanup(reason: "provisioner failed")
                        return
                    }
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner failed")
                    throw error
                case let .healthCheckFailed(message):
                    await scheduleRestart(reason: .healthCheckFailed(message))
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "health check failed: \(message)")
                    return
                }
            case .github:
                guard let github, let githubConfig = provisionerConfig.github else {
                    throw RunnerError.missingGitHub
                }
                logger.info("run github provisioner")
                var registrationToken: String?
                if githubConfig.resolvedRegistration == .token {
                    registrationToken = try await github.runnerRegistrationToken()
                }
                let runnerName = GitHubProvisioner.uniqueRunnerName(base: githubConfig.runnerName)
                logger.info("register runner as \(runnerName) on \(github.host.webURL)")
                await shutdownCoordinator.setDeregistration { [github, logger] in
                    do {
                        if try await github.deleteRunner(named: runnerName) {
                            logger.info("deregistered runner \(runnerName)")
                        }
                    } catch {
                        logger.warning("failed to deregister runner \(runnerName): \(String(describing: error))")
                    }
                }
                let platform = try await lifecycle.installRunner(ssh: ssh)
                let commands: [String]
                let secret: String
                if let registrationToken {
                    commands = provisioner.script(
                        config: githubConfig,
                        host: github.host,
                        runnerName: runnerName,
                        runnerToken: registrationToken
                    )
                    secret = registrationToken
                } else {
                    secret = try await github.jitRunnerConfig(
                        name: runnerName,
                        labels: GitHubProvisioner.labels(platform: platform, extraLabels: githubConfig.extraLabels),
                        runnerGroup: githubConfig.runnerGroup
                    )
                    commands = provisioner.jitScript(encodedJITConfig: secret)
                }
                await report(.started(runnerName: runnerName))
                let outcome = await runListener(commands, ssh: ssh, healthCheckState: healthCheckState, secret: secret)
                switch outcome {
                case .completed:
                    logger.warning("github provisioner completed; runner exited, restarting VM")
                    await scheduleRestart(reason: .provisionerExited)
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner exited")
                    return
                case let .failed(error):
                    if await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState) {
                        await stopHealthCheck(healthCheckTask)
                        await shutdownCoordinator.cleanup(reason: "provisioner failed")
                        return
                    }
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "provisioner failed")
                    throw error
                case let .healthCheckFailed(message):
                    await scheduleRestart(reason: .healthCheckFailed(message))
                    await stopHealthCheck(healthCheckTask)
                    await shutdownCoordinator.cleanup(reason: "health check failed: \(message)")
                    return
                }
            }
        } catch {
            if await handleStageFailure(error, stage: "provisioner", healthCheckState: healthCheckState) {
                await stopHealthCheck(healthCheckTask)
                await shutdownCoordinator.cleanup(reason: "provisioner failed")
                return
            }
            await stopHealthCheck(healthCheckTask)
            await shutdownCoordinator.cleanup(reason: "provisioner failed")
            throw error
        }
        do {
            try await lifecycle.runPostRun(ssh: ssh)
        } catch {
            if await handleStageFailure(error, stage: "postRun", healthCheckState: healthCheckState) {
                await stopHealthCheck(healthCheckTask)
                await shutdownCoordinator.cleanup(reason: "postRun failed")
                return
            }
            await stopHealthCheck(healthCheckTask)
            await shutdownCoordinator.cleanup(reason: "postRun failed")
            throw error
        }
        if let message = await healthCheckState.failureMessage() {
            await scheduleRestart(reason: .healthCheckFailed(message))
            await stopHealthCheck(healthCheckTask)
            await shutdownCoordinator.cleanup(reason: "health check failed: \(message)")
            return
        }
        await restartBackoff.reset()
        await stopHealthCheck(healthCheckTask)
        await shutdownCoordinator.cleanup(reason: "runOnce complete")
        logger.debug("runOnce complete (vm=\(vmName))")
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
        return !isSSHLoginRejected(error)
    }

    static func isSSHLoginRejected(_ error: Error) -> Bool {
        guard case let .failed(exitCode, _, stderr, _)? = error as? ProcessRunnerError else {
            return false
        }
        return exitCode == 255 && stderr.contains("Permission denied")
    }

    private func scheduleRestart(reason: RestartReason) async {
        logger.debug("restart requested (\(reason))")
        let delay = await restartBackoff.schedule(reason: reason)
        let snapshot = await restartBackoff.snapshot()
        logger.debug("restart backoff state: \(snapshot)")
        if delay > 0 {
            logger.warning("restart scheduled in \(delay)s (\(reason))")
        } else {
            logger.warning("restart scheduled (\(reason))")
        }
    }

    private func applyRestartBackoffIfNeeded() async throws {
        let (delay, reason) = await restartBackoff.takePending()
        guard delay > 0 else {
            logger.debug("restart backoff: none pending")
            return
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
        try await Task.sleep(nanoseconds: VMLifecycle.nanos(from: delay))
    }

    private func handleStageFailure(_ error: Error, stage: String, healthCheckState: HealthCheckState?) async -> Bool {
        if let healthCheckState, let message = await healthCheckState.failureMessage() {
            logger.debug("\(stage) failed while healthCheck already failed: \(message)")
            await scheduleRestart(reason: .healthCheckFailed(message))
            return true
        }
        logStageFailure(error, stage: stage)
        guard config.stopAfter == nil else {
            logger.debug("\(stage) failed; stopAfter set, not restarting")
            return false
        }
        logger.warning("\(stage) failed, restarting VM")
        await scheduleRestart(reason: .stageFailed(stage))
        return true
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

private final class SlotSettled: Sendable {
    private let settled = Mutex(false)

    var value: Bool {
        settled.withLock { $0 }
    }

    func settle() {
        settled.withLock { $0 = true }
    }
}

private final class WarmIteration: Sendable {
    private let state = Mutex<(jobSeen: Bool, exitCode: Int32?)>((false, nil))

    func sawJob() {
        state.withLock { $0.jobSeen = true }
    }

    func exited(_ code: Int32) {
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
