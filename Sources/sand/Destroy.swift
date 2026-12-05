import ArgumentParser
import Foundation

enum DestroyError: LocalizedError, Equatable, CustomStringConvertible {
    case runLocked(pid: Int32?)
    case stateUnreadable(String)
    case recordsLeft([String])

    var description: String {
        switch self {
        case .runLocked(let pid):
            return "sand run (\(pid.map { "pid \($0)" } ?? "another process")) is using these runners; stop it first"
        case .stateUnreadable(let reason):
            return "\(reason); recorded on-demand runners were left alone"
        case .recordsLeft(let vms):
            return "these on-demand runners are still recorded: \(vms.joined(separator: ", ")); run sand destroy again once their jobs end"
        }
    }

    var errorDescription: String? {
        description
    }
}

@available(macOS 15.0, *)
struct Destroy: AsyncParsableCommand {
    static let recordsDeadline: Duration = .seconds(60)

    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @OptionGroup
    var logLevel: LogLevelOptions

    func run() async throws {
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
        let logger = Logger(label: "sand.destroy", minimumLevel: level, sink: logSink)
        try DependencyChecker.requireCommands(["tart"])
        let path = try Self.configPath(self.config, lookup: ConfigLookup(), logger: logger)
        let config = try Config.loadForCommand(path: path)
        let issues = ConfigValidator().validate(config)
        let errors = CommandFailure(configErrorsIn: issues, path: path)?.problems ?? []
        for warning in issues where errors.isEmpty && warning.severity == .warning {
            logger.warning("\(warning.message)")
        }
        let tart = Tart(processRunner: SystemProcessRunner(), logger: Logger(label: "tart.destroy", minimumLevel: level, sink: logSink))
        try await Self.destroy(
            config: config,
            validationErrors: errors,
            tart: tart,
            stateDirectory: OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser),
            registrations: {
                GitHubRegistrations(
                    apps: await RecordCleanup.registrationApps(config: config, loaded: GitHubAppKeys(), logger: logger),
                    session: GitHubTransport.makeDemandSession(),
                    credentials: GitHubCredentialCache(),
                    holds: GitHubHolds()
                )
            },
            logger: logger
        )
    }

    static func configPath(_ config: String?, lookup: ConfigLookup, logger: Logger) throws -> String {
        let location = ConfigLocation.lookup(config, in: lookup)
        let path = try location.path()
        if case .found = location {
            logger.info("config \(path)")
        }
        return path
    }

    // Warm VMs go as today unless the config has validation errors. Recorded on-demand runners are handled even
    // then, each through the stop rule, so a registration is deleted before its VM. A state file that does not
    // exist is never created, and no lock is taken for it.
    static func destroy(
        config: Config,
        validationErrors: [String],
        tart: Tart,
        stateDirectory: URL,
        registrations: () async -> RunnerRegistrations,
        deadline: Duration = recordsDeadline,
        logger: Logger
    ) async throws {
        var firstError: Error?
        if validationErrors.isEmpty {
            let destroyer = VMDestroyer(tart: tart, logger: logger)
            for name in config.runners.map(\.name) + config.warmRouteRunners().map(\.vmName) {
                do {
                    try await destroyer.destroy(name: name)
                } catch {
                    if firstError == nil {
                        firstError = error
                    }
                }
            }
        }
        var recordsError: DestroyError?
        if OnDemandStateStore.fileExists(directory: stateDirectory) {
            do {
                let left = try await destroyRecords(
                    config: config,
                    tart: tart,
                    directory: stateDirectory,
                    registrations: await registrations(),
                    deadline: deadline,
                    logger: logger
                )
                if !left.isEmpty {
                    recordsError = .recordsLeft(left)
                }
            } catch OnDemandStateError.locked(_, let pid) {
                recordsError = .runLocked(pid: pid)
            } catch {
                recordsError = .stateUnreadable(error.localizedDescription)
            }
        }
        if !validationErrors.isEmpty {
            throw CommandFailure(problems: validationErrors)
        }
        if let firstError {
            throw firstError
        }
        if let recordsError {
            throw recordsError
        }
    }

    // Every record at once, under one deadline. Returns the VMs whose records stay.
    private static func destroyRecords(
        config: Config,
        tart: Tart,
        directory: URL,
        registrations: RunnerRegistrations,
        deadline: Duration,
        logger: Logger
    ) async throws -> [String] {
        let store = try OnDemandStateStore.open(directory: directory)
        let state = try store.read()
        guard !state.runners.isEmpty else {
            return []
        }
        let records = OnDemandRecords(store: store, state: state, logger: logger)
        let listed = try? await tart.list()
        let apps = RecordCleanup.apps(config: config)
        var trackers: [TrackedRunner] = []
        var left: [String] = []
        for record in state.runners {
            if RecordCleanup.needsRequest(record), !apps.contains(RecordCleanup.app(of: record)) {
                logger.error(RecordCleanup.missingApp(record))
                left.append(record.vm)
                continue
            }
            if RecordCleanup.mayStillBeCloned(record, listed: listed, now: Date()) {
                logger.warning("VM \(record.vm) is not there yet, and a clone that a stopped sand run started may still make it; run sand destroy again in a few minutes")
                left.append(record.vm)
                continue
            }
            trackers.append(TrackedRunner(
                record: record,
                phase: RecordCleanup.startPhase(record, listed: listed),
                recordWritten: true,
                slot: nil,
                slots: nil,
                records: records,
                registrations: registrations,
                teardown: VMTeardown(tart: tart, logger: logger),
                control: RunnerControl(),
                delegate: SilentRunnerDelegate(),
                clock: .system,
                retryInterval: deadline,
                logger: logger
            ))
        }
        let actionable = trackers
        let work = Task {
            await withTaskGroup(of: Void.self) { group in
                for tracker in actionable {
                    group.addTask { await tracker.tick() }
                }
            }
        }
        await OnDemandScheduler.wait(for: work, atMost: deadline, sleep: { try await Task.sleep(for: $0) })
        for tracker in trackers where await tracker.phase != .gone {
            left.append(tracker.vm)
        }
        await records.flush()
        return left.sorted()
    }
}
