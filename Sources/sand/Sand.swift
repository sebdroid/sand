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
}

@available(macOS 15.0, *)
struct Run: AsyncParsableCommand {
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
    @OptionGroup
    var logLevel: LogLevelOptions
    @Flag(name: .long, help: "Validate configuration and prepare VM images without booting.")
    var dryRun: Bool = false

    mutating func run() async throws {
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
        let logger = Logger(label: "sand", minimumLevel: level, sink: logSink)
        logger.info("=== sand run start ===")
        let requiredDependencies = dryRun ? ["tart"] : ["tart", "ssh", "scp"]
        let missing = DependencyChecker.missingCommands(requiredDependencies)
        if !missing.isEmpty {
            throw ValidationError("Missing required dependencies in PATH: \(missing.joined(separator: ", ")). Install them and re-run.")
        }
        let configPath = Config.expandPath(config)
        let config = try Config.load(path: configPath)
        let validator = ConfigValidator()
        let issues = validator.validate(config) + ConfigFileSafety.issues(for: config, at: configPath)
        let errors = issues.filter { $0.severity == .error }
        if !errors.isEmpty {
            let message = errors.map(\.message).joined(separator: " ")
            throw ValidationError("Config validation failed: \(message)")
        }
        for warning in issues where warning.severity == .warning {
            logger.warning("\(warning.message)")
        }
        let processRunner = SystemProcessRunner()
        if dryRun {
            for (index, runnerConfig) in config.runners.enumerated() {
                let runnerIndex = index + 1
                let runnerName = runnerConfig.name
                let logLabel = runnerName.isEmpty ? "runner\(runnerIndex)" : runnerName
                let tart = Tart(processRunner: processRunner, logger: Logger(label: "tart.\(logLabel)", minimumLevel: level, sink: logSink))
                let source = runnerConfig.vm.source.resolvedSource
                if runnerConfig.vm.source.type == .oci {
                    logger.info("dry-run: prepare source \(source) for \(logLabel)")
                    try await tart.prepare(source: source)
                } else {
                    logger.info("dry-run: local source \(source) for \(logLabel); skipping registry pull")
                }
            }
            logger.info("dry-run complete")
            return
        }
        if let runner = config.runners.first(where: { $0.provisioner.github?.privateKeyCommand != nil }) {
            let message = "runner \(runner.name): \(GitHubAppKeys.settingPrefix).privateKeyCommand is not supported by this build yet; use privateKeyPath"
            logger.error(message)
            throw ValidationError(message)
        }
        let appKeys: GitHubAppKeys
        do {
            appKeys = try await GitHubAppKeys.load(config.runners)
        } catch {
            logger.error(error.description)
            throw error
        }

        let provisioner = GitHubProvisioner()
        let runnerVersionResolver = GitHubRunnerVersionResolver()
        let runnerCache = RunnerCache()
        let imageRefresh = ImageRefreshCoordinator(sources: config.runners.map(\.vm.source))
        var runners: [Runner] = []
        var cleanupTargets: [VMShutdownCoordinator] = []
        var runnerControls: [RunnerControl] = []
        for (index, runnerConfig) in config.runners.enumerated() {
            let runnerIndex = index + 1
            let runnerName = runnerConfig.name
            let logLabel = runnerName.isEmpty ? "runner\(runnerIndex)" : runnerName
            let tart = Tart(processRunner: processRunner, logger: Logger(label: "tart.\(logLabel)", minimumLevel: level, sink: logSink))
            let shutdownLogger = Logger(label: "sand.shutdown.\(runnerIndex)", minimumLevel: level, sink: logSink)
            let destroyer = VMDestroyer(tart: tart, logger: shutdownLogger)
            let shutdownCoordinator = VMShutdownCoordinator(destroyer: destroyer, logger: shutdownLogger)
            let runnerControl = RunnerControl()
            cleanupTargets.append(shutdownCoordinator)
            runnerControls.append(runnerControl)
            let github = try githubService(for: runnerConfig.provisioner, keys: appKeys)
            if let github {
                logger.info("\(logLabel): GitHub host \(github.host)")
            }
            let runner = Runner(
                tart: tart,
                github: github,
                provisioner: provisioner,
                runnerVersionResolver: runnerVersionResolver,
                runnerCache: runnerCache,
                config: runnerConfig,
                shutdownCoordinator: shutdownCoordinator,
                control: runnerControl,
                vmName: runnerName,
                logLabel: logLabel,
                logLevel: level,
                logSink: logSink,
                imageRefresh: imageRefresh?.refreshes(runnerConfig.vm.source) == true ? imageRefresh : nil
            )
            runners.append(runner)
        }
        let work = Task { [runners] in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for runner in runners {
                    group.addTask {
                        try await runner.run()
                    }
                }
                try await group.waitForAll()
            }
        }
        let shutdownLogger = Logger(label: "sand.shutdown", minimumLevel: level, sink: logSink)
        let signalHandler = SignalHandler(signals: [SIGINT, SIGTERM], logger: shutdownLogger, timeout: 45) { [runnerControls, cleanupTargets] in
            await Run.stopRunners(work, controls: runnerControls, coordinators: cleanupTargets)
        }
        let result = await work.result
        await signalHandler.waitForShutdown()
        try result.get()
    }

    static func stopRunners(_ work: Task<Void, Error>, controls: [RunnerControl], coordinators: [VMShutdownCoordinator]) async {
        // Cancel first so a slot cannot loop back into a new clone, or retry ssh after its session is killed.
        work.cancel()
        await withTaskGroup(of: Void.self) { group in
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

    private func githubService(for provisioner: Config.Provisioner?, keys: GitHubAppKeys) throws -> GitHubService? {
        guard let provisioner, provisioner.type == .github, let githubConfig = provisioner.github,
              let key = keys.holder(for: githubConfig) else {
            return nil
        }
        return GitHubService(
            auth: GitHubAuth(appId: githubConfig.appId, key: key),
            session: URLSession.shared,
            organization: githubConfig.organization,
            repository: githubConfig.repository,
            host: try GitHubHost(serverUrl: githubConfig.serverUrl)
        )
    }
}
