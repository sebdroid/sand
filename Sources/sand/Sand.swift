import ArgumentParser
import Darwin
import Foundation

@main
@available(macOS 15.0, *)
struct Sand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        version: SandVersion.current,
        subcommands: [Run.self, Prepare.self, Destroy.self, Doctor.self, Validate.self]
    )

    static func main() async {
        await main(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
    }

    static func main(arguments: [String], environment: [String: String]) async {
        if let reply = SSHAskpass.reply(environment: environment, arguments: arguments) {
            Darwin.exit(SSHAskpass.respond(reply, to: .standardOutput))
        }
        await main(arguments)
    }

    // AsyncParsableCommand.main(_:) plus a catch for CommandFailure: the parser prints a message only with exit 1 or 64.
    static func main(_ arguments: [String]?) async {
        do {
            var command = try parseAsRoot(arguments)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch let failure as CommandFailure {
            var stderr = StderrOutputStream()
            for problem in failure.problems {
                print("Error: \(problem)", to: &stderr)
            }
            Darwin.exit(failure.exitCode)
        } catch {
            exit(withError: error)
        }
    }
}

@available(macOS 15.0, *)
struct Run: AsyncParsableCommand {
    // The EC2 setup script looks for SIGUSR1 here before it sends one, since an older sand would die of it.
    static let configuration = CommandConfiguration(
        discussion: """
            Ways to end or change a running sand run, and what each does to a running
            job:

              SIGUSR1          drain to a stop: no new jobs, running jobs finish, then
                               sand stops its VMs and exits 0. Without a terminal, for
                               example under launchd, it waits to be stopped instead
                               and then exits 0, and a sand started again without a
                               terminal drains to a stop too, until
                               ~/.local/state/sand/drain-to-stop is deleted.
              SIGINT (Ctrl-C)  once sand serves, the first drains to a stop as SIGUSR1
                               does. A second stops now as SIGTERM does, but exits 130
                               where SIGTERM exits 143.
              SIGTERM          stop now: sand tells each runner that runs a job to stop,
                               so GitHub fails the job at once with the runner's
                               shutdown message, and waits up to 25s for them. It then
                               stops its VMs, removes their runners within 45s and
                               exits 143, or 0 if no job was running. One more signal
                               exits at once.
              SIGQUIT (Ctrl-\\) quit: sand exits 131 at once without cleanup, and its
                               VMs go on as after a kill.
              SIGKILL          kill: no cleanup. The VMs go on, and the next start
                               waits for their runners' jobs.
              SIGHUP           reload: no new jobs, running jobs finish, then sand
                               stops its VMs and restarts on the config file.
            """
    )

    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @OptionGroup
    var logLevel: LogLevelOptions
    // Kept for scripts written for the upstream project, which has no sand prepare.
    @Flag(name: .long, help: ArgumentHelp(visibility: .hidden))
    var dryRun: Bool = false
    @Option(name: .long, help: "Serve only this runner type or script entry. Repeat it to name more.")
    var only: [String] = []
    @Flag(name: .long, help: "Check the config file every few seconds and reload when a change to it changes what sand serves or finds a newer sand at the same path. Running jobs finish first.")
    var watchConfig: Bool = false

    mutating func run() async throws {
        if dryRun {
            try await Prepare.prepare(config: config, only: only, logLevel: logLevel, fromDryRun: true, toolCaches: false)
            return
        }
        // First, so a SIGUSR1 or SIGHUP during start is kept for the drain to stop or the reload instead of ending sand.
        let stopRequests = PendingSignal(SIGUSR1)
        let hangups = PendingSignal(SIGHUP)
        let allowedRoot = try RootCheck.check("run")
        let carry = ReloadCarry.take()
        let launchPath = LaunchPath.current()
        let program = LaunchPath.program(launchPath)
        let runningProgram = launchPath.map { RunningProgram(path: $0) }
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink(terminal: LogTerminal.standardError())
        let logger = Logger(label: "sand", minimumLevel: level, sink: logSink)
        // Until the drain is attached, before sand serves, a SIGINT has nothing to drain and stops now.
        let current = CurrentRun()
        let signalHandler = SignalHandler(
            signals: [SIGINT, SIGTERM],
            quit: SIGQUIT,
            logger: Logger(label: "sand.shutdown", minimumLevel: level, sink: logSink),
            timeout: 45,
            runningVMs: { RunningVMs.shared.names },
            cutOffJobs: { await current.cutOffJobs }
        ) {
            // A key reload runs in its own process group, which the signal does not reach.
            KeyCommandGroups.shared.cancelAll()
            await current.stop()
        }
        logger.info("=== sand run start ===")
        if carry != nil {
            logger.info("started by a reload")
        }
        if let allowedRoot {
            logger.warning(allowedRoot)
        }
        let stateDirectory = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
        let serving = OwnServeRecord(stateDirectory: stateDirectory, program: program, launchPath: launchPath, sha256: runningProgram?.sha256)
        // A reload's image holds serve.lock from its first instruction, so it says what it runs before its checks.
        let servesAlready = carry?.serveLock != nil
        if servesAlready {
            serving.start(logger: logger)
        }
        defer { serving.remove() }
        try DependencyChecker.requireCommands(["tart", "ssh", "scp"])
        let guestDetector = GuestOSDetector()
        let reloadLogger = Logger(label: "sand.reload", minimumLevel: level, sink: logSink)
        let (start, _, restartArguments) = try Self.startConfig(
            config: self.config,
            lookup: ConfigLookup(),
            arguments: CommandLine.arguments,
            only: only,
            validator: ConfigValidator(detector: guestDetector),
            carry: carry,
            logger: reloadLogger,
            lookupLogger: logger
        )
        let (snapshot, config) = (start.snapshot, start.config)
        carry?.remove()
        for warning in start.warnings {
            logger.warning("\(warning.message)")
        }
        let processRunner = SystemProcessRunner()

        let running = Self.runningLines(logger, program: program)
        running.started(snapshot)
        let only = only
        let sshFiles = SSHFileStore.standard(stateDirectory: stateDirectory)
        Self.sweepSSHFiles(sshFiles, logger: logger)
        // Before anything boots, so that sand prepare never builds beside a run that serves.
        let serveWait = ServeWait(root: ToolCacheGuard.root(stateDirectory: stateDirectory), logger: logger)
        let serveBox = ServeLockBox()
        guard let waiting = await current.start({ serveBox.set(try await serveWait.take(carried: carry?.serveLock)) }) else {
            await signalHandler.waitForShutdown()
            return
        }
        _ = await waiting.result
        let serveLock = serveBox.get
        if !servesAlready {
            serving.start(logger: logger)
        }
        let controller = ReloadController(
            running: snapshot,
            watch: watchConfig,
            checker: FullReloadCheck(
                base: ReloadCheck(only: only, guestDetector: guestDetector, stateDirectory: stateDirectory, logger: reloadLogger),
                child: launchPath.map { ChildValidate(launchPath: $0, only: only, directory: stateDirectory, processRunner: processRunner, restartArguments: restartArguments) }
            ),
            launchPath: launchPath ?? restartArguments.first ?? "sand",
            program: runningProgram,
            adopted: running.adopted,
            rejected: start.rejected,
            logger: reloadLogger
        )
        hangups.attach { controller.hangup() }
        let loop = ServeLoop(
            controller: controller,
            makeSetup: { config, carriedRuns in
                let keys: GitHubAppKeys
                do {
                    keys = try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: only, guest: { guestDetector.guest(for: $0) }))
                } catch let failure as CommandFailure {
                    failure.problems.forEach { logger.error($0) }
                    throw failure
                }
                return try await RunSetup.make(
                    config: config,
                    only: only,
                    level: level,
                    logSink: logSink,
                    processRunner: processRunner,
                    guestDetector: guestDetector,
                    stateDirectory: stateDirectory,
                    keys: keys,
                    carriedRuns: carriedRuns,
                    sshFiles: sshFiles,
                    toolCacheHTTP: SystemToolCacheHTTP(),
                    toolCacheAttachment: .system,
                    configPath: snapshot.path,
                    logger: logger
                )
            },
            current: current,
            replacer: PosixSpawnReplacement(),
            // Outside replaceProcess, which gives the stop signals their default action while it runs.
            guardReplacement: { replace in
                serving.remove()
                let outcome = signalHandler.replaceProcess(replace)
                serving.restore()
                return outcome
            },
            waitForShutdown: { await signalHandler.waitForShutdown() },
            launchPath: launchPath,
            arguments: restartArguments,
            environment: ProcessInfo.processInfo.environment,
            stateDirectory: stateDirectory,
            serveLock: serveLock?.descriptor,
            started: running.started,
            drainFinished: { signalHandler.drainFinished() },
            releaseServeLock: {
                serveLock?.release()
                serving.remove()
            },
            logger: reloadLogger
        )
        loop.takeLeftRequest(startedByReload: carry != nil)
        stopRequests.attach { loop.requestStop() }
        signalHandler.attachDrain(on: SIGINT) { loop.interrupt() }
        signalHandler.atExit {
            loop.removeRequestFromTerminal()
            serving.remove()
        }
        try await loop.run(config: config, carriedRuns: carry?.runs ?? [:])
        withExtendedLifetime((hangups, stopRequests, serveLock)) {}
    }

    // docs/ec2-mac/sand-host-bootstrap.sh reads what runs and when keys were loaded from both forms, and counts only a
    // start, which replaces every VM, before it waits for a newer "SSH ready". Taking a config without a reload replaces
    // no VM, so its words come in front, where the script's cuts ignore them.
    static func runningLines(_ logger: Logger, program: String) -> (started: @Sendable (ConfigSnapshot) -> Void, adopted: @Sendable (ConfigSnapshot) -> Void) {
        (
            started: { logger.info("\(runningConfigLine($0, program: program))") },
            adopted: { logger.info("\(runningConfigLine($0, program: program, inPlace: true))") }
        )
    }

    static func runningConfigLine(_ snapshot: ConfigSnapshot, program: String, inPlace: Bool = false) -> String {
        "\(inPlace ? "without a reload: " : "")running config \(snapshot.path) sha256 \(snapshot.sha256); program \(program)"
    }

    struct StartConfig {
        let snapshot: ConfigSnapshot
        let config: Config
        let warnings: [ConfigValidationIssue]
        var rejected: ReloadRejection?
    }

    // The lookup runs once, here. The file it found is the one the controller watches and the one a restart passes
    // with --config, so a reload never looks again. A file left unread is named before loading, so a config that
    // fails to load still says which file sand read.
    static func startConfig(
        config: String?,
        lookup: ConfigLookup,
        arguments: [String],
        only: [String],
        validator: ConfigValidator,
        carry: ReloadCarry?,
        logger: Logger,
        lookupLogger: Logger
    ) throws -> (start: StartConfig, location: ConfigLocation, restartArguments: [String]) {
        let location = ConfigLocation.lookup(config, in: lookup)
        if let unread = location.unreadWarning {
            lookupLogger.warning(unread)
        }
        let start = try startConfig(path: try location.path(), only: only, validator: validator, carry: carry, logger: logger)
        return (start, location, location.restartArguments(arguments))
    }

    /// Removes the per-VM SSH files of this process's predecessor in a reload and of every sand that was killed.
    static func sweepSSHFiles(_ store: SSHFileStore, logger: Logger) {
        for folder in store.sweep() {
            logger.info("removed SSH files left by an earlier sand at \(folder.path)")
        }
    }

    // The config sand starts on. A process started by a reload whose file no longer passes the reload's own checks
    // serves the content the reload checked, so a file broken during the restart cannot leave the host without sand,
    // and a key sand does not know cannot slip past the reload. The file's problems are logged as the reload logs
    // them, and handed to the controller so it does not log them a second time.
    static func startConfig(path: String, only: [String], validator: ConfigValidator, carry: ReloadCarry?, logger: Logger) throws -> StartConfig {
        var file: ConfigSnapshot?
        do {
            let snapshot = try ConfigFile.readForCommand(path: path)
            file = snapshot
            let config = try Config.loadForCommand(snapshot)
            let warnings = try check(config, path: path, only: only, validator: validator)
            if let carry, carry.sha256 != snapshot.sha256, config.keyIssues.contains(where: { $0.severity == .warning }),
               let carried = carried(carry, file: snapshot, error: nil, path: path, only: only, validator: validator, logger: logger) {
                return carried
            }
            return StartConfig(snapshot: snapshot, config: config, warnings: warnings)
        } catch {
            guard let carried = carried(carry, file: file, error: error, path: path, only: only, validator: validator, logger: logger) else {
                throw error
            }
            return carried
        }
    }

    private static func carried(_ carry: ReloadCarry?, file: ConfigSnapshot?, error: Error?, path: String, only: [String], validator: ConfigValidator, logger: Logger) -> StartConfig? {
        guard let carried = carry?.snapshot(path: path), let config = try? Config.loadForCommand(carried),
              let warnings = try? check(config, path: path, only: only, validator: validator) else {
            return nil
        }
        var rejected: ReloadRejection?
        if let file, case .invalid(let kind, let problems) = ReloadCheck.fileChecks(file, only: only, validator: validator) {
            let rejection = ReloadRejection(snapshot: file, kind: kind, problems: problems)
            ReloadController.logRejection(rejection, logger: logger)
            rejected = rejection
        } else if let error {
            for problem in ReloadCheck.describe(error) {
                logger.error("config \(carried.path) not applied: \(problem)")
            }
        }
        logger.warning("serving the config the reload checked (sha256 \(carried.shortSHA)) until \(carried.path) changes again or sand gets SIGHUP")
        return StartConfig(snapshot: carried, config: config, warnings: warnings, rejected: rejected)
    }

    // The checks sand run makes before it starts anything. Returns the warnings to log. An --only name the config
    // does not know is a bad command line; a config that leaves nothing to serve cannot start.
    static func check(_ config: Config, path: String, only: [String], validator: ConfigValidator) throws -> [ConfigValidationIssue] {
        let result = StartCheck(config, only: only, validator: validator)
        if let failure = CommandFailure(configErrorsIn: result.errors, path: path) {
            throw failure
        }
        if !result.unknownOnly.isEmpty {
            throw ValidationError(result.unknownOnly.map(\.message).joined(separator: " "))
        }
        if let refusal = result.nothingToServe {
            throw CommandFailure(problems: ["\(Config.expandPath(path)): \(refusal)"])
        }
        return result.warnings + ConfigValidator.deprecationSummary(config) + ConfigFileSafety.issues(for: config, at: Config.expandPath(path))
    }

    // Runner types left here are ones no github entry offers, or ones --only leaves out. A script entry is served
    // by its own name, and only while it keeps a VM running.
    static func nothingToServe(_ config: Config, only: [String] = []) -> String? {
        let servesRoute = config.routes().contains { Config.serves($0.name, only: only) }
        let servesScript = config.script.contains { $0.resolvedWarm > 0 && Config.serves($0.name, only: only) }
        guard !servesRoute, !servesScript else {
            return nil
        }
        let types = config.runnerTypes.map(\.name).filter { Config.serves($0, only: only) }
        guard !config.script.isEmpty else {
            return "Nothing to serve: no github entry offers \(ConfigValidator.list(types)). sand validate shows how the config resolves."
        }
        let scripts = only.isEmpty ? "no script entry keeps a VM running" : "--only names no script entry that keeps a VM running"
        let users = config.script.filter { entry in types.contains { $0.lowercased() == entry.runnerType.lowercased() } }.map(\.name)
        let byName = users.isEmpty ? "" : " Script entries are served by their own names: \(ConfigValidator.list(users))."
        return "Nothing to serve: no github entry offers \(ConfigValidator.list(types)), and \(scripts).\(byName) sand validate shows how the config resolves."
    }

    // Every runner that holds a job is told to stop at the same moment, before anything is cut, and gets until the
    // shared deadline to report its job. GitHub refuses to delete a busy runner, so the idle ones are deregistered
    // early, a told one once it has reported, and a leftover VM's runner that may hold a job once its VM is gone. A
    // VM stopped after a report gets less time to shut down, so that the whole stop still fits the signal's cleanup
    // limit. Returns true when the stop cut off a job, or work that may have been one. A restart for a reload spares
    // the leftovers, which the new process waits for.
    @discardableResult
    static func stopRunners(
        _ work: Task<Void, Error>,
        slots: [WarmSlot],
        scheduler: OnDemandScheduler? = nil,
        builds: ToolCacheBuilds? = nil,
        reportLimit: Duration = RunnerControl.reportLimit,
        logger: Logger? = nil,
        sparingLeftovers: Bool = false
    ) async -> Bool {
        let deadline = ContinuousClock.now + reportLimit
        // A build holds no job, so it is cancelled and cleaned up at once, well inside the stop's limit.
        await builds?.cancelAll(reason: "the stop")
        if sparingLeftovers {
            for slot in slots {
                await slot.coordinator.spareLeftovers()
            }
        }
        var held: [Bool] = []
        var cutOff = false
        for slot in slots {
            await slot.coordinator.stopVM(by: deadline + RunnerControl.vmStopWindow)
            let holds = await slot.control.holdForStop()
            held.append(holds)
            // No session reaches a leftover's runner, so it cannot be told, and the stop cuts its job off.
            let keepsLeftover = await slot.coordinator.leftoverMayHoldJob()
            let runsOtherCommand = await slot.control.runsOtherCommand
            cutOff = cutOff || holds || keepsLeftover || runsOtherCommand
        }
        let told = zip(slots, held).filter(\.1).map(\.0.control.vm)
        if !told.isEmpty {
            logger?.info(RunnerControl.stopNowLine(told))
        }
        // Cancel first so a slot cannot loop back into a new clone, or retry ssh after its session is killed. A held
        // session outlives the cancel.
        work.cancel()
        await withTaskGroup(of: Void.self) { group in
            if let scheduler {
                group.addTask {
                    await scheduler.shutdown(reportBy: deadline)
                }
            }
            for (index, slot) in slots.enumerated() {
                let isHeld = held[index]
                group.addTask {
                    await slot.control.cancelHealthCheck()
                    let reported = isHeld ? await slot.control.endJob(by: deadline) == .reported : false
                    // launchd may kill sand before tart stop returns, so deregistration must not wait for it.
                    async let deregistered: Void = reported ? slot.coordinator.deregister() : ()
                    await slot.control.terminateProvisioning()
                    await slot.coordinator.cleanup(reason: "signal shutdown")
                    await deregistered
                }
                if !isHeld {
                    group.addTask {
                        await slot.coordinator.deregisterEarly()
                    }
                }
            }
        }
        _ = await work.result
        // A slot can activate a VM after the cleanup above and then unwind with CancellationError, which skips its own
        // cleanup. A leftover activated that late is still a job this sweep cuts off.
        for slot in slots {
            if await slot.coordinator.leftoverMayHoldJob() {
                cutOff = true
            }
            await slot.coordinator.cleanup(reason: "signal shutdown")
        }
        if let scheduler, await scheduler.cutJobsAtShutdown {
            cutOff = true
        }
        return cutOff
    }
}

// One warm loop's runner control and VM coordinator, which a stop uses together.
struct WarmSlot: Sendable {
    let control: RunnerControl
    let coordinator: VMShutdownCoordinator
}
