import ArgumentParser
import Darwin
import Foundation

@available(macOS 15.0, *)
struct Prepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check the config, pull the missing images and build the tool caches it needs.",
        discussion: """
            prepare checks the config as sand run does, pulls the images it names
            that Tart does not have yet, then builds the tool caches the config needs
            while no sand run serves on this Mac. It boots only tool cache builder VMs,
            and short VMs that only read which system an image runs (system check
            boots), and loads GitHub App keys only to fetch the actions
            that tool caches add from your own servers. sand run builds tool caches
            by itself when the Mac is idle, so prepare matters most where warm
            runners hold every macOS slot.

            It exits 0 when every image it wants is in place, 1 when a build or a
            pull failed, and 75 when it left builds or pulls because a sand run
            serves or waits to serve, the macOS slots are full, or the disk would
            go below host.disk.reserve.
            """
    )

    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @OptionGroup
    var logLevel: LogLevelOptions
    @Option(name: .long, help: "Pull only the images of this runner type or script entry, and build only the tool caches they take. Repeat it to name more.")
    var only: [String] = []
    @Flag(name: .long, help: "Only check the config and pull images, as prepare did before it built tool caches.")
    var noToolCaches: Bool = false

    mutating func run() async throws {
        try await Self.prepare(config: config, only: only, logLevel: logLevel, fromDryRun: false, toolCaches: !noToolCaches)
    }

    static let dryRunNotice = "sand run --dry-run is now sand prepare --no-tool-caches, which does the same"

    static func prepare(config path: String?, only: [String], logLevel: LogLevelOptions, fromDryRun: Bool, toolCaches: Bool) async throws {
        let allowedRoot = try RootCheck.check(fromDryRun ? "run" : "prepare")
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink(terminal: LogTerminal.standardError())
        let logger = Logger(label: "sand", minimumLevel: level, sink: logSink)
        let current = CurrentRun()
        let signalHandler = SignalHandler(
            signals: [SIGINT, SIGTERM],
            quit: SIGQUIT,
            logger: Logger(label: "sand.shutdown", minimumLevel: level, sink: logSink),
            timeout: 45,
            runningVMs: { RunningVMs.shared.names },
            cutOffJobs: { await current.cutOffJobs }
        ) {
            await current.stop()
        }
        logger.info("=== sand prepare start ===")
        if let allowedRoot {
            logger.warning(allowedRoot)
        }
        if fromDryRun {
            logger.warning("\(dryRunNotice)")
        }
        try DependencyChecker.requireCommands(["tart"])
        let detector = GuestOSDetector()
        let (start, location, _) = try Run.startConfig(
            config: path,
            lookup: ConfigLookup(),
            arguments: CommandLine.arguments,
            only: only,
            validator: ConfigValidator(detector: detector),
            carry: nil,
            logger: logger,
            lookupLogger: logger
        )
        for warning in start.warnings {
            logger.warning("\(warning.message)")
        }
        if case .found = location {
            logger.info("prepare: config \(start.snapshot.path)")
        }
        let config = start.config
        let processRunner = SystemProcessRunner()
        let stateDirectory = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
        let facts = ImageFactsStore.standard(stateDirectory: stateDirectory)
        let pullGate = HostDisk.make(config: config, only: only, detector: detector, facts: facts, reading: SystemDiskReading())
        let build = toolCaches ? PrepareBuild(
            config: config,
            only: only,
            stateDirectory: stateDirectory,
            environment: ToolCacheBuildEnvironment(
                processRunner: processRunner, guestDetector: detector, http: SystemToolCacheHTTP(), attachment: .system,
                sshFiles: SSHFileStore.standard(stateDirectory: stateDirectory), pullGate: pullGate, diskReserve: Int64(pullGate?.limit.reserveBytes ?? 0),
                configPath: start.snapshot.path, facts: facts,
                logger: Logger(label: "sand.tool-cache", minimumLevel: level, sink: logSink)
            ),
            logger: logger
        ) : nil
        // A pull runs in its own process group, so only a cancel stops it.
        guard let work = await current.start({
            let code = try await run(config: config, only: only, processRunner: processRunner, level: level, logSink: logSink, logger: logger, pullGate: pullGate, build: build)
            if code != 0 {
                throw ExitCode(code)
            }
        }) else {
            await signalHandler.waitForShutdown()
            return
        }
        let result = await work.result
        await signalHandler.waitForShutdown()
        try result.get()
    }

    // The pulls, then the builds. Returns the exit code.
    static func run(config: Config, only: [String], processRunner: ProcessRunning, level: LogLevel, logSink: LogFileSink?, logger: Logger, pullGate: HostDisk?, build: PrepareBuild?) async throws -> Int32 {
        let pulls = try await pull(config: config, only: only, processRunner: processRunner, level: level, logSink: logSink, logger: logger, pullGate: pullGate)
        guard let build else {
            let parts = [pulls.failed > 0 ? "\(pulls.failed) failed" : nil, pulls.left > 0 ? "\(pulls.left) left out" : nil].compactMap { $0 }
            logger.info("prepare complete\(parts.isEmpty ? "" : ", \(parts.joined(separator: ", "))")")
            return pulls.failed > 0 ? 1 : pulls.left > 0 ? 75 : 0
        }
        var summary = try await build.run()
        summary.left += pulls.left
        summary.failed += pulls.failed
        logger.info(summary.line)
        return summary.exitCode
    }

    struct Pulls: Sendable, Equatable {
        var left = 0
        var failed = 0
    }

    // A pull that would leave less than host.disk.reserve free is left out with the line sand run waits on, a pull that
    // fails is counted, and the others are still pulled, then the builds tried.
    static func pull(config: Config, only: [String], processRunner: ProcessRunning, level: LogLevel, logSink: LogFileSink?, logger: Logger, pullGate: HostDisk? = nil) async throws -> Pulls {
        var pulls = Pulls()
        for (label, source) in RunPlan.preparedSources(config: config, only: only) {
            let tart = Tart(processRunner: processRunner, logger: Logger(label: "tart.\(label)", minimumLevel: level, sink: logSink), pullGate: pullGate)
            if source.type == .oci {
                logger.info("prepare: image \(source.resolvedSource) for \(label)")
                do {
                    try await tart.prepare(source: source.resolvedSource)
                } catch let refused as PullRefused {
                    logger.warning("prepare: image \(source.resolvedSource) for \(label) left out: \(refused.line)")
                    pulls.left += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    logger.error("prepare: image \(source.resolvedSource) for \(label) failed: \(String(describing: error))")
                    pulls.failed += 1
                }
            } else {
                logger.info("prepare: local source \(source.resolvedSource) for \(label); skipping registry pull")
            }
        }
        return pulls
    }
}
