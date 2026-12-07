import ArgumentParser
import Foundation

enum DestroyError: LocalizedError, Equatable, CustomStringConvertible {
    case runLocked(pid: Int32?)
    case stateUnreadable(String)
    case recordsLeft([String])
    case locksUnchecked([String])
    case toolCacheBuilding(pid: Int32)

    var description: String {
        switch self {
        case .runLocked(let pid):
            return "sand run (\(pid.map { "pid \($0)" } ?? "another process")) is using these runners; stop it first"
        case .stateUnreadable(let reason):
            return "\(reason); recorded on-demand runners were left alone"
        case .recordsLeft(let vms):
            return "these runners are still recorded: \(vms.joined(separator: ", ")); run sand destroy again once their jobs end"
        case .locksUnchecked(let vms):
            return "cannot tell whether a running sand holds these VMs: \(vms.joined(separator: ", ")); they were left alone"
        case .toolCacheBuilding(let pid):
            return "a tool cache build by pid \(pid) is running; stop sand first"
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
        let allowedRoot = try RootCheck.check("destroy")
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
        let logger = Logger(label: "sand.destroy", minimumLevel: level, sink: logSink)
        if let allowedRoot {
            logger.warning(allowedRoot)
        }
        try DependencyChecker.requireCommands(["tart"])
        let path = try Self.configPath(self.config, lookup: ConfigLookup(), logger: logger)
        let config = try Config.loadForCommand(path: path)
        let issues = ConfigValidator().validate(config)
        let errors = CommandFailure(configErrorsIn: issues, path: path)?.problems ?? []
        for warning in issues where errors.isEmpty && warning.severity == .warning {
            logger.warning("\(warning.message)")
        }
        let tart = Tart(processRunner: SystemProcessRunner(), logger: Logger(label: "tart.destroy", minimumLevel: level, sink: logSink))
        let session = GitHubTransport.makeDemandSession()
        let credentials = GitHubCredentialCache()
        let holds = GitHubHolds()
        try await Self.destroy(
            config: config,
            validationErrors: errors,
            tart: tart,
            stateDirectory: OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser),
            registrations: { app in
                GitHubRegistrations(
                    apps: await RecordCleanup.registrationApps(config: config, loaded: GitHubAppKeys(), only: [app], logger: logger),
                    session: session,
                    credentials: credentials,
                    holds: holds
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

    // Warm VMs go unless the config has validation errors or a running sand holds their lock. A warm VM with a record
    // goes only once its registration is gone, and recorded on-demand runners are handled even with validation errors,
    // each through the stop rule, so a registration is deleted before its VM. A state file or lock file that does not
    // exist is never created.
    static func destroy(
        config: Config,
        validationErrors: [String],
        tart: Tart,
        stateDirectory: URL,
        registrations: @escaping @Sendable (AppIdentity) async -> RunnerRegistrations,
        deadline: Duration = recordsDeadline,
        logger: Logger
    ) async throws {
        let warmNames = validationErrors.isEmpty ? config.warmRouteRunners().map(\.vmName) + config.scriptRunners().map(\.vmName) : []
        let warmDirectory = WarmRecords.directory(stateDirectory: stateDirectory)
        let warmScan = WarmRecords.scan(directory: warmDirectory, vms: Set(warmNames))
        let stateExists = OnDemandStateStore.fileExists(directory: stateDirectory)
        let shared = AppRegistrations(make: registrations)
        let apps = RecordCleanup.apps(config: config)
        let trees = RunnerTreeFiles.standard(stateDirectory: stateDirectory, tart: tart)
        async let warmOutcome = destroyWarmRecords(names: warmNames, scan: warmScan, directory: warmDirectory, tart: tart, trees: trees, registrations: shared, apps: apps, deadline: deadline, logger: logger)
        var recordsError: DestroyError?
        var left: [String] = []
        if stateExists {
            do {
                left = try await destroyRecords(
                    config: config,
                    tart: tart,
                    trees: trees,
                    directory: stateDirectory,
                    registrations: shared,
                    deadline: deadline,
                    logger: logger
                )
            } catch OnDemandStateError.locked(_, let pid) {
                recordsError = .runLocked(pid: pid)
            } catch {
                recordsError = .stateUnreadable(error.localizedDescription)
            }
        }
        let warm = await warmOutcome
        defer {
            for lock in warm.locks {
                lock.release()
            }
        }
        var firstError: Error?
        let destroyer = VMDestroyer(tart: tart, logger: logger, runnerTrees: trees)
        for name in warmNames where !warm.keep.contains(name) {
            do {
                try await destroyer.destroy(name: name)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if recordsError == nil, warm.locked {
            recordsError = .runLocked(pid: warm.lockedBy)
        }
        // The image, its lock file and its downloads stay: deleting the image is how an operator asks for a rebuild. So
        // does a half-built image whose builder is suspended, which its build record claims.
        let toolCacheRoot = ToolCacheGuard.root(stateDirectory: stateDirectory)
        var building: [ToolCacheGuard.Record] = []
        if FileManager.default.fileExists(atPath: toolCacheRoot.path) {
            building = await ToolCacheLeftovers(root: toolCacheRoot, tart: tart, attachment: .flockOnly, logger: logger).cleanAll(listed: nil) { _ in .claims }
        }
        if recordsError == nil, let build = building.first {
            recordsError = .toolCacheBuilding(pid: build.pid)
        }
        left += warm.left
        if recordsError == nil, !left.isEmpty {
            recordsError = .recordsLeft(left.sorted())
        }
        if recordsError == nil, !warm.unchecked.isEmpty {
            recordsError = .locksUnchecked(warm.unchecked)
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

    struct WarmOutcome: Sendable {
        var keep: Set<String> = []
        var left: [String] = []
        var unchecked: [String] = []
        var locked = false
        var lockedBy: Int32?
        var locks: [WarmVMLock] = []
    }

    // The newest record of a VM decides whether the VM may go, as at the start of sand run. A warm slot holds its
    // VM's lock from before its first clone, so a VM whose lock a running sand holds is left, with its records if it
    // has any. A holder makes the lock file first, so a VM without one has no holder. The locks taken here are kept
    // until the VMs are gone, so a sand that starts meanwhile clones only after that.
    private static func destroyWarmRecords(
        names: [String],
        scan: WarmRecords.Scan,
        directory: URL,
        tart: Tart,
        trees: RunnerTreeFiles,
        registrations: RunnerRegistrations,
        apps: Set<AppIdentity>,
        deadline: Duration,
        logger: Logger
    ) async -> WarmOutcome {
        var outcome = WarmOutcome()
        let recorded = scan.vms
        let candidates = Set(names).filter { vm in
            recorded.contains(vm) || FileManager.default.fileExists(atPath: WarmVMLock(directory: directory, vm: vm).path)
        }
        guard !candidates.isEmpty else {
            return outcome
        }
        for unreadable in scan.unreadable {
            logger.error(WarmRecords.cannotRead(unreadable))
        }
        var trackers: [(vm: String, acting: Bool, tracker: TrackedRunner)] = []
        for vm in candidates.sorted() {
            let lock = WarmVMLock(directory: directory, vm: vm)
            switch lock.acquire() {
            case .acquired:
                outcome.locks.append(lock)
            case .held(let pid):
                logger.warning("leaving VM \(vm) alone: sand run (\(pid.map { "pid \($0)" } ?? "another process")) holds it")
                outcome.locked = true
                outcome.lockedBy = pid
                outcome.keep.insert(vm)
                continue
            case .failed(let message) where recorded.contains(vm):
                logger.error("\(message); leaving VM \(vm) and its records alone")
                outcome.keep.insert(vm)
                outcome.left.append(vm)
                continue
            case .failed(let message):
                logger.error("\(message); leaving VM \(vm) alone")
                outcome.keep.insert(vm)
                outcome.unchecked.append(vm)
                continue
            }
            let found = scan.found.filter { $0.record.vm == vm }
            let newest = WarmRecords.newestActing(found)
            for record in found {
                let start = WarmRecords.start(record.record, newest: record.url == newest)
                let store = WarmRecordStore(url: record.url, durable: record.record.phase == "vmGone" ? .vmGone : .other, calls: .system, logger: logger)
                if RecordCleanup.needsRequest(record.record), !apps.contains(RecordCleanup.app(of: record.record)) {
                    logger.error(RecordCleanup.missingApp(record.record))
                    outcome.left.append(vm)
                    if start != .vmGone {
                        outcome.keep.insert(vm)
                    }
                    continue
                }
                let phase: RunnerPhase
                switch start {
                case .drop:
                    await store.remove(vm: vm)
                    continue
                case .vmGone:
                    phase = .vmGone
                case .act(let acting):
                    phase = acting
                }
                trackers.append((vm, start != .vmGone, TrackedRunner(
                    record: record.record,
                    phase: phase,
                    recordWritten: true,
                    slot: nil,
                    slots: nil,
                    records: store,
                    registrations: registrations,
                    teardown: VMTeardown(tart: tart, logger: logger, runnerTrees: trees),
                    control: RunnerControl(),
                    delegate: SilentRunnerDelegate(),
                    clock: .system,
                    retryInterval: deadline,
                    waits: false,
                    logger: logger
                )))
            }
        }
        let actionable = trackers.map(\.tracker)
        let work = Task {
            await withTaskGroup(of: Void.self) { group in
                for tracker in actionable {
                    group.addTask { await tracker.tick() }
                }
            }
        }
        await OnDemandScheduler.wait(for: work, atMost: deadline, sleep: { try await Task.sleep(for: $0) })
        for (vm, acting, tracker) in trackers where await tracker.phase != .gone {
            outcome.left.append(vm)
            if acting {
                outcome.keep.insert(vm)
            }
        }
        outcome.left = Array(Set(outcome.left)).sorted()
        return outcome
    }

    // Every record at once, under one deadline. Returns the VMs whose records stay.
    private static func destroyRecords(
        config: Config,
        tart: Tart,
        trees: RunnerTreeFiles,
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
                teardown: VMTeardown(tart: tart, logger: logger, runnerTrees: trees),
                control: RunnerControl(),
                delegate: SilentRunnerDelegate(),
                clock: .system,
                retryInterval: deadline,
                waits: false,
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

// Each App's registrations are made at its first request, so no key is loaded for an App that nothing is asked about,
// and every request of one App waits for the same one.
actor AppRegistrations: RunnerRegistrations {
    private let make: @Sendable (AppIdentity) async -> RunnerRegistrations
    private var made: [AppIdentity: Task<RunnerRegistrations, Never>] = [:]

    init(make: @escaping @Sendable (AppIdentity) async -> RunnerRegistrations) {
        self.make = make
    }

    func register(apiURL: String, app: GitHubApp, scope: RunnerScope, name: String, labels: [String], runnerGroup: String?) async -> RegistrationAnswer {
        await registrations(AppIdentity(apiURL: apiURL, app: app)).register(apiURL: apiURL, app: app, scope: scope, name: name, labels: labels, runnerGroup: runnerGroup)
    }

    func delete(_ registration: RecordedRegistration) async -> DeleteAnswer {
        await registrations(registration.identity).delete(registration)
    }

    func check(_ registration: RecordedRegistration) async -> RunnerCheck {
        await registrations(registration.identity).check(registration)
    }

    func find(_ registration: RecordedRegistration) async -> NameLookup {
        await registrations(registration.identity).find(registration)
    }

    private func registrations(_ app: AppIdentity) async -> RunnerRegistrations {
        if let task = made[app] {
            return await task.value
        }
        let make = self.make
        let task = Task { await make(app) }
        made[app] = task
        return await task.value
    }
}

private extension RecordedRegistration {
    var identity: AppIdentity {
        AppIdentity(apiURL: apiURL, app: app)
    }
}
