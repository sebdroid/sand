import ArgumentParser
import Darwin
import Foundation

@main
@available(macOS 15.0, *)
struct Sand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        subcommands: [Run.self, Destroy.self, Doctor.self, Validate.self]
    )

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let reply = SSHAskpass.reply(environment: ProcessInfo.processInfo.environment, arguments: arguments) {
            Darwin.exit(SSHAskpass.respond(reply, to: .standardOutput))
        }
        await main(nil)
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
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
    @OptionGroup
    var logLevel: LogLevelOptions
    @Flag(name: .long, help: "Validate configuration and prepare VM images without booting.")
    var dryRun: Bool = false
    @Option(name: .long, help: "Serve only this runner type or runners entry. Repeat it to name more.")
    var only: [String] = []

    mutating func run() async throws {
        let carry = dryRun ? nil : ReloadCarry.take()
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
        let logger = Logger(label: "sand", minimumLevel: level, sink: logSink)
        logger.info("=== sand run start ===")
        if let carry {
            logger.info("started by a reload")
            carry.remove()
        }
        try DependencyChecker.requireCommands(dryRun ? ["tart"] : ["tart", "ssh", "scp"])
        let snapshot = try ConfigFile.readForCommand(path: config)
        let config = try Config.loadForCommand(snapshot)
        let guestDetector = GuestOSDetector()
        for warning in try Self.check(config, path: self.config, only: only, validator: ConfigValidator(detector: guestDetector)) {
            logger.warning("\(warning.message)")
        }
        let processRunner = SystemProcessRunner()
        if dryRun {
            try await Self.dryRun(config: config, only: only, processRunner: processRunner, level: level, logSink: logSink, logger: logger)
            return
        }

        let setup = try await RunSetup.make(
            config: config,
            only: only,
            level: level,
            logSink: logSink,
            processRunner: processRunner,
            guestDetector: guestDetector,
            stateDirectory: OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser),
            carriedRuns: carry?.runs ?? [:],
            logger: logger
        )
        let work = Task { try await setup.run() }
        let shutdownLogger = Logger(label: "sand.shutdown", minimumLevel: level, sink: logSink)
        let signalHandler = SignalHandler(signals: [SIGINT, SIGTERM], logger: shutdownLogger, timeout: 45) {
            await Run.stopRunners(work, controls: setup.controls, coordinators: setup.coordinators, scheduler: setup.scheduler)
        }
        let result = await work.result
        await signalHandler.waitForShutdown()
        try result.get()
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
        return result.warnings
    }

    static func dryRun(config: Config, only: [String], processRunner: ProcessRunning, level: LogLevel, logSink: LogFileSink?, logger: Logger) async throws {
        for (label, source) in RunPlan.dryRunSources(config: config, only: only) {
            let tart = Tart(processRunner: processRunner, logger: Logger(label: "tart.\(label)", minimumLevel: level, sink: logSink))
            if source.type == .oci {
                logger.info("dry-run: prepare source \(source.resolvedSource) for \(label)")
                try await tart.prepare(source: source.resolvedSource)
            } else {
                logger.info("dry-run: local source \(source.resolvedSource) for \(label); skipping registry pull")
            }
        }
        logger.info("dry-run complete")
    }

    // Runner types left here are ones no github entry offers, or ones --only leaves out.
    static func nothingToServe(_ config: Config, only: [String] = []) -> String? {
        let servesRoute = config.routes().contains { Config.serves($0.name, only: only) }
        guard !servesRoute, !config.runners.contains(where: { Config.serves($0.name, only: only) }) else {
            return nil
        }
        let types = config.runnerTypes.map(\.name).filter { Config.serves($0, only: only) }
        let entries = only.isEmpty ? "this config has no runners entries" : "--only names no runners entry"
        return "Nothing to serve: no github entry offers \(ConfigValidator.list(types)), and \(entries). sand validate shows how the config resolves."
    }

    static func stopRunners(_ work: Task<Void, Error>, controls: [RunnerControl], coordinators: [VMShutdownCoordinator], scheduler: OnDemandScheduler? = nil) async {
        // Cancel first so a slot cannot loop back into a new clone, or retry ssh after its session is killed.
        work.cancel()
        await withTaskGroup(of: Void.self) { group in
            if let scheduler {
                group.addTask {
                    await scheduler.shutdown()
                }
            }
            for control in controls {
                group.addTask {
                    await control.terminateProvisioning()
                    await control.cancelHealthCheck()
                }
            }
            for coordinator in coordinators {
                group.addTask {
                    await coordinator.cleanup(reason: "signal shutdown")
                }
                // launchd may kill sand before tart stop returns, so deregistration must not wait for it.
                group.addTask {
                    await coordinator.deregister()
                }
            }
        }
        _ = await work.result
        // A slot can activate a VM after the cleanup above and then unwind with CancellationError, which skips its own cleanup.
        for coordinator in coordinators {
            await coordinator.cleanup(reason: "signal shutdown")
        }
    }
}
