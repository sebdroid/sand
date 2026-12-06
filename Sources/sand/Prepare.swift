import ArgumentParser
import Darwin
import Foundation

@available(macOS 15.0, *)
struct Prepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check the config and pull the missing images it names.",
        discussion: """
            prepare boots no VM and loads no GitHub App key. It checks the config
            as sand run does, then pulls each oci image that a served runner type
            or runners entry names and Tart does not have yet. sand run pulls a
            missing image by itself, so prepare only moves that wait to before the
            first job.
            """
    )

    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @OptionGroup
    var logLevel: LogLevelOptions
    @Option(name: .long, help: "Pull only the images of this runner type, runners entry or script entry. Repeat it to name more.")
    var only: [String] = []

    mutating func run() async throws {
        try await Self.prepare(config: config, only: only, logLevel: logLevel, fromDryRun: false)
    }

    static let dryRunNotice = "sand run --dry-run is now sand prepare, which does the same"

    static func prepare(config path: String?, only: [String], logLevel: LogLevelOptions, fromDryRun: Bool) async throws {
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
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
        if fromDryRun {
            logger.warning("\(dryRunNotice)")
        }
        try DependencyChecker.requireCommands(["tart"])
        let (start, location, _) = try Run.startConfig(
            config: path,
            lookup: ConfigLookup(),
            arguments: CommandLine.arguments,
            only: only,
            validator: ConfigValidator(detector: GuestOSDetector()),
            carry: nil,
            logger: logger
        )
        for warning in start.warnings {
            logger.warning("\(warning.message)")
        }
        if case .found = location {
            logger.info("prepare: config \(start.snapshot.path)")
        }
        let config = start.config
        let processRunner = SystemProcessRunner()
        let detector = GuestOSDetector()
        let pullGate = HostDisk.make(config: config, only: only, guest: { detector.guest(for: $0) }, reading: SystemDiskReading(), tartHome: detector.tartHome)
        // A pull runs in its own process group, so only a cancel stops it.
        guard let work = await current.start({ try await pull(config: config, only: only, processRunner: processRunner, level: level, logSink: logSink, logger: logger, pullGate: pullGate) }) else {
            await signalHandler.waitForShutdown()
            return
        }
        let result = await work.result
        await signalHandler.waitForShutdown()
        try result.get()
    }

    // A pull that would leave less than host.disk.reserve free stops prepare with the line sand run waits on.
    static func pull(config: Config, only: [String], processRunner: ProcessRunning, level: LogLevel, logSink: LogFileSink?, logger: Logger, pullGate: HostDisk? = nil) async throws {
        for (label, source) in RunPlan.preparedSources(config: config, only: only) {
            let tart = Tart(processRunner: processRunner, logger: Logger(label: "tart.\(label)", minimumLevel: level, sink: logSink), pullGate: pullGate)
            if source.type == .oci {
                logger.info("prepare: image \(source.resolvedSource) for \(label)")
                try await tart.prepare(source: source.resolvedSource)
            } else {
                logger.info("prepare: local source \(source.resolvedSource) for \(label); skipping registry pull")
            }
        }
        logger.info("prepare complete")
    }
}
