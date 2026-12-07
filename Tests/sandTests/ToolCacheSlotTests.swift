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

/// Sleeps that end only when the test ends them, the oldest first.
private final class HeldSleeps: Sendable {
    private let sleepers = Mutex<[(id: UUID, continuation: CheckedContinuation<Void, Error>)]>([])
    private let started = Mutex(0)

    var entered: Int {
        started.withLock { $0 }
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        started.withLock { $0 += 1 }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.withLock { $0.append((id, continuation)) }
            }
        } onCancel: {
            let sleeper = sleepers.withLock { sleepers in
                sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) }
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func endOldest() {
        sleepers.withLock { $0.isEmpty ? nil : $0.removeFirst() }?.continuation.resume()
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

    // MARK: A warm runner

    // A warm runner's slot stays its own, so a build that is ready waits for a free slot and the runner boots its VM.
    @Test func aWarmRunnerNeverBuildsInItsOwnSlot() async throws {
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
        let runner = try warmRunner(rig, observer: phases)

        try await runner.run()

        #expect(jobs.get == 1)
        #expect(phases.all.first == .booting)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(await rig.phase(builds) == .ready)
        #expect(!FileManager.default.fileExists(atPath: rig.files.lockFile))
        await builds.cancelAll(reason: "the stop")
    }

    // MARK: The on-demand scheduler

    private static func yaml(_ rig: CycleRig, sized: Bool = false) -> String {
        """
        \(rig.hostCaches)
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              toolCaches: [github]
              \(sized ? "hardware: { ramGb: 8, cpuCores: 4 }" : "")
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
        \(SchedulerFixture.defaultGitHub)
        """
    }

    @Test func aBuildStartsInAFreeSlotOnceTheMacHasBeenIdleForTheWindow() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let (reached, gate) = holdAtFinish(rig)
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds)

        try await f.idle(for: .seconds(270))
        #expect(await f.slots.holders().isEmpty)
        try await f.idle(for: .seconds(60))
        try await waitUntil("the build in a free slot") { reached.get }
        #expect(await f.slots.holders().contains(.builder(rig.builderVM)))
        #expect(await f.slots.freeForOnDemand() == 1)

        gate.set(true)
        try await waitUntil("the build to end") { await f.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
        await f.scheduler.shutdown()
    }

    // A parked type's job boots nothing until the park ends, so it leaves the free slot to the build.
    @Test func aJobOfAParkedTypeDoesNotHoldTheBuildBack() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        let (reached, gate) = holdAtFinish(rig)
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds, parking: true)
        let parks = try #require(f.parks)
        for number in 1...3 {
            _ = await parks.failed(.runnerType(named: "macos-27"), vm: "macos-27-od\(number)", error: "boot: the VM got no IP address")
        }
        f.demand.setJobs([f.job(1)])
        try await f.advance(.seconds(31))
        try await f.waitFor("the parked job's line") { f.lines.count("job 1: type macos-27 is parked") == 1 }

        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        try await f.idle()

        try await waitUntil("the build in a free slot") { reached.get }
        #expect(await f.slots.holders() == [.builder(rig.builderVM)])
        gate.set(true)
        try await waitUntil("the build to end") { await f.slots.holders().isEmpty }
        await f.scheduler.shutdown()
    }

    // A job its route cannot boot for while the route is at maxRunners leaves the free slot to the build, and so does
    // the poll its server no longer needs while every route it serves is full.
    @Test func aJobWhoseRouteIsAtItsCapDoesNotHoldTheBuildBack() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        let (reached, gate) = holdAtFinish(rig)
        let yaml = Self.yaml(rig).replacingOccurrences(of: "  - name: macos-27\n", with: "  - name: macos-27\n    maxRunners: 1\n")
        let f = try await SchedulerFixture(yaml: yaml, toolCacheBuilds: builds)
        f.demand.setJobs([f.job(1)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: "macos-27-od1")
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase("macos-27-od1", "busy")
        f.demand.setJobs([f.job(2), f.job(3)])
        f.demand.setBusy([f.registrations.registeredNames[0]])
        try await f.advance(.seconds(31))

        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        try await f.idle(for: .seconds(600))

        try await waitUntil("the build in the free slot") { reached.get }
        #expect(Set(await f.slots.holders()) == [.onDemand("macos-27-od1"), .builder(rig.builderVM)])
        gate.set(true)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    @Test func noBuildStartsWhileWarmRunnersReserveEverySlot() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), warmReservations: ["w1", "w2"], toolCacheBuilds: builds)
        try await f.idle(for: .seconds(900))
        #expect(await f.slots.holders().isEmpty)
        #expect(await rig.phase(builds) == .ready)
        #expect(f.lines.count("[info] sand.tool-cache tool cache build of github waits: no macOS slot is free of VMs and of what warm runners are owed") == 1)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    // The build is never ended for a job: a job boots in the other slot, and one that needs the build's slot waits,
    // with a line at once and every 5 minutes.
    @Test func aJobThatArrivesDuringTheBuildBootsInTheOtherSlotAndOneThatNeedsItsSlotWaitsAndSaysSo() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let (reached, gate) = holdAtFinish(rig)
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds)
        try await f.idle()
        try await waitUntil("the build") { reached.get }

        f.demand.setJobs([f.job(1, queuedFor: 90), f.job(2, queuedFor: 60)])
        try await f.advance(.seconds(31))

        try await f.waitFor("an on-demand VM beside the build") { await f.slots.holders().contains(.onDemand("macos-27-od1")) }
        #expect(await f.slots.holders().contains(.builder(rig.builderVM)))
        let line = "[info] sand.tool-cache a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the tool cache build of github, which sand does not end for a job and cannot suspend now (suspension is not proven on this Mac); it runs at most 90m more"
        #expect(f.lines.count(line) == 1)
        try await f.idle(for: .seconds(240))
        #expect(f.lines.count("waits for the macOS slot of the tool cache build of github") == 1)
        try await f.idle(for: .seconds(60))
        #expect(f.lines.count("waits for the macOS slot of the tool cache build of github") == 2)
        gate.set(true)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    // A failed poll cannot show that no job waits, so the Mac does not count as idle.
    @Test func aPollThatFailsKeepsTheBuildBack() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds)
        f.demand.setSucceeds(false)

        try await f.idle(for: .seconds(900))

        #expect(await f.slots.holders().isEmpty)
        #expect(f.lines.count("[info] sand.tool-cache tool cache build of github waits: the last poll of work is too old to tell that no job waits") == 1)
        f.demand.setSucceeds(true)
        try await f.idle()
        try await f.waitFor("the build once polls succeed again") { await f.slots.holders().contains(.builder(rig.builderVM)) }
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    // A job its route could boot a VM for keeps the Mac from being idle, and so does the VM booted for it while it
    // comes up.
    @Test func aQueuedJobTheSchedulerCouldBootForKeepsTheBuildBack() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds)
        f.demand.setJobs([f.job(1)])

        try await f.idle()

        #expect(await !f.slots.holders().contains(.builder(rig.builderVM)))
        #expect(f.lines.count("[info] sand.tool-cache tool cache build of github waits: a queued job of ios/app (self-hosted, macos-27) could take the place") == 1)
        #expect(f.lines.count("[info] sand.tool-cache tool cache build of github waits: VM macos-27-od1 is coming up") == 1)
        await builds.cancelAll(reason: "the stop")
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
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds)
        try await f.idle()
        try await waitUntil("the build") { reached.get }

        await Drain(handles: [], scheduler: f.scheduler, builds: builds).begin(.reload)

        try await waitUntil("the builder slot to be free") { await f.slots.holders().isEmpty }
        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(rig.leftovers == [URL(fileURLWithPath: record.newImage).lastPathComponent])
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        await f.scheduler.shutdown()
    }

    // MARK: The host limits

    private static let builderMb = MemoryLimit.counted(8192)

    @Test func aBuildInAFreeSlotHoldsItsMemoryCoresAndDiskAllowanceUntilItEndsAndAJobSaysSo() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let (reached, gate) = holdAtFinish(rig)
        let memory = MemoryBudget(budgetMb: 16_000, coreBudget: 8, warmReservations: [])
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: 50_000_000_000), tartHome: rig.tartHome)
        let f = try await SchedulerFixture(yaml: Self.yaml(rig, sized: true), memory: memory, hostDisk: disk, toolCacheBuilds: builds)

        try await f.idle()
        try await waitUntil("the build in a free slot") { reached.get }
        #expect(await memory.view().holders == [.init(name: rig.builderVM, mb: Self.builderMb, kind: .onDemand, cores: 4)])
        #expect(await disk.view().freeBytes == 50_000_000_000 - Int(ToolCacheBuilds.firstImageBytes) - 8_192 * 1_048_576)

        f.demand.setJobs([f.job(1)])
        try await f.advance(.seconds(31))
        try await f.waitFor("the job to wait for the builder's memory") { f.lines.count("(\(rig.builderVM) 8.4 GB, a tool cache build)") > 0 }
        #expect(await !f.slots.holders().contains(.onDemand("macos-27-od1")))

        gate.set(true)
        try await f.waitFor("the job's VM in what the build gave back") { await f.slots.holders() == [.onDemand("macos-27-od1")] }
        #expect(await memory.view().holders.map(\.name) == ["macos-27-od1"])
        #expect(await disk.view().freeBytes == 50_000_000_000 - DiskLimit.bootAllowanceBytes)
        await f.scheduler.shutdown()
    }

    enum Short: String, CaseIterable, Sendable {
        case memory, cores, liveMemory, disk
    }

    @Test(arguments: Short.allCases)
    func noBuildStartsInAFreeSlotWhenTheBuilderDoesNotFitTheHostLimits(short: Short) async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        var memory: MemoryBudget?
        var hostLive: HostLive?
        var free = 50_000_000_000
        switch short {
        case .memory:
            memory = MemoryBudget(budgetMb: Self.builderMb - 1, warmReservations: [])
        case .cores:
            memory = MemoryBudget(budgetMb: nil, coreBudget: 3, warmReservations: [])
        case .liveMemory:
            let limit = MemoryLimit(physicalMb: 22_048, liveCheck: .all)
            memory = MemoryBudget(budgetMb: limit.budgetMb, warmReservations: [])
            hostLive = HostLive(limit: limit, reading: FakeHostReading(outsideMb: 15_000), tartHome: rig.tartHome, logger: Logger(label: "test", minimumLevel: .critical))
        case .disk:
            free = DiskLimit.defaultReserveBytes
        }
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: free), tartHome: rig.tartHome)
        let f = try await SchedulerFixture(yaml: Self.yaml(rig, sized: true), memory: memory, hostLive: hostLive, hostDisk: disk, toolCacheBuilds: builds)

        try await f.idle()
        try await f.idle()
        #expect(await f.slots.holders().isEmpty)
        let why = switch short {
        case .memory: "the builder needs 8.4 GB of memory, and 8.4 GB of the host.memory budget is free"
        case .cores: "the builder needs 4 cores, and 3 of the cores host.cores leaves for guests are free"
        case .liveMemory: "the builder needs 8.4 GB of memory, and what is in use outside sand's guests leaves"
        case .disk: "5.0 GB free on /System/Volumes/Data, and it needs 38.6 GB"
        }
        #expect(f.lines.count("[info] sand.tool-cache tool cache build of github waits: \(why)") == 1)
        #expect(await memory?.view().holders.isEmpty ?? true)
        #expect(await disk.view().freeBytes == free)
        #expect(await rig.phase(builds) == .ready)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    private func warmRunner(
        _ rig: CycleRig,
        config: Config.RunnerConfig? = nil,
        slots: MacOSSlots = MacOSSlots(warmReservations: ["slot"]),
        memory: MemoryBudget? = nil,
        hostDisk: HostDisk? = nil,
        budget: RunBudget? = nil,
        observer: RunnerObserver? = nil,
        drain: WarmDrainHandle? = nil,
        parking: WarmParking? = nil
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
            guestDetector: GuestOSDetector(tartHome: rig.tartHome), observer: observer, drain: drain, leftovers: leftovers, budget: budget,
            parking: parking
        )
    }

    // Another loop or the scheduler can park the unit while this loop waits out its backoff. The loop takes its holds
    // again after the backoff, then gives back the slot, the memory, the cores and the disk allowance while it sits out.
    @Test func aWarmRunnerWhoseUnitParksDuringItsBackoffHoldsNothingWhileItSitsOut() async throws {
        let rig = try CycleRig()
        rig.host.onStart("./job.sh") { _ in
            ProcessHandle(waitAsync: { throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "agent failed", command: ["ssh"]) }, terminate: {})
        }
        let unit = ParkUnit.runner("slot")
        let parks = TypeParks(rules: [unit: .standard], file: nil, logger: Logger(label: "sand.park", minimumLevel: .critical))
        let backoff = HeldSleeps()
        let drain = WarmDrainHandle(
            label: "slot", control: RunnerControl(), registrations: nil, registrationScope: nil, clock: .system,
            sleep: { try await backoff.sleep($0) }, logger: Logger(label: "test", minimumLevel: .critical)
        )
        let slots = MacOSSlots(warmReservations: ["slot"])
        let memory = MemoryBudget(budgetMb: 20_000, coreBudget: 8, warmReservations: [("slot", Self.builderMb)], warmCores: ["slot": 4])
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: 50_000_000_000), tartHome: rig.tartHome)
        let base = rig.base
        let config = Config.RunnerConfig(
            name: "slot",
            vm: Config.VM(
                source: base.vm.source, hardware: Config.Hardware(ramGb: 8, cpuCores: 4, display: nil, audio: nil), mounts: base.vm.mounts,
                cache: base.vm.cache, run: base.vm.run, diskSizeGb: base.vm.diskSizeGb, ssh: base.vm.ssh, guest: base.vm.guest
            ),
            provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil),
            preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )
        let runner = try warmRunner(
            rig, config: config, slots: slots, memory: memory, hostDisk: disk, drain: drain,
            parking: WarmParking(parks: parks, unit: unit)
        )

        let run = Task { try await runner.run() }
        try await waitUntil("the loop in its backoff") { backoff.entered == 1 }
        #expect(await slots.heldNames() == ["slot"])
        #expect(await memory.view().holders.map { "\($0.name) \($0.mb) \($0.cores)" } == ["slot \(Self.builderMb) 4"])
        _ = await parks.failed(unit, vm: "slot", error: "script: exit 1: agent failed")
        #expect(await parks.failed(unit, vm: "slot", error: "script: exit 1: agent failed")?.failures == 3)
        backoff.endOldest()
        try await waitUntil("the loop to sit out the park") { await parks.waiting(for: unit) == 1 }

        #expect(rig.host.callCount("tart clone") == 1)
        #expect(await slots.heldNames().isEmpty)
        #expect(await memory.view().holders.isEmpty)
        #expect(await disk.view().freeBytes == 50_000_000_000)
        run.cancel()
        _ = try? await run.value
    }

    // MARK: Script entries

    private func scriptConfig(_ rig: CycleRig) throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runnerTypes:
              - name: agent
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                  diskSizeGb: 80
                  ssh: { user: admin, password: admin, verify: off }
                  toolCaches: [github]
                stopAfter: 1
            script:
              - { name: pool, runnerType: agent, run: ./agent.sh }
            """).path)
    }

    // A script entry's loop is a warm runner of its type, so it builds nothing in its slot. A config of warm runners
    // only builds in the slot they are not owed, through a placer of its own that watches their phases.
    @Test func aScriptEntrysLoopBuildsNothingInItsSlot() async throws {
        let rig = try CycleRig()
        let agents = Box(0)
        rig.host.onStart("./agent.sh") { _ in
            agents.update { $0 += 1 }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let config = try scriptConfig(rig)
        let entry = try #require(config.scriptRunners().first)
        let budget = RunBudget(limit: 1)
        let phases = Phases()
        let runner = try warmRunner(rig, config: entry.config, slots: MacOSSlots(warmReservations: ["pool-1"]), budget: budget, observer: phases)

        try await runner.run()

        #expect(agents.get == 1)
        #expect(await budget.finished == 1)
        #expect(phases.all.first == .booting)
        #expect(!rig.host.isListed(rig.builderVM))
    }

    @Test func aConfigOfWarmRunnersOnlyBuildsThroughAPlacerOfItsOwn() async throws {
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
        #expect(setup.toolCacheBuilds != nil)
        #expect(setup.toolCachePlacer != nil)
        #expect(setup.scheduler == nil)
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

    // A running sand holds its warm slot's lock and the build's own lock, so destroy keeps that slot's VM and its
    // record, leaves the builder to the build's lock, and asks GitHub about nothing, so no App key is loaded.
    @Test func destroyKeepsAWarmSlotAndARunningBuilderAndLoadsNoKey() async throws {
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
        try Data(count: 2_048).write(to: URL(fileURLWithPath: rig.image))
        let held = HeldLock(rig.image)
        defer { held.release() }
        try FileManager.default.createDirectory(at: rig.tartHome.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome))
        let attached = disk.prepare(vm: "slot", config: rig.base.vm, logger: Logger(label: "host.slot", minimumLevel: .debug, sink: rig.lines.sink))
        #expect(attached.isEmpty)
        #expect(rig.lines.count("VM slot boots without the tool cache github: the image \(rig.image) is attached on this Mac (opened in Finder?); eject it") == 1)
    }

    @Test func aMissingImageThatSandBuildsSaysWhetherItIsBeingBuilt() throws {
        let rig = try CycleRig()
        try FileManager.default.createDirectory(at: rig.tartHome.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let status = ToolCacheBuildStatus()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome), building: status)
        let logger = Logger(label: "host.slot", minimumLevel: .debug, sink: rig.lines.sink)
        #expect(disk.prepare(vm: "slot", config: rig.base.vm, logger: logger).isEmpty)
        #expect(rig.lines.count("[warning] host.slot VM slot boots without the tool cache github: its image for macos-arm64 is not built yet") == 1)
        status.set(rig.image, building: true)
        #expect(disk.prepare(vm: "slot", config: rig.base.vm, logger: logger).isEmpty)
        #expect(rig.lines.count("[warning] host.slot VM slot boots without the tool cache github: its image for macos-arm64 is being built") == 1)
    }
}
