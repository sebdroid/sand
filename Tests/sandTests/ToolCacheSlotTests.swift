import Foundation
import Synchronization
import Testing
@testable import sand

private final class MadeRegistrations: Sendable {
    private let made = Mutex<[AppIdentity]>([])

    var apps: [AppIdentity] { made.withLock { $0 } }

    func add(_ app: AppIdentity) {
        made.withLock { $0.append(app) }
    }
}

private final class Phases: RunnerObserver {
    private let phases = Mutex<[WarmPhase]>([])

    var all: [WarmPhase] {
        phases.withLock { $0 }
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        phases.withLock { $0.append(phase) }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheSlotTests {
    // MARK: MacOSSlots

    @Test func aBuilderTakesOnlyASlotNobodyHoldsReservesOrUsesUnknownToSand() async {
        let reserved = MacOSSlots(capacity: 2, warmReservations: ["w1", "w2"])
        #expect(await !reserved.takeBuilder("sand-tool-cache-a"))

        let slots = MacOSSlots(capacity: 2, warmReservations: [])
        await slots.setForeign(["someone-elses"])
        #expect(await slots.takeOnDemand("od1"))
        #expect(await !slots.takeBuilder("sand-tool-cache-a"))
        await slots.setForeign([])
        #expect(await slots.takeBuilder("sand-tool-cache-a"))
        #expect(await slots.holders().contains(.builder("sand-tool-cache-a")))
        #expect(await slots.freeForOnDemand() == 0)
        await slots.release(.builder("sand-tool-cache-a"))
        #expect(await slots.freeForOnDemand() == 1)
    }

    @Test func aBuilderVMInAWarmSlotIsHeldAndNeverForeign() async {
        let slots = MacOSSlots(capacity: 2, warmReservations: ["slot"])
        _ = try? await slots.acquireWarm("slot", guest: .macos, logger: Logger(label: "test", minimumLevel: .critical))
        await slots.setBuilder("sand-tool-cache-a", in: "slot")
        #expect(await slots.heldNames() == ["slot", "sand-tool-cache-a"])
        await slots.setForeign(["sand-tool-cache-a", "other"])
        #expect(await slots.holders().filter { if case .foreign = $0 { true } else { false } } == [.foreign("other")])
        await slots.setBuilder(nil, in: "slot")
        #expect(await slots.heldNames() == ["slot"])
    }

    // MARK: A warm runner

    @Test func aWarmRunnerBuildsInItsOwnSlotThenBootsItsJobInTheSameIteration() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let jobs = Box(0)
        rig.host.onStart("./job.sh") { _ in
            jobs.update { $0 += 1 }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let phases = Phases()
        let slots = MacOSSlots(warmReservations: ["slot"])
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: rig.diskutil, logger: logger)
        let records = WarmRecords.directory(stateDirectory: try TemporaryFolders.make("state"))
        let lockDuringBuild = Box<WarmVMLock.Outcome?>(nil)
        let builderVM = rig.builderVM
        rig.host.onTart("clone") { arguments in
            guard arguments.contains(builderVM) else { return }
            let probe = WarmVMLock(directory: records, vm: "slot")
            lockDuringBuild.set(probe.acquire())
            probe.release()
        }
        let leftovers = WarmLeftovers(
            vm: "slot", lock: WarmVMLock(directory: records, vm: "slot"), directory: records,
            registrations: WarmRecordRegistrations(own: nil, others: FakeRegistrations(log: EventLog()), apps: []),
            tart: tart, coordinator: nil, slots: nil, runningVMs: RunningVMs(), logger: logger
        )
        let runner = Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(), runnerCache: RunnerCache(),
            config: Config.RunnerConfig(name: "slot", vm: rig.base.vm, provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil), preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil),
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil,
            sshRetryDelays: [0.01], sshWaitInterval: 0.001, macOSSlots: slots,
            guestDetector: GuestOSDetector(tartHome: rig.tartHome), observer: phases, leftovers: leftovers, toolCacheBuilds: builds
        )

        try await runner.run()

        #expect(lockDuringBuild.get == .held(pid: getpid()))
        #expect(jobs.get == 1)
        #expect(phases.all.prefix(2) == [.buildingToolCache, .booting])
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
        let runArguments = try #require(rig.host.runArguments("slot"))
        #expect(runArguments.contains("\(rig.tartHome.path)/vms/slot/sand-tool-cache.img:sync=none"))
        #expect(rig.lines.count("tool cache build: builder VM \(rig.builderVM) from golden in the macOS slot of slot") == 1)
    }

    // MARK: The on-demand scheduler

    private static func yaml(image: String) -> String {
        """
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              toolCache: { image: \(image), build: true }
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
        \(SchedulerFixture.defaultGitHub)
        """
    }

    @Test func aPassThatBootsNothingStartsTheBuildInAFreeSlot() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let gate = Box(false)
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=finish"] = { _ in
            reached.set(true)
            while !gate.get { try await Task.sleep(for: .milliseconds(5)) }
            return succeeded("SAND_TCB unmounted\n")
        } }
        let f = try await SchedulerFixture(yaml: Self.yaml(image: rig.image), toolCacheBuilds: builds)

        await f.scheduler.tick()
        try await waitUntil("the build in a free slot") { reached.get }
        #expect(await f.slots.holders().contains(.builder(rig.builderVM)))
        #expect(await f.slots.freeForOnDemand() == 1)

        gate.set(true)
        try await waitUntil("the build to end") { await f.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
        await f.scheduler.shutdown()
    }

    @Test func noBuildStartsWhileWarmRunnersReserveEverySlot() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let f = try await SchedulerFixture(yaml: Self.yaml(image: rig.image), warmReservations: ["w1", "w2"], toolCacheBuilds: builds)
        await f.scheduler.tick()
        try await f.settlePolls()
        #expect(await f.slots.holders().isEmpty)
        #expect(await rig.phase(builds) == .ready)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    @Test func aJobThatArrivesDuringTheBuildBootsInTheOtherSlot() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=finish"] = { _ in
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let f = try await SchedulerFixture(yaml: Self.yaml(image: rig.image), toolCacheBuilds: builds)
        await f.scheduler.tick()
        try await waitUntil("the build") { reached.get }

        f.demand.setJobs([f.job(1)])
        try await f.advance(.seconds(31))

        try await f.waitFor("an on-demand VM beside the build") { await f.slots.holders().contains(.onDemand("macos-27-od1")) }
        #expect(await f.slots.holders().contains(.builder(rig.builderVM)))
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    @Test func aWarmRunnerThatBuildsIsNoSupplySoAReleasedJobBootsOnDemand() async throws {
        let f = try await SchedulerFixture(warmRunners: [WarmRunnerInfo(vm: "warm", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))])
        await f.scheduler.warmRunner("warm", didEnter: .booting)
        f.demand.setJobs([f.job(1)])
        try await f.advance(.seconds(31))
        #expect(await f.slots.holders().isEmpty)

        await f.scheduler.warmRunner("warm", didEnter: .buildingToolCache)
        try await f.advance(.seconds(31))
        try await f.waitFor("an on-demand VM for the job") { await f.slots.holders().contains(.onDemand("macos-27-od1")) }
        await f.scheduler.shutdown()
    }

    @Test func aDrainCancelsTheBuild() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { _ in
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let f = try await SchedulerFixture(yaml: Self.yaml(image: rig.image), toolCacheBuilds: builds)
        await f.scheduler.tick()
        try await waitUntil("the build") { reached.get }

        await Drain(handles: [], scheduler: f.scheduler, builds: builds).begin(.reload)

        try await waitUntil("the builder slot to be free") { await f.slots.holders().isEmpty }
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(rig.leftovers.isEmpty)
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        await f.scheduler.shutdown()
    }

    private func warmRunner(
        _ rig: CycleRig,
        builds: ToolCacheBuilds,
        config: Config.RunnerConfig? = nil,
        slots: MacOSSlots = MacOSSlots(warmReservations: ["slot"]),
        memory: MemoryBudget? = nil,
        hostDisk: HostDisk? = nil,
        budget: RunBudget? = nil,
        observer: RunnerObserver? = nil
    ) throws -> Runner {
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: rig.diskutil, logger: logger)
        let config = config ?? Config.RunnerConfig(
            name: "slot", vm: rig.base.vm, provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil),
            preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil
        )
        let records = WarmRecords.directory(stateDirectory: try TemporaryFolders.make("state"))
        let leftovers = WarmLeftovers(
            vm: config.name, lock: WarmVMLock(directory: records, vm: config.name), directory: records,
            registrations: WarmRecordRegistrations(own: nil, others: FakeRegistrations(log: EventLog()), apps: []),
            tart: tart, coordinator: nil, slots: nil, runningVMs: RunningVMs(), logger: logger
        )
        return Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(), runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(), vmName: config.name, logLabel: config.name, logLevel: .critical, logSink: nil,
            sshRetryDelays: [0.01], sshWaitInterval: 0.001, macOSSlots: slots, memory: memory, hostDisk: hostDisk,
            guestDetector: GuestOSDetector(tartHome: rig.tartHome), observer: observer, leftovers: leftovers, budget: budget, toolCacheBuilds: builds
        )
    }

    // MARK: Script entries

    private func scriptConfig(_ rig: CycleRig) throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - name: agent
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                  diskSizeGb: 80
                  ssh: { user: admin, password: admin, verify: off }
                  toolCache: { image: \(rig.image), build: true }
                stopAfter: 1
            script:
              - { name: pool, runnerType: agent, run: ./agent.sh }
            """).path)
    }

    // A script entry's VMs are VMs of their runner type, so they get the clone and the guest step, and their loop
    // builds in its slot. The build is no run, so the type's one run is the agent's.
    @Test func aScriptEntrysLoopBuildsInItsSlotAndItsVMGetsTheCloneAndTheBuildCountsNoRun() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let agents = Box(0)
        rig.host.onStart("./agent.sh") { _ in
            agents.update { $0 += 1 }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let config = try scriptConfig(rig)
        let entry = try #require(config.scriptRunners().first)
        let budget = RunBudget(limit: 1)
        let phases = Phases()
        let runner = try warmRunner(rig, builds: builds, config: entry.config, slots: MacOSSlots(warmReservations: ["pool-1"]), budget: budget, observer: phases)

        try await runner.run()

        #expect(agents.get == 1)
        #expect(await budget.finished == 1)
        #expect(phases.all.prefix(2) == [.buildingToolCache, .booting])
        #expect(rig.lines.count("tool cache build: builder VM \(rig.builderVM) from golden in the macOS slot of pool-1") == 1)
        let runArguments = try #require(rig.host.runArguments("pool-1"))
        #expect(runArguments.contains("\(rig.tartHome.path)/vms/pool-1/sand-tool-cache.img:sync=none"))
        #expect(rig.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
    }

    @Test func aScriptEntrysLoopIsGivenTheBuildsAndItsImageIsBuilt() async throws {
        let rig = try CycleRig()
        let config = try scriptConfig(rig)
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: rig.host,
            guestDetector: detector,
            stateDirectory: try TemporaryFolders.make("state"),
            keys: GitHubAppKeys(),
            demandSession: FakeGitHubSession(),
            hostFacts: HostFacts(physicalMb: 24_576),
            hostReading: FakeHostReading(outsideMb: 2_000),
            diskReading: FakeDiskReading(freeBytes: 50_000_000_000),
            toolCacheHTTP: rig.data.http,
            logger: Logger(label: "sand", minimumLevel: .critical)
        )

        #expect(setup.runners.map(\.config.name) == ["pool-1"])
        #expect(setup.runners.first?.toolCacheBuilds != nil)
        #expect(await setup.toolCacheBuilds?.images == [rig.image])
    }

    // MARK: sand destroy

    private func destroy(_ rig: CycleRig, stateDirectory: URL, made: MadeRegistrations = MadeRegistrations()) async throws {
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, toolCache: { image: \(rig.image), build: true } }
                provisioner:
                  type: github
                  config: { appId: 1, organization: ios, privateKeyPath: /dev/null, runnerName: slot }
            """).path)
        try await Destroy.destroy(
            config: config, validationErrors: [], tart: Tart(processRunner: rig.host, logger: Logger(label: "test", minimumLevel: .critical)),
            stateDirectory: stateDirectory,
            registrations: { app in
                made.add(app)
                return FakeRegistrations(log: EventLog())
            },
            logger: Logger(label: "test", minimumLevel: .critical)
        )
    }

    @Test func destroyRemovesWhatAStoppedBuildLeftAndNeverTheImageOrItsFiles() async throws {
        let rig = try CycleRig()
        let stateDirectory = rig.root.deletingLastPathComponent()
        try await rig.built(contentKey: "k")
        try FileManager.default.createDirectory(at: rig.files.downloads, withIntermediateDirectories: true)
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        held.release()
        rig.host.place(rig.builderVM, running: true)
        try Data("half".utf8).write(to: URL(fileURLWithPath: rig.files.newImage("x")))

        try await destroy(rig, stateDirectory: stateDirectory)

        #expect(!rig.host.isListed(rig.builderVM))
        #expect(rig.leftovers.isEmpty)
        #expect(FileManager.default.fileExists(atPath: rig.image))
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
        #expect(FileManager.default.fileExists(atPath: rig.files.downloads.path))
    }

    @Test func destroyLeavesABuildThatRunsAndSaysSo() async throws {
        let rig = try CycleRig()
        let stateDirectory = rig.root.deletingLastPathComponent()
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        defer { held.release() }
        rig.host.place(rig.builderVM, running: true)

        await #expect(throws: DestroyError.toolCacheBuilding(pid: getpid())) {
            try await destroy(rig, stateDirectory: stateDirectory)
        }
        #expect(rig.host.isListed(rig.builderVM))
        #expect(DestroyError.toolCacheBuilding(pid: 7).description == "a tool cache build by pid 7 is running; stop sand first")
    }

    // A warm slot holds its lock before it builds, so destroy keeps that slot's VM and its record, leaves the builder
    // to the build's own lock, and asks GitHub about nothing, so no App key is loaded.
    @Test func destroyKeepsAWarmSlotThatBuildsAndItsBuilderAndLoadsNoKey() async throws {
        let rig = try CycleRig()
        let stateDirectory = rig.root.deletingLastPathComponent()
        let warm = WarmRecords.directory(stateDirectory: stateDirectory)
        let record = try writeWarmRecord(warmRecord(scope: .organization("ios")), in: warm)
        let slot = WarmVMLock(directory: warm, vm: "slot")
        #expect(slot.acquire() == .acquired)
        defer { slot.release() }
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        defer { held.release() }
        rig.host.place("slot", running: true)
        rig.host.place(rig.builderVM, running: true)
        let made = MadeRegistrations()

        await #expect(throws: DestroyError.runLocked(pid: getpid())) {
            try await destroy(rig, stateDirectory: stateDirectory, made: made)
        }
        #expect(rig.host.isRunning("slot"))
        #expect(rig.host.isListed(rig.builderVM))
        #expect(FileManager.default.fileExists(atPath: record.path))
        #expect(made.apps.isEmpty)
    }

    // MARK: The first half

    @Test func anImageAttachedOnThisMacIsNotClonedAndTheVMBootsWithoutIt() throws {
        let rig = try CycleRig()
        try Data("image".utf8).write(to: URL(fileURLWithPath: rig.image))
        let held = HeldLock(rig.image)
        defer { held.release() }
        try FileManager.default.createDirectory(at: rig.tartHome.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome))
        let attached = disk.prepare(vm: "slot", config: rig.base.vm, logger: Logger(label: "host.slot", minimumLevel: .debug, sink: rig.lines.sink))
        #expect(attached == nil)
        #expect(rig.lines.count("VM slot boots without the tool cache: the image \(rig.image) is attached on this Mac (opened in Finder?); eject it") == 1)
    }

    @Test func aMissingImageThatSandBuildsSaysWhetherItIsBeingBuilt() throws {
        let rig = try CycleRig()
        try FileManager.default.createDirectory(at: rig.tartHome.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let status = ToolCacheBuildStatus()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome), building: status)
        let logger = Logger(label: "host.slot", minimumLevel: .debug, sink: rig.lines.sink)
        #expect(disk.prepare(vm: "slot", config: rig.base.vm, logger: logger) == nil)
        #expect(rig.lines.count("VM slot boots without the tool cache: sand has not built the image \(rig.image) yet (sand doctor says why)") == 1)
        status.set(rig.image, building: true)
        #expect(disk.prepare(vm: "slot", config: rig.base.vm, logger: logger) == nil)
        #expect(rig.lines.count("VM slot boots without the tool cache: the image is being built") == 1)
    }
}
