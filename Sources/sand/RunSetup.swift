import Foundation

// What sand run serves for a config: the warm loops, whether a route boots on demand, and every image it uses.
struct RunPlan {
    struct Warm {
        let config: Config.RunnerConfig
        let routeIndex: Int?
        var scriptEntry: Int? = nil
        // The runner type whose stopAfter this loop counts toward, shared with the type's other warm loops.
        var budgetType: String? = nil
        // The count its VMs feed, and the one a runner whose run.sh never listened feeds instead.
        var parkUnit: ParkUnit? = nil
        var listenUnit: ParkUnit? = nil
    }

    let warm: [Warm]
    let servesOnDemand: Bool
    let sources: [Config.VMSource]

    // Warm runners entries keep their order and come first, and script entries come last, so a config that works
    // today reserves the same slots.
    init(config: Config, only: [String], guest: (Config.VM) -> GuestOS?) {
        let routes = config.routes(guest: guest)
        let served = routes.enumerated().filter { Config.serves($0.element.name, only: only) }
        let entries = config.runners.enumerated().filter { $0.element.resolvedWarm > 0 && Config.serves($0.element.name, only: only) }
        warm = entries.map { index, runner in
            Warm(config: runner, routeIndex: routes.firstIndex { $0.source == .runner(index) }, parkUnit: .runner(runner.name))
        } + config.warmRouteRunners(guest: guest).filter { Config.serves($0.route.name, only: only) }.map {
            Warm(
                config: $0.config, routeIndex: $0.routeIndex, budgetType: $0.config.stopAfter == nil ? nil : $0.route.name,
                parkUnit: .runnerType(named: $0.route.name), listenUnit: .route(typeNamed: $0.route.name, server: $0.route.server)
            )
        } + config.scriptRunners().filter { Config.serves(config.script[$0.entryIndex].name, only: only) }.map {
            Warm(
                config: $0.config, routeIndex: nil, scriptEntry: $0.entryIndex, budgetType: $0.config.stopAfter == nil ? nil : $0.typeName,
                parkUnit: .script(config.script[$0.entryIndex].name)
            )
        }
        let onDemand = served.filter(\.element.isOnDemand)
        servesOnDemand = !onDemand.isEmpty
        let types = config.resolvedRunnerTypes
        sources = warm.map(\.config.vm.source) + onDemand.compactMap { _, route in
            switch route.source {
            case let .runnerType(type, _, _):
                return types[type].vm?.source
            case let .runner(index):
                return config.runners[index].vm.source
            }
        }
    }

    // Every served runners entry as today, then each served type's image once.
    static func preparedSources(config: Config, only: [String]) -> [(label: String, source: Config.VMSource)] {
        var sources = config.runners.enumerated().filter { Config.serves($0.element.name, only: only) }.map { index, runner in
            (label: runner.name.isEmpty ? "runner\(index + 1)" : runner.name, source: runner.vm.source)
        }
        var seen = Set(sources.map { $0.source.resolvedSource })
        let types = config.resolvedRunnerTypes
        for route in config.routes() where Config.serves(route.name, only: only) {
            guard case let .runnerType(type, _, _) = route.source, let source = types[type].vm?.source,
                  seen.insert(source.resolvedSource).inserted else {
                continue
            }
            sources.append((label: types[type].name, source: source))
        }
        for entry in config.script where entry.resolvedWarm > 0 && Config.serves(entry.name, only: only) {
            guard let type = config.scriptRunnerType(entry), let source = types[type].vm?.source, seen.insert(source.resolvedSource).inserted else {
                continue
            }
            sources.append((label: types[type].name, source: source))
        }
        return sources
    }
}

// The state file as sand run holds it. A config with an on-demand route always takes the lock; any other takes it
// only when the file exists, so two warm-only sand runs on one Mac still work and nothing is created for them.
enum RunState {
    static func open(directory: URL, servesOnDemand: Bool, logger: Logger) throws -> (store: OnDemandStateStore, state: OnDemandState)? {
        guard servesOnDemand || OnDemandStateStore.fileExists(directory: directory) else {
            return nil
        }
        let path = OnDemandStateStore.fileURL(directory: directory).path
        let store: OnDemandStateStore
        do {
            store = try OnDemandStateStore.open(directory: directory)
        } catch OnDemandStateError.locked(_, let pid) {
            let holder = pid.map { "pid \($0)" } ?? "pid unknown"
            guard servesOnDemand else {
                logger.info("on-demand runners on this Mac belong to sand run (\(holder)); leaving them to it")
                return nil
            }
            throw RunStateError.locked(holder: holder)
        } catch {
            guard servesOnDemand else {
                logger.error("\(error.localizedDescription); \(recovery(path: path))")
                return nil
            }
            throw RunStateError.unusable("\(error.localizedDescription); \(recovery(path: path))")
        }
        do {
            return (store, try store.read())
        } catch {
            guard servesOnDemand else {
                logger.error("\(error.localizedDescription); \(recovery(path: path))")
                return nil
            }
            throw RunStateError.unusable("\(error.localizedDescription); \(recovery(path: path))")
        }
    }

    static func recovery(path: String) -> String {
        "move \(path) aside, delete leftover <name>-od<n> VMs with tart delete, and remove their runners in GitHub's runner settings"
    }
}

enum RunStateError: LocalizedError, Equatable, CustomStringConvertible {
    case locked(holder: String)
    case unusable(String)

    var description: String {
        switch self {
        case .locked(let holder):
            return "another sand run (\(holder)) runs on-demand runners on this Mac; one of them per Mac keeps one count of macOS slots"
        case .unusable(let message):
            return "sand run cannot tell which on-demand VMs and runners are its own: \(message)"
        }
    }

    var errorDescription: String? {
        description
    }
}

// Everything sand run starts, built apart from Run so a test can look at it without booting anything.
@available(macOS 15.0, *)
struct RunSetup: Sendable {
    let runners: [Runner]
    let warmSlots: [WarmSlot]
    let scheduler: OnDemandScheduler?
    let servesOnDemand: Bool
    var store: OnDemandStateStore? = nil
    var drain = Drain(handles: [])
    var stopLogger: Logger?
    var orphans: [WarmLeftovers] = []
    var warmLocks: [WarmVMLock] = []
    var recordRegistrations: GitHubRegistrations? = nil
    let keys: GitHubAppKeys
    var scriptInputs = ScriptInputs()
    var toolCacheBuilds: ToolCacheBuilds? = nil
    var toolCachePlacer: ToolCacheBuildPlacer? = nil
    var reloadBuilds: ReloadBuilds? = nil
    var parks: TypeParks? = nil
    var parkFile: ParkFile? = nil

    var holdsStateLock: Bool {
        store != nil
    }

    // The parts of make that can throw, with no side effect but a lock taken and given back: what a reload checks
    // before it gives up any runner. A process that holds the state file cannot take its lock a second time. The keys
    // and secrets come last, since loading one can run a command, and are returned for a change that needs no reload.
    @discardableResult
    static func preflight(config: Config, only: [String], guest: @escaping @Sendable (Config.VM) -> GuestOS?, stateDirectory: URL, holdsStateLock: Bool, logger: Logger) async throws -> (keys: GitHubAppKeys, secrets: ScriptInputs) {
        let plan = RunPlan(config: config, only: only, guest: guest)
        let uses = try keyUses(config: config, only: only, guest: guest)
        for warm in plan.warm where warm.config.provisioner.type == .github {
            _ = try GitHubHost(serverUrl: warm.config.provisioner.github?.serverUrl)
        }
        if plan.servesOnDemand, !holdsStateLock {
            do {
                _ = try RunState.open(directory: stateDirectory, servesOnDemand: true, logger: logger)
            } catch let refusal as RunStateError {
                throw CommandFailure(problems: [refusal.description])
            }
        }
        let keys = try await loadKeys(uses)
        return (keys, try await ScriptInputs.load(config: config, only: only))
    }

    // The keys of the warm runners and of the demand clients that serve an on-demand route, each named once with
    // every entry that uses it.
    static func keyUses(config: Config, only: [String], guest: @escaping @Sendable (Config.VM) -> GuestOS?) throws -> [GitHubAppKeys.Use] {
        let plan = RunPlan(config: config, only: only, guest: guest)
        var sources = Set(plan.warm.compactMap { warm in
            warm.config.provisioner.type == .github ? warm.config.provisioner.github?.privateKeySource : nil
        })
        if plan.servesOnDemand {
            let routes = try ScheduledRoute.routes(config: config, only: only, guest: guest)
            sources.formUnion(try demandCredentials(config: config, routes: routes, guest: guest).compactMap { $0.1.keySource })
        }
        return GitHubAppKeys.uses(in: config).filter { sources.contains($0.source) }
    }

    // Each key is loaded once and only its SecKey kept. One that cannot be loaded stops the start, or refuses the
    // reload, with the line sand doctor prints for it.
    static func loadKeys(_ uses: [GitHubAppKeys.Use]) async throws -> GitHubAppKeys {
        do {
            return try await GitHubAppKeys.load(uses)
        } catch {
            throw CommandFailure(problems: [error.description])
        }
    }

    // Each demand client's key and credential, for the clients that serve an on-demand route.
    private static func demandCredentials(config: Config, routes: [ScheduledRoute], guest: @Sendable (Config.VM) -> GuestOS?) throws -> [(DemandClientKey, DemandCredential)] {
        let onDemand = Set(routes.filter { $0.served && $0.onDemand }.map(\.index))
        return try GitHubDemandClient.clientKeys(config: config).compactMap { key in
            let keyRoutes = DemandRoute.routes(config: config, entries: key.githubEntries, runners: key.runnerEntries, guest: guest)
            guard keyRoutes.contains(where: { onDemand.contains($0.index) }), let credential = GitHubDemandClient.credential(for: key, config: config) else {
                return nil
            }
            return (key, credential)
        }
    }

    static func make(
        config: Config,
        only: [String],
        level: LogLevel,
        logSink: LogFileSink?,
        processRunner: ProcessRunning,
        guestDetector: GuestOSDetector,
        stateDirectory: URL,
        keys: GitHubAppKeys,
        demandSession: @autoclosure () -> URLSessionProtocol = GitHubTransport.makeDemandSession(),
        carriedRuns: [String: Int] = [:],
        sshFiles: SSHFileStore? = nil,
        hostFacts: HostFacts = .thisMac,
        hostReading: HostReading = SystemHostReading(),
        diskReading: DiskReading = SystemDiskReading(),
        toolCacheHTTP: ToolCacheHTTP? = nil,
        toolCacheAttachment: ToolCacheAttachment = .flockOnly,
        configPath: String? = nil,
        logger: Logger
    ) async throws -> RunSetup {
        let guest: @Sendable (Config.VM) -> GuestOS? = { guestDetector.guest(for: $0) }
        let plan = RunPlan(config: config, only: only, guest: guest)
        let scriptInputs = try await ScriptInputs.load(config: config, only: only)
        let parkFile = ParkFile(stateDirectory: stateDirectory)
        parkFile.removeOwn()
        ParkFile.removeDead(directory: parkFile.directory)
        let opened: (store: OnDemandStateStore, state: OnDemandState)?
        do {
            opened = try RunState.open(directory: stateDirectory, servesOnDemand: plan.servesOnDemand, logger: logger)
        } catch let refusal as RunStateError {
            throw CommandFailure(problems: [refusal.description])
        }
        let records = opened.flatMap { opened in
            plan.servesOnDemand || !opened.state.runners.isEmpty ? opened : nil
        }
        // Only a guest known to be macOS reserves at start. One known only after its pull, such as a Linux image not
        // pulled yet, would otherwise hold a slot that a macOS entry after it needs, for as long as the pull takes.
        let slots = MacOSSlots(warmReservations: plan.warm.map(\.config).filter { guestDetector.guest(for: $0.vm) == .macos }.map(\.name))
        let memoryLimit = config.memoryLimit(on: hostFacts)
        let makeLogger: @Sendable (String) -> Logger = { label in Logger(label: label, minimumLevel: level, sink: logSink) }
        let parks = TypeParks(rules: config.parkRules(only: only), file: parkFile, logger: makeLogger("sand.park"))
        let hostLive = memoryLimit.flatMap { limit in
            limit.liveCheck == .off ? nil : HostLive(limit: limit, reading: hostReading, tartHome: guestDetector.tartHome, logger: makeLogger("sand.memory"))
        }
        if let memoryLimit {
            let outside = await hostLive?.outsideMb()
            for line in MemoryPlan(config: config, detector: guestDetector, limit: memoryLimit, only: only, outsideMb: outside).startLines() {
                logger.log(line.level, line.text)
            }
        } else {
            logger.info(MemoryPlan.unlimitedLine)
        }
        let hostDisk = HostDisk.make(config: config, only: only, guest: guest, reading: diskReading, tartHome: guestDetector.tartHome)
        if let hostDisk {
            logger.info(await hostDisk.startLine())
        } else {
            logger.info(HostDisk.unlimitedLine)
        }
        // A warm entry whose image is not pulled yet reserves nothing until its loop has pulled it.
        let coreLimit = config.coreLimit(on: hostFacts)
        if let coreLimit {
            logger.info("cores for guests: \(coreLimit.budget) \(coreLimit.source)")
        }
        let reservers = plan.memoryReservers(guest: guest)
        let memory: MemoryBudget? = memoryLimit == nil && coreLimit == nil ? nil : MemoryBudget(
            budgetMb: memoryLimit?.budgetMb,
            coreBudget: coreLimit?.budget,
            warmReservations: reservers.map { ($0.config.name, guestDetector.memoryMb(for: $0.config.vm).countedMb) },
            warmCores: coreLimit == nil ? [:] : Dictionary(reservers.compactMap { warm in guestDetector.cpuCount(for: warm.config.vm).map { (warm.config.name, $0) } }, uniquingKeysWith: { first, _ in first })
        )
        let warmStart = WarmStart(plan: plan, stateDirectory: stateDirectory, logger: logger)
        var listed: [Tart.ListedVM]?
        if (records.map { !$0.state.runners.isEmpty } ?? false) || !warmStart.owned.isEmpty {
            listed = try? await Tart(processRunner: processRunner, logger: makeLogger("tart.sand")).list()
        }
        if let records, !records.state.runners.isEmpty {
            for vm in RecordCleanup.keptSlots(state: records.state, listed: listed) {
                await slots.addKept(vm)
            }
            if let memory {
                for kept in RecordCleanup.keptMemory(state: records.state, listed: listed, detector: guestDetector, logger: logger) {
                    await memory.addKept(kept.vm, mb: kept.mb, cores: memory.coreBudget == nil ? 0 : guestDetector.cpuCount(vmNamed: kept.vm) ?? 0)
                }
            }
        }
        let adopted = await warmStart.adopt(slots: slots, listed: listed)
        var adoptedMemory: [String: MemoryBudget.Holder] = [:]
        if let memory {
            adoptedMemory = await warmStart.adopt(memory: memory, listed: listed, detector: guestDetector, logger: logger)
        }
        let imageRefresh = ImageRefreshCoordinator(sources: plan.sources)
        let provisioner = GitHubProvisioner()
        let runnerVersionResolver = GitHubRunnerVersionResolver.standard(stateDirectory: stateDirectory)
        let runnerCache = RunnerCache(
            trees: .standard(stateDirectory: stateDirectory, tart: Tart(processRunner: processRunner, logger: makeLogger("tart.sand"))),
            facts: .standard(stateDirectory: stateDirectory)
        )
        let credentials = GitHubCredentialCache()
        let holds = GitHubHolds()
        let apps = RecordCleanup.apps(config: config)
        // Without an HTTP client nothing is built, so a setup made in a test never reaches GitHub.
        let toolCacheBuilds = toolCacheHTTP.flatMap { http in
            makeToolCacheBuilds(
                config: config, only: only, guest: guest, keys: keys, credentials: credentials,
                environment: ToolCacheBuildEnvironment(
                    processRunner: processRunner, guestDetector: guestDetector, imageRefresh: imageRefresh, http: http,
                    attachment: toolCacheAttachment, sshFiles: sshFiles, pullGate: hostDisk, diskReserve: Int64(hostDisk?.limit.reserveBytes ?? 0),
                    configPath: configPath, facts: runnerCache.facts,
                    suspension: ToolCacheSuspension.Setup(
                        store: .standard(root: ToolCacheGuard.root(stateDirectory: stateDirectory)), host: ToolCacheSuspension.Host(processRunner: processRunner),
                        tartHome: guestDetector.tartHome
                    ),
                    logger: makeLogger("sand.tool-cache")
                ),
                stateDirectory: stateDirectory, host: hostFacts
            )
        }
        // A config that builds no tool cache still removes what an earlier one left, a suspended builder included.
        let toolCacheRoot = ToolCacheGuard.root(stateDirectory: stateDirectory)
        if toolCacheHTTP != nil, toolCacheBuilds == nil, FileManager.default.fileExists(atPath: toolCacheRoot.path) {
            await ToolCacheLeftovers(
                root: toolCacheRoot, tart: Tart(processRunner: processRunner, logger: makeLogger("tart.sand")), attachment: toolCacheAttachment,
                logger: makeLogger("sand.tool-cache")
            ).cleanAll(listed: nil)
        }
        let toolCachePlacer = toolCacheBuilds.map { builds in
            ToolCacheBuildPlacer(
                builds: builds,
                bases: ToolCacheBuildPlacer.bases(routes: (try? ScheduledRoute.routes(config: config, only: only, guest: guest)) ?? [], warm: plan.warm.map(\.config)),
                slots: slots, memory: memory, hostLive: hostLive, hostDisk: hostDisk,
                tart: Tart(processRunner: processRunner, logger: makeLogger("tart.sand"), pullGate: hostDisk), guestDetector: guestDetector,
                countsForeign: !plan.servesOnDemand, linuxWarm: Set(plan.warm.map(\.config).filter { guestDetector.guest(for: $0.vm) == .linux }.map(\.name)),
                logger: makeLogger("sand.tool-cache")
            )
        }
        var session: URLSessionProtocol?
        var shared: GitHubRegistrations?
        if records != nil || warmStart.needsOthers(apps: apps) {
            let made = demandSession()
            session = made
            shared = GitHubRegistrations(
                apps: await RecordCleanup.registrationApps(config: config, loaded: keys, logger: makeLogger("sand.scheduler")),
                session: made,
                credentials: credentials,
                holds: holds
            )
        }

        var scheduler: OnDemandScheduler?
        if let records, let session, let shared {
            let routes = try ScheduledRoute.routes(config: config, only: only, guest: guest)
            let schedulerLogger = makeLogger("sand.scheduler")
            var clients: [JobDemandSource] = []
            for (key, credential) in try demandCredentials(config: config, routes: routes, guest: guest) {
                let name = key.githubEntries.first.map(config.githubLabel) ?? key.runnerEntries.first.map { "runner \(config.runners[$0].name)" } ?? "?"
                clients.append(try GitHubDemandClient(
                    config: config,
                    entries: key.githubEntries,
                    runnerEntries: key.runnerEntries,
                    session: session,
                    auth: try DoctorJobs.appAuth(credential, keys: keys),
                    guest: guest,
                    credentials: credentials,
                    holds: holds,
                    clock: .system,
                    log: { level, message in schedulerLogger.log(level, "\(name): \(message)") }
                ))
            }
            let topLevel = config.pollInterval.flatMap { ConfigDuration($0)?.seconds } ?? ConfigDuration(Config.defaultPollInterval)?.seconds ?? 30
            scheduler = OnDemandScheduler(
                routes: routes,
                clients: clients,
                warmRunners: plan.warm.compactMap { warm in
                    guard let routeIndex = warm.routeIndex, let github = warm.config.provisioner.github,
                          let apiURL = try? GitHubHost(serverUrl: github.serverUrl).apiURL else {
                        return nil
                    }
                    let scope: RunnerScope = github.repository.map { .repository("\(github.organization)/\($0)") } ?? .organization(github.organization)
                    return WarmRunnerInfo(vm: warm.config.name, routeIndex: routeIndex, apiURL: apiURL, scope: scope)
                },
                registrations: shared,
                apps: apps,
                records: OnDemandRecords(store: records.store, state: records.state, logger: schedulerLogger),
                slots: slots,
                memory: memory,
                hostLive: hostLive,
                hostDisk: hostDisk,
                coreSource: coreLimit?.source ?? "",
                environment: OnDemandEnvironment(
                    tart: Tart(processRunner: processRunner, logger: makeLogger("tart.sand"), pullGate: hostDisk),
                    imageRefresh: imageRefresh,
                    runnerVersionResolver: runnerVersionResolver,
                    runnerCache: runnerCache,
                    provisioner: provisioner,
                    guestDetector: guestDetector,
                    logger: makeLogger,
                    sshFiles: sshFiles,
                    toolCachePlacer: plan.servesOnDemand ? toolCachePlacer : nil,
                    toolCacheAttachment: toolCacheAttachment
                ),
                parks: parks,
                topLevelPollInterval: .seconds(topLevel),
                logger: schedulerLogger
            )
        }

        var budgets: [String: RunBudget] = [:]
        for type in config.resolvedRunnerTypes {
            if let stopAfter = type.stopAfter {
                let key = RunBudget.key(runnerType: type.name)
                budgets[key] = RunBudget(limit: stopAfter, finished: carriedRuns[key] ?? 0)
            }
        }
        // With no on-demand route served, the placer watches the warm runners' phases itself.
        let warmObserver: RunnerObserver? = if plan.servesOnDemand { scheduler } else if let toolCachePlacer { toolCachePlacer } else { scheduler }
        let parkEndsRun = !plan.servesOnDemand && plan.warm.allSatisfy { $0.config.stopAfter != nil }
        var runners: [Runner] = []
        var warmSlots: [WarmSlot] = []
        var handles: [WarmDrainHandle] = []
        for (index, warm) in plan.warm.enumerated() {
            let runnerConfig = warm.config
            let runnerIndex = index + 1
            let logLabel = runnerConfig.name.isEmpty ? "runner\(runnerIndex)" : runnerConfig.name
            let tart = Tart(processRunner: processRunner, logger: makeLogger("tart.\(logLabel)"), pullGate: hostDisk)
            let shutdownLogger = makeLogger("sand.shutdown.\(runnerIndex)")
            let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: shutdownLogger, sshFiles: sshFiles, runnerTrees: runnerCache.trees), logger: shutdownLogger)
            let control = RunnerControl(vm: runnerConfig.name, logger: makeLogger("host.\(logLabel)"))
            warmSlots.append(WarmSlot(control: control, coordinator: coordinator))
            let log: @Sendable (LogLevel, String) -> Void = { level, message in logger.log(level, "runner \(logLabel): \(message)") }
            let github = try githubService(for: runnerConfig.provisioner, credentials: credentials, keys: keys, log: log)
            if let github {
                logger.info("\(logLabel): GitHub host \(github.host)")
            }
            let registrations = try githubService(for: runnerConfig.provisioner, credentials: credentials, keys: keys, holds: holds, cachePolicy: .reloadIgnoringLocalCacheData, log: log).map(WarmRegistrations.init)
            let carried = carriedRuns[logLabel] ?? 0
            let leftovers = WarmLeftovers(
                vm: runnerConfig.name,
                lock: warmStart.lock(runnerConfig.name),
                directory: warmStart.directory,
                registrations: WarmRecordRegistrations(own: registrations, others: shared, apps: apps),
                tart: tart,
                runnerTrees: runnerCache.trees,
                coordinator: coordinator,
                slots: slots,
                adopted: adopted[runnerConfig.name],
                memory: memory,
                adoptedMemory: adoptedMemory[runnerConfig.name],
                logger: makeLogger("host.\(logLabel)")
            )
            let handle = WarmDrainHandle(
                label: logLabel,
                control: control,
                registrations: registrations,
                registrationScope: registrations?.scope,
                completedRuns: carried,
                leftovers: leftovers,
                logger: makeLogger("host.\(logLabel)")
            )
            handles.append(handle)
            runners.append(Runner(
                tart: tart,
                github: github,
                provisioner: provisioner,
                runnerVersionResolver: runnerVersionResolver,
                runnerCache: runnerCache,
                config: runnerConfig,
                shutdownCoordinator: coordinator,
                control: control,
                vmName: runnerConfig.name,
                logLabel: logLabel,
                logLevel: level,
                logSink: logSink,
                imageRefresh: imageRefresh?.refreshes(runnerConfig.vm.source) == true ? imageRefresh : nil,
                macOSSlots: slots,
                memory: memory,
                hostLive: hostLive,
                hostDisk: hostDisk,
                guestDetector: guestDetector,
                observer: warmObserver,
                drain: handle,
                leftovers: leftovers,
                registrations: registrations,
                carriedRuns: carried,
                sshFiles: sshFiles,
                scriptInput: warm.scriptEntry.flatMap { scriptInputs.holder(for: config.script[$0].name) } ?? ScriptInputHolder(),
                budget: warm.budgetType.flatMap { budgets[RunBudget.key(runnerType: $0)] },
                toolCacheAttachment: toolCacheAttachment,
                parking: warm.parkUnit.map { WarmParking(parks: parks, unit: $0, listenUnit: warm.listenUnit) },
                parkEndsRun: parkEndsRun
            ))
        }
        let orphans = warmStart.orphanLocks.map { vm, lock in
            WarmLeftovers(
                vm: vm,
                lock: lock,
                directory: warmStart.directory,
                registrations: WarmRecordRegistrations(own: nil, others: shared, apps: apps),
                tart: Tart(processRunner: processRunner, logger: makeLogger("tart.\(vm)")),
                runnerTrees: runnerCache.trees,
                coordinator: nil,
                slots: slots,
                adopted: adopted[vm],
                memory: memory,
                adoptedMemory: adoptedMemory[vm],
                waitsForMissingApp: false,
                logger: makeLogger("host.\(vm)")
            )
        }
        return RunSetup(
            runners: runners,
            warmSlots: warmSlots,
            scheduler: scheduler,
            servesOnDemand: plan.servesOnDemand,
            store: records?.store,
            drain: Drain(handles: handles, scheduler: scheduler, budgets: budgets, builds: toolCacheBuilds),
            stopLogger: makeLogger("sand.shutdown"),
            orphans: orphans,
            warmLocks: Array(warmStart.locks.values) + Array(warmStart.orphanLocks.values),
            recordRegistrations: shared,
            keys: keys,
            scriptInputs: scriptInputs,
            toolCacheBuilds: toolCacheBuilds,
            // A scheduler without an on-demand route ends once the records it settles are done, so the placer runs on its own.
            toolCachePlacer: plan.servesOnDemand ? nil : toolCachePlacer,
            reloadBuilds: toolCacheBuilds.map { ToolCacheReloadBuilds(builds: $0, only: only, guest: guest, detector: guestDetector, facts: runnerCache.facts, host: hostFacts) },
            parks: parks,
            parkFile: parkFile
        )
    }

    // One build target for each image the served macOS VMs build, warm or on demand, holding what every one of them
    // that takes it calls for. actions.add is read with the App of each runner that clones the image, through the
    // installation token its GitHubService already mints.
    static func makeToolCacheBuilds(
        config: Config,
        only: [String],
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        keys: GitHubAppKeys,
        credentials: GitHubCredentialCache,
        environment: ToolCacheBuildEnvironment,
        stateDirectory: URL,
        host: HostFacts,
        mode: ToolCacheBuilds.Mode = .serve
    ) -> ToolCacheBuilds? {
        let log: @Sendable (LogLevel, String) -> Void = { level, message in environment.logger.log(level, message) }
        let token: @Sendable (Config.Provisioner.GitHub) -> (@Sendable () async throws -> String?)? = { github in
            guard let service = try? githubService(for: .init(type: .github, script: nil, github: github), credentials: credentials, keys: keys, log: log) else {
                return nil
            }
            return { try await service.installationToken() }
        }
        let facts = environment.facts
        let detector = environment.guestDetector
        let (vms, warm) = ToolCacheBuilds.served(config: config, only: only, guest: guest)
        let source = ToolCacheBuilds.TargetSource(
            targets: { ToolCacheBuilds.targets(vms: vms, warm: warm, guest: guest, facts: facts, detector: detector, token: token) },
            unknownLinux: { ToolCacheBuilds.unknownLinux(vms: vms, warm: warm, guest: guest, facts: facts, detector: detector) }
        )
        let targets = source.targets()
        guard !targets.isEmpty || !source.unknownLinux().isEmpty else {
            return nil
        }
        return ToolCacheBuilds(targets: targets, source: source, environment: environment, root: ToolCacheGuard.root(stateDirectory: stateDirectory), unbuildable: {
            ToolCacheBuilds.unbuildable(config: config, only: only, guest: guest, facts: facts, detector: detector, host: host, now: environment.now())
        }, mode: mode)
    }

    // After the runners are stopped, so the state file was flushed under the lock.
    func close() {
        parkFile?.close()
        store?.releaseLock()
        for lock in warmLocks {
            lock.release()
        }
    }

    // Without an on-demand route this is today's group, which waits for every entry before it throws, and fails when
    // a loop with a stopAfter stopped short at a park while the others ended. With one,
    // the scheduler never ends on its own, so the first failed entry ends the group as a signal would, and the
    // scheduler stops its runners through the stop rule.
    // Records of VM names no slot here uses are settled and asked about beside the slots, and left for the next
    // start once the slots end.
    func run() async throws {
        if let toolCacheBuilds {
            let scheduler = self.scheduler
            let placer = toolCachePlacer
            await toolCacheBuilds.setOnReady {
                if let placer {
                    placer.kick()
                } else {
                    Task { await scheduler?.step() }
                }
            }
            Task { await toolCacheBuilds.start() }
        }
        let orphans = self.orphans
        let settling: Task<Void, Never>? = orphans.isEmpty ? nil : Task {
            await withTaskGroup(of: Void.self) { group in
                for orphan in orphans {
                    group.addTask {
                        await orphan.settleThenAsk()
                    }
                }
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await runSlots()
            } onCancel: {
                settling?.cancel()
            }
        } catch {
            settling?.cancel()
            await settling?.value
            throw error
        }
        settling?.cancel()
        await settling?.value
    }

    private func runSlots() async throws {
        let runners = self.runners
        let scheduler = self.scheduler
        let servesOnDemand = self.servesOnDemand
        let placing = toolCachePlacer.map { placer in Task { await placer.run() } }
        defer {
            placing?.cancel()
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for runner in runners {
                group.addTask {
                    try await runner.run()
                }
            }
            if let scheduler {
                group.addTask {
                    await scheduler.run()
                }
            }
            guard servesOnDemand else {
                var failure: Error?
                var parked: [BoundedRunParked] = []
                while let result = await group.nextResult() {
                    guard case let .failure(error) = result else {
                        continue
                    }
                    if let run = error as? BoundedRunParked {
                        parked.append(run)
                    } else if failure == nil {
                        failure = error
                    }
                }
                if let failure {
                    throw failure
                }
                if let exit = await BoundedRunParked.exit(parked) {
                    stopLogger?.error(exit.problems.joined())
                    throw exit
                }
                return
            }
            while try await group.next() != nil {}
        }
    }

    private static func githubService(
        for provisioner: Config.Provisioner?,
        credentials: GitHubCredentialCache,
        keys: GitHubAppKeys,
        holds: GitHubHolds? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        log: @escaping @Sendable (LogLevel, String) -> Void
    ) throws -> GitHubService? {
        guard let provisioner, provisioner.type == .github, let githubConfig = provisioner.github else {
            return nil
        }
        return GitHubService(
            auth: try keys.auth(app: githubConfig.app ?? .appId(0), source: githubConfig.privateKeySource),
            session: URLSession.shared,
            organization: githubConfig.organization,
            repository: githubConfig.repository,
            host: try GitHubHost(serverUrl: githubConfig.serverUrl),
            credentials: credentials,
            holds: holds,
            cachePolicy: cachePolicy,
            log: log
        )
    }
}

// The warm records sand run finds at start. Each VM name with records is locked before anything boots: a slot's
// own, or an earlier name's that no other sand process holds, which this process then settles.
struct WarmStart {
    let directory: URL
    let locks: [String: WarmVMLock]
    let orphanLocks: [String: WarmVMLock]
    let owned: [WarmRecords.Found]
    private let identities: [String: WarmRecordRegistrations.Identity]
    private let warmOrder: [String]

    init(plan: RunPlan, stateDirectory: URL, logger: Logger) {
        directory = WarmRecords.directory(stateDirectory: stateDirectory)
        warmOrder = plan.warm.map(\.config.name)
        var locks: [String: WarmVMLock] = [:]
        var identities: [String: WarmRecordRegistrations.Identity] = [:]
        for warm in plan.warm {
            locks[warm.config.name] = WarmVMLock(directory: directory, vm: warm.config.name)
            identities[warm.config.name] = Self.identity(of: warm.config.provisioner)
        }
        let scan = WarmRecords.scan(directory: directory)
        var orphanLocks: [String: WarmVMLock] = [:]
        for vm in scan.vms.sorted() {
            let lock = locks[vm] ?? WarmVMLock(directory: directory, vm: vm)
            let outcome = lock.acquire()
            guard locks[vm] == nil else {
                continue
            }
            switch outcome {
            case .acquired:
                logger.info("settling the warm runner records of VM \(vm), which this config does not keep warm")
                orphanLocks[vm] = lock
            case .held(let pid):
                logger.info("the warm runner records of VM \(vm) belong to another sand process (\(pid.map { "pid \($0)" } ?? "pid unknown")); leaving them and the VM alone")
            case .failed(let message):
                logger.error("\(message); leaving the warm runner records of VM \(vm) alone")
            }
        }
        self.locks = locks
        self.orphanLocks = orphanLocks
        self.identities = identities
        owned = scan.found.filter { locks[$0.record.vm]?.isHeld == true || orphanLocks[$0.record.vm] != nil }
    }

    func lock(_ vm: String) -> WarmVMLock {
        locks[vm] ?? WarmVMLock(directory: directory, vm: vm)
    }

    func needsOthers(apps: Set<AppIdentity>) -> Bool {
        owned.contains { found in
            let record = found.record
            guard RecordCleanup.needsRequest(record), apps.contains(RecordCleanup.app(of: record)) else {
                return false
            }
            guard let own = identities[record.vm] else {
                return true
            }
            return !(own.apiURL == record.apiURL && own.app == record.app && own.scope == record.scope)
        }
    }

    // A leftover VM that runs, or that sand cannot see, and is not Linux holds a macOS slot before any slot starts:
    // a slot's in config order, an earlier name's as kept.
    func adopt(slots: MacOSSlots, listed: [Tart.ListedVM]?) async -> [String: MacOSSlots.Holder] {
        var adopted: [String: MacOSSlots.Holder] = [:]
        for vm in warmOrder + orphanLocks.keys.sorted() {
            guard let newest = owned.filter({ $0.record.vm == vm }).max(by: { $0.record.createdAt < $1.record.createdAt })?.record,
                  newest.guest != GuestOS.linux.rawValue, RecordCleanup.runs(newest, listed: listed) else {
                continue
            }
            if orphanLocks[vm] != nil {
                await slots.addKept(vm)
                adopted[vm] = .kept(vm)
            } else {
                adopted[vm] = await slots.adoptLeftover(vm)
            }
        }
        return adopted
    }

    // Every leftover VM that runs, Linux too, at the size in its own config.json: a slot's own memory when its place
    // in config order lets it, an earlier name's as kept.
    func adopt(memory: MemoryBudget, listed: [Tart.ListedVM]?, detector: GuestOSDetector, logger: Logger) async -> [String: MemoryBudget.Holder] {
        var adopted: [String: MemoryBudget.Holder] = [:]
        for vm in warmOrder + orphanLocks.keys.sorted() {
            guard let newest = owned.filter({ $0.record.vm == vm }).max(by: { $0.record.createdAt < $1.record.createdAt })?.record,
                  RecordCleanup.runs(newest, listed: listed) else {
                continue
            }
            let mb = RecordCleanup.keptMemory(of: vm, detector: detector, logger: logger)
            let cores = memory.coreBudget == nil ? 0 : detector.cpuCount(vmNamed: vm) ?? 0
            if orphanLocks[vm] != nil {
                await memory.addKept(vm, mb: mb, cores: cores)
                adopted[vm] = .kept(vm)
            } else {
                adopted[vm] = await memory.adoptLeftover(vm, mb: mb, cores: cores)
            }
        }
        return adopted
    }

    static func identity(of provisioner: Config.Provisioner) -> WarmRecordRegistrations.Identity? {
        guard provisioner.type == .github, let github = provisioner.github, let apiURL = try? GitHubHost(serverUrl: github.serverUrl).apiURL else {
            return nil
        }
        let scope: RunnerScope = github.repository.map { .repository("\(github.organization)/\($0)") } ?? .organization(github.organization)
        return (apiURL, github.app ?? .appId(0), scope)
    }
}

extension RunPlan {
    // Warm entries known to be macOS past the macOS slots would wait for an earlier warm entry to end, so they reserve
    // no memory. sand run refuses such a config, so this keeps the sums that sand validate and sand doctor print for it
    // to the VMs that would boot.
    func memoryReservers(guest: (Config.VM) -> GuestOS?) -> [Warm] {
        var macOS = 0
        return warm.filter { entry in
            guard guest(entry.config.vm) == .macos else {
                return true
            }
            macOS += 1
            return macOS <= ConfigValidator.macOSGuestsPerHost
        }
    }
}
