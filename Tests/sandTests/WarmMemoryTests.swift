import Foundation
import Synchronization
import Testing
@testable import sand

private let quiet = Logger(label: "test", minimumLevel: .critical)

/// A provisioner command that ends with exit 0 once the test opens it.
private final class Gate: Sendable {
    private let opened = Mutex(false)

    func open() {
        opened.withLock { $0 = true }
    }

    func handle() -> ProcessHandle {
        ProcessHandle(
            waitAsync: { [self] in
                while !opened.withLock({ $0 }) {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                return succeeded()
            },
            terminate: {}
        )
    }
}

private func holders(_ memory: MemoryBudget) async -> [String] {
    await memory.view().holders.map { "\($0.name) \($0.mb) \($0.kind)" }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmMemoryTests {
    private let lines: LogLines
    private let tartHome = TemporaryFolders.path("tart")

    init() throws {
        lines = try LogLines()
    }

    private func runner(
        _ host: FakeVMHost,
        memory: MemoryBudget?,
        ramGb: Int? = nil,
        source: Config.VMSource = .init(type: .local, image: nil, name: "golden"),
        stopAfter: Int? = 1,
        guest: String = "linux",
        slots: MacOSSlots? = nil,
        log: Bool = false
    ) -> Runner {
        let tart = Tart(processRunner: host, logger: quiet)
        let vm = Config.VM(
            source: source,
            hardware: ramGb.map { Config.Hardware(ramGb: $0, cpuCores: nil, display: nil, audio: nil) },
            mounts: [],
            run: .default,
            diskSizeGb: nil,
            ssh: .standard,
            guest: guest
        )
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run-\(host.vmName)"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: nil
        )
        return Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: log ? .info : .critical,
            logSink: log ? lines.sink : nil,
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            memory: memory,
            guestDetector: GuestOSDetector(tartHome: tartHome)
        )
    }

    @Test func aWarmLinuxEntryWaitsForMemoryWithOneLineAndBootsOnceAnotherReleases() async throws {
        let memory = MemoryBudget(budgetMb: 8192, warmReservations: [("a", 6452), ("b", 4301)])
        let log = EventLog()
        let gate = Gate()
        let first = FakeVMHost(vmName: "a", log: log)
        first.onStart("run-a") { _ in gate.handle() }
        let second = FakeVMHost(vmName: "b", log: log)
        let ended = EventLog()
        let a = Task { [runner = runner(first, memory: memory, ramGb: 6)] in
            defer { ended.append("a") }
            try await runner.run()
        }
        try await waitUntil("a to hold its memory") { await holders(memory).first == "a 6452 warm" }
        let b = Task { [runner = runner(second, memory: memory, ramGb: 4, log: true)] in
            defer { ended.append("b") }
            try await runner.run()
        }
        try await waitUntil("b to wait") { lines.count("waiting for memory") == 1 }
        #expect(log.count("tart clone") == 1)

        gate.open()
        // An unstructured task's value does not end with the test's time limit, so the test waits for both to end.
        try await waitUntil("both entries to end") { ended.entries.count == 2 }
        try await a.value
        try await b.value

        #expect(lines.count("waiting for memory: b needs 4.2 GB; 1.7 GB of the 8 GB for guests is free (held by a 6.3 GB)") == 1)
        #expect(lines.count("got memory after") == 1)
        #expect(log.count("tart clone") == 2)
        #expect(await holders(memory) == [])
    }

    @Test func aReplacementVMKeepsItsMemoryAndAFinishedEntryGivesItBack() async throws {
        let memory = MemoryBudget(budgetMb: 4301, warmReservations: [("a", 4301)])
        let host = FakeVMHost(vmName: "a")
        let seen = EventLog()
        host.onTart("clone") { _ in
            let held = await holders(memory)
            let taken = await memory.takeOnDemand("ubuntu-od1", mb: 1024)
            seen.append("\(held) \(taken)")
        }

        try await runner(host, memory: memory, ramGb: 4, stopAfter: 3, log: true).run()

        #expect(seen.entries == Array(repeating: #"["a 4301 warm"] false"#, count: 3))
        #expect(lines.count("waiting for memory") == 0)
        #expect(await holders(memory) == [])
        #expect(await memory.view().freeMb == 4301)
    }

    @Test func anEntryThatFitsRunsTheSameTartCallsAsWithoutTheCheck() async throws {
        func calls(_ memory: MemoryBudget?) async throws -> [String] {
            let log = EventLog()
            try await runner(FakeVMHost(vmName: "a", log: log), memory: memory, ramGb: 4, stopAfter: 2).run()
            return log.entries
        }

        let without = try await calls(nil)
        let with = try await calls(MemoryBudget(budgetMb: 24576, warmReservations: [("a", 4096)]))

        #expect(!without.isEmpty)
        #expect(with == without)
    }

    @Test func anEntryLargerThanTheBudgetBootsNothingUntilAReloadAndHoldsNoMemory() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 32768)])
        let log = EventLog()
        let work = Task { [runner = runner(FakeVMHost(vmName: "a", log: log), memory: memory, ramGb: 32, log: true)] in try await runner.run() }

        try await waitUntil("the parking line") { lines.count("a needs 33.6 GB, more than the 16 GB for guests on this Mac; it boots nothing until the config is reloaded or sand restarts") == 1 }
        try await waitUntil("its reservation to go") { await memory.view().holders.isEmpty }

        #expect(log.count("tart clone") == 0)
        work.cancel()
        _ = await work.result
    }

    @Test func anImageWithoutAReadableSizeBootsNothingAndSaysHowToGiveOne() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", nil)])
        let log = EventLog()
        let source = Config.VMSource(type: .oci, image: image, name: nil)
        let work = Task { [runner = runner(FakeVMHost(vmName: "a", log: log), memory: memory, source: source, log: true)] in try await runner.run() }
        let path = tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/ubuntu/latest/config.json").path

        try await waitUntil("the parking line") {
            lines.count("cannot read the memory size of \(image) from Tart's config.json (\(path)); set vm.hardware.ramGb on a, or host.memory: unlimited; a boots no VM until the config is reloaded or sand restarts") == 1
        }
        try await waitUntil("its unknown size to stop holding on-demand boots") { await memory.view().warmSizeUnknown.isEmpty }

        #expect(log.count("tart clone") == 0)
        work.cancel()
        _ = await work.result
    }

    @Test func aPulledMacOSEntryWaitingForASlotReservesItsSizeAndNoLongerHoldsOnDemandBootsBack() async throws {
        let slots = MacOSSlots(warmReservations: [])
        #expect(await slots.takeOnDemand("macos-od1"))
        #expect(await slots.takeOnDemand("macos-od2"))
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", nil)])
        let host = FakeVMHost(vmName: "a")
        let config = tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/macos/latest/config.json")
        host.onTart("pull") { _ in
            try? FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(#"{"os":"darwin","memorySize":8589934592}"#.utf8).write(to: config)
        }
        let source = Config.VMSource(type: .oci, image: "ghcr.io/acme/macos:latest", name: nil)
        let work = Task { [runner = runner(host, memory: memory, source: source, guest: "macos", slots: slots, log: true)] in try await runner.run() }

        try await waitUntil("the slot wait") { lines.count("waiting for a macOS slot") == 1 }

        #expect(await memory.view().warmSizeUnknown == [])
        #expect(await holders(memory) == ["a 8602 reserved"])
        #expect(await memory.takeOnDemand("ubuntu-od1", mb: 4096))
        #expect(await !memory.takeOnDemand("ubuntu-od2", mb: 8192))
        work.cancel()
        _ = await work.result
    }

    @Test func aMacOSEntryPastTheSlotsReservesNoMemoryUntilItGetsASlot() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quiet)
        _ = try await slots.acquireWarm("b", guest: .macos, logger: quiet)
        let memory = MemoryBudget(budgetMb: 24576, warmReservations: [("a", 8192), ("b", 8192)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        try await memory.acquireWarm("b", mb: 8192, logger: quiet)
        let log = EventLog()
        let ended = EventLog()
        let work = Task { [runner = runner(FakeVMHost(vmName: "c", log: log), memory: memory, ramGb: 8, guest: "macos", slots: slots, log: true)] in
            defer { ended.append("c") }
            try await runner.run()
        }

        try await waitUntil("the slot wait") { lines.count("waiting for a macOS slot") == 1 }
        #expect(await holders(memory) == ["a 8192 warm", "b 8192 warm"])
        #expect(await memory.view().freeMb == 8192)

        await slots.release(.warm("a"))
        await memory.release(.warm("a"))

        try await waitUntil("c to end") { ended.entries.count == 1 }
        try await work.value

        #expect(log.count("tart clone") == 1)
        #expect(lines.count("waiting for memory") == 0)
        #expect(await holders(memory) == ["b 8192 warm"])
    }

    @Test func aWarmEntryWhosePullFailsStopsHoldingOnDemandBootsBackWithOneLine() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", nil)])
        let host = FakeVMHost(vmName: "a")
        host.failTart("pull", times: 1_000, stderr: "manifest unknown")
        let source = Config.VMSource(type: .oci, image: "ghcr.io/acme/ubuntu:nope", name: nil)
        let work = Task { [runner = runner(host, memory: memory, source: source, log: true)] in try await runner.run() }

        try await waitUntil("the line") { lines.count("cannot pull the image of a, so its memory size stays unknown and on-demand VMs no longer wait for it; set vm.hardware.ramGb on a to count it from the start") == 1 }

        #expect(await memory.view().warmSizeUnknown == [])
        work.cancel()
        _ = await work.result
    }

    @Test func onlyTheWarmMacOSEntriesThatGetASlotReserveMemoryAtStart() throws {
        let yaml = """
            runners:
              - name: mac1
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                provisioner: { type: script, config: { run: "true" } }
              - name: mac2
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                provisioner: { type: script, config: { run: "true" } }
              - name: mac3
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                provisioner: { type: script, config: { run: "true" } }
              - name: ubuntu
                vm:
                  source: { type: local, name: golden }
                  guest: linux
                provisioner: { type: script, config: { run: "true" } }
            """
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })

        #expect(plan.warm.map(\.config.name) == ["mac1", "mac2", "mac3", "ubuntu"])
        #expect(plan.memoryReservers(guest: { $0.guestOverride }).map(\.config.name) == ["mac1", "mac2", "ubuntu"])
        #expect(plan.memoryReservers(guest: { _ in nil }).map(\.config.name) == ["mac1", "mac2", "mac3", "ubuntu"])
    }

    @Test func aKeptLeftoverGivesItsMemoryBackOnceItsRecordsAreSettled() async throws {
        let directory = try TemporaryFolders.make("warm")
        let memory = MemoryBudget(budgetMb: 8192, warmReservations: [])
        await memory.addKept("renamed", mb: 4096)
        let leftovers = WarmLeftovers(
            vm: "renamed",
            lock: WarmVMLock(directory: directory, vm: "renamed"),
            directory: directory,
            registrations: WarmRecordRegistrations(own: nil, others: nil, apps: []),
            tart: Tart(processRunner: FakeVMHost(vmName: "renamed"), logger: quiet),
            coordinator: nil,
            slots: nil,
            memory: memory,
            adoptedMemory: .kept("renamed"),
            logger: quiet
        )

        try await leftovers.settle()

        #expect(await holders(memory) == [])
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmLiveMemoryTests {
    private let lines: LogLines
    private let tartHome = TemporaryFolders.path("tart")

    init() throws {
        lines = try LogLines()
    }

    private func runner(_ host: FakeVMHost, memory: MemoryBudget, live: HostLive, stopAfter: Int = 1) -> Runner {
        let tart = Tart(processRunner: host, logger: quiet)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: Config.Hardware(ramGb: 8, cpuCores: nil, display: nil, audio: nil),
            mounts: [],
            run: .default,
            diskSizeGb: nil,
            ssh: .standard,
            guest: "linux"
        )
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run-\(host.vmName)"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: nil
        )
        return Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            memory: memory,
            hostLive: live,
            guestDetector: GuestOSDetector(tartHome: tartHome)
        )
    }

    private func live(_ reading: FakeHostReading, check: LiveCheck = .all) -> HostLive {
        HostLive(limit: MemoryLimit(physicalMb: 24576, liveCheck: check), reading: reading, tartHome: tartHome, logger: quiet, recheck: .milliseconds(20), lifetime: .zero)
    }

    @Test func aWarmBootWaitsWhileOutsideUseLeavesTooLittleAndBootsOnceItDropsWithTheLedgerUnchanged() async throws {
        let reading = FakeHostReading(outsideMb: 16384)
        let memory = MemoryBudget(budgetMb: 22528, warmReservations: [("a", 8602)])
        let log = EventLog()
        let gate = Gate()
        defer { gate.open() }
        let host = FakeVMHost(vmName: "a", log: log)
        host.onStart("run-a") { _ in gate.handle() }
        let work = Task { [runner = runner(host, memory: memory, live: live(reading))] in try await runner.run() }

        try await waitUntil("the wait") { lines.count("waiting before boot") == 1 }
        let reads = reading.readCount
        try await waitUntil("three more readings") { reading.readCount >= reads + 3 }
        let held = await memory.view().holders
        #expect(lines.count("waiting before boot: 16 GB is in use outside sand's guests, which leaves 6 GB for guests with host.memory.reserve 2 GB, and a (8.4 GB) does not fit beside the 0 GB already held") == 1)
        #expect(log.count("tart clone") == 0)

        reading.set(outsideMb: 4096)
        try await waitUntil("the boot") { log.count("tart clone") == 1 }
        #expect(await memory.view().holders == held)
        #expect(lines.count("waiting before boot") == 1)
        #expect(lines.count("memory in use outside sand's guests dropped; a boots after") == 1)
        gate.open()
        _ = try await work.value
    }

    @Test func aReplacementVMWaitsTheSameWay() async throws {
        let reading = FakeHostReading(outsideMb: 0)
        let memory = MemoryBudget(budgetMb: 22528, warmReservations: [("a", 8602)])
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        host.onTart("delete") { _ in reading.set(outsideMb: 16384) }
        let work = Task { [runner = runner(host, memory: memory, live: live(reading), stopAfter: 2)] in try await runner.run() }

        try await waitUntil("the replacement to wait") { lines.count("waiting before boot") == 1 }
        #expect(log.count("tart clone") == 1)

        reading.set(outsideMb: 0)
        try await waitUntil("the replacement") { log.count("tart clone") == 2 }
        _ = try await work.value
    }

    @Test func liveCheckOnDemandLetsAWarmEntryBootWithoutReadingOutsideUse() async throws {
        let reading = FakeHostReading(outsideMb: 20000)
        let memory = MemoryBudget(budgetMb: 22528, warmReservations: [("a", 8602)])
        let log = EventLog()

        try await runner(FakeVMHost(vmName: "a", log: log), memory: memory, live: live(reading, check: .onDemand)).run()

        #expect(log.count("tart clone") == 1)
        #expect(lines.count("waiting before boot") == 0)
    }

    @Test func aWaitingWarmEntryEndsWhenItIsCancelled() async throws {
        let memory = MemoryBudget(budgetMb: 22528, warmReservations: [("a", 8602)])
        let log = EventLog()
        let work = Task { [runner = runner(FakeVMHost(vmName: "a", log: log), memory: memory, live: live(FakeHostReading(outsideMb: 20000)))] in try await runner.run() }

        try await waitUntil("the wait") { lines.count("waiting before boot") == 1 }
        work.cancel()
        _ = await work.result

        #expect(log.count("tart clone") == 0)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmDiskTests {
    private let lines: LogLines
    private let tartHome = TemporaryFolders.path("tart")
    private let gib = DiskLimit.bootAllowanceBytes

    init() throws {
        lines = try LogLines()
    }

    private func runner(_ host: FakeVMHost, disk: HostDisk, source: Config.VMSource = .init(type: .local, image: nil, name: "golden"), stopAfter: Int? = 1) -> Runner {
        let tart = Tart(processRunner: host, logger: quiet, pullGate: disk)
        let vm = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux")
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run-\(host.vmName)"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: nil
        )
        return Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            hostDisk: disk,
            guestDetector: GuestOSDetector(tartHome: tartHome)
        )
    }

    @Test func aWarmEntryWaitsOnTheFloorWithoutCloningAndBootsWhenSpaceReturns() async throws {
        let reading = FakeDiskReading(freeBytes: 4 * gib)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome, recheck: .milliseconds(20))
        let log = EventLog()
        let work = Task { [runner = runner(FakeVMHost(vmName: "a", log: log), disk: disk)] in try await runner.run() }

        try await waitUntil("the wait") { lines.count("waiting for disk: /System/Volumes/Data has 4.3 GB free and host.disk.reserve 5 GB stays free") == 1 }
        let reads = reading.freeReads
        try await waitUntil("three more readings") { reading.freeReads >= reads + 3 }
        #expect(lines.count("waiting for disk") == 1)
        #expect(log.count("tart clone") == 0)

        reading.set(freeBytes: 50 * gib)
        try await waitUntil("the boot") { log.count("tart clone") == 1 }
        _ = try await work.value
        #expect(lines.count("waiting for disk") == 1)
        #expect(await disk.view().freeBytes == 50 * gib)
    }

    @Test func aWarmEntryWhoseFirstPullTheFloorRefusesWaitsAndPullsOnceItFits() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome, recheck: .milliseconds(20))
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        host.cacheOCI([])
        let work = Task { [runner = runner(host, disk: disk, source: .init(type: .oci, image: image, name: nil))] in try await runner.run() }

        try await waitUntil("the refusal") { lines.count("not pulling \(image) yet") == 1 }
        let reads = reading.freeReads
        try await waitUntil("three more readings") { reading.freeReads >= reads + 3 }
        #expect(lines.count("not pulling") == 1)
        #expect(log.count("tart pull") == 0)

        reading.set(freeBytes: 50 * gib)
        try await waitUntil("the pull and the boot") { log.count("tart pull") == 1 && log.count("tart clone") == 1 }
        _ = try await work.value
        #expect(lines.count("not pulling") == 1)
    }

    @Test func aWarmScriptRunnerSettlesItsAllowanceOnceItsScriptStarts() async throws {
        let reading = FakeDiskReading(freeBytes: 50 * gib)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome)
        let host = FakeVMHost(vmName: "a")
        let seen = EventLog()
        // The teardown stops the VM after the script, while the runner still holds what it took.
        host.onTart("stop") { _ in seen.append("free \(await disk.view().freeBytes)") }

        try await runner(host, disk: disk).run()

        #expect(seen.count("free \(50 * gib)") >= 1)
        #expect(seen.count("free \(49 * gib)") == 0)
    }

    @Test func aWarmBootThatFailsGivesItsAllowanceBackBeforeItsRestartBackoff() async throws {
        let reading = FakeDiskReading(freeBytes: 50 * gib)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome)
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        host.failTart("clone", times: 100)
        let work = Task { [runner = runner(host, disk: disk, stopAfter: nil)] in try await runner.run() }
        defer { work.cancel() }

        try await waitUntil("the failed clone") { log.count("tart clone") >= 1 }
        try await waitUntil("the allowance to come back") { await disk.view().freeBytes == 50 * gib }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmCoresTests {
    private let lines: LogLines

    init() throws {
        lines = try LogLines()
    }

    @Test func aWarmEntryOverTheCoreBudgetIsParkedAndClonesNothing() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        let tart = Tart(processRunner: host, logger: quiet)
        let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: Config.Hardware(ramGb: 4, cpuCores: 8, display: nil, audio: nil), mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux")
        let config = Config.RunnerConfig(name: "a", vm: vm, provisioner: .init(type: .script, script: .init(run: "run-a"), github: nil), preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil)
        let runner = Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(),
            vmName: "a",
            logLabel: "a",
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            memory: MemoryBudget(budgetMb: nil, coreBudget: 6, warmReservations: [("a", 0)]),
            guestDetector: GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        )
        let work = Task { try await runner.run() }

        try await waitUntil("the parking line") { lines.count("a needs 8 cores, more than the 6 cores for guests on this Mac; it boots nothing until the config is reloaded or sand restarts") == 1 }
        #expect(log.count("tart clone") == 0)
        work.cancel()
        _ = await work.result
    }
}
