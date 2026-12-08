import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandMemoryTests {
    private static let linuxTypes = """
        runnerTypes:
          - name: linux
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              guest: linux
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            maxRunners: 2
        """
    private static let linuxLabels = ["self-hosted", "linux"]

    private func linuxFixture(budgetMb: Int, state: OnDemandState? = nil) async throws -> SchedulerFixture {
        let f = try await SchedulerFixture(
            yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub,
            state: state,
            memory: MemoryBudget(budgetMb: budgetMb, warmReservations: [])
        )
        try f.writeMemorySize(vm: "golden", mb: 4096, os: "linux")
        return f
    }

    @Test func aRoutesSizeComesFromItsSourcesConfigJsonAndItsBootTakesIt() async throws {
        let f = try await SchedulerFixture(memory: MemoryBudget(budgetMb: 16384, warmReservations: []))
        try f.writeMemorySize(vm: "golden", mb: 8192)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("the boot") { await f.phase("macos-27-od1") != nil }

        #expect(f.lines.count("2 of 2 macOS slots free; 7.6 GB of 16 GB for guests left; VM macos-27-od1") == 1)
        #expect(try #require(await f.memory?.view()).holders == [.init(name: "macos-27-od1", mb: 8602, kind: .onDemand)])
    }

    @Test func aJobWaitingForMemoryLogsOnceAtInfoAndBootsWhenAVMEnds() async throws {
        let f = try await linuxFixture(budgetMb: 6144)
        let first = f.job(7001, queuedFor: 60, labels: Self.linuxLabels)
        let second = f.job(7002, queuedFor: 30, labels: Self.linuxLabels)
        f.demand.setJobs([first, second])

        let waiting = "job 7002: needs 4.2 GB for linux on work (ios), but 1.8 GB of the 6 GB for guests is free (linux-od1 4.2 GB)"
        await f.scheduler.step()
        try await f.waitFor("the first boot") { f.sessions.count == 1 }
        await f.scheduler.step()
        await f.scheduler.step()
        try await f.waitFor("a second pass on job 7002") { f.lines.lines.contains { $0.contains("[debug]") && $0.contains(waiting) } }

        #expect(f.lines.lines.filter { $0.contains("[info]") && $0.contains(waiting) }.count == 1)

        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase("linux-od1", "busy")
        f.demand.setJobs([second])
        f.demand.setBusy(Set(f.registrations.registeredNames))
        try await f.advance(.seconds(31))
        #expect(f.sessions.count == 1)

        try await f.sessions.session(1).end(exitCode: 0)

        try await f.waitFor("the second boot") { f.sessions.count == 2 }
        #expect(f.lines.count("boot linux on work (ios) for job 7002") == 1)
    }

    @Test func aForeignLinuxVMHoldsABootBackAndOnceItStopsTheJobBootsWithinATick() async throws {
        let f = try await linuxFixture(budgetMb: 8192)
        try f.writeMemorySize(vm: "dev-vm", mb: 6144, os: "linux")
        f.host.place("dev-vm", running: true)
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.settlePolls()
        await f.scheduler.step()

        #expect(f.log.count("tart clone") == 0)
        #expect(f.lines.count("job 7001: needs 4.2 GB for linux on work (ios), but 1.7 GB of the 8 GB for guests is free (dev-vm 6.3 GB, not started by sand)") == 1)

        f.host.place("dev-vm", running: false)
        try await f.advance(.seconds(5))

        try await f.waitFor("the boot") { await f.phase("linux-od1") != nil }
        #expect(await f.memory?.view().foreignMb == 0)
    }

    @Test func aJobHeldByOutsideUseLogsOnceWhileTheFigureDriftsAndBootsOnceItDrops() async throws {
        let reading = FakeHostReading(outsideMb: 6000)
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let live = HostLive(limit: MemoryLimit(physicalMb: 10240), reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: quiet, lifetime: .zero)
        let f = try await SchedulerFixture(
            yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub,
            memory: MemoryBudget(budgetMb: 8192, warmReservations: []),
            hostLive: live
        )
        try f.writeMemorySize(vm: "golden", mb: 4096, os: "linux")
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        let lines = f.lines
        let busyLines = { @Sendable in
            lines.lines.filter { $0.contains("job 7001: needs 4.2 GB for linux on work (ios), but ") && $0.contains("in use outside sand's guests on this Mac") }
        }

        await f.scheduler.step()
        try await f.waitFor("job 7001 to wait") { busyLines().contains { $0.contains("but 5.9 GB is in use outside") } }
        reading.set(outsideMb: 6100)
        await f.scheduler.step()
        try await f.waitFor("a pass that reads the drifted figure") { busyLines().contains { $0.contains("but 6 GB is in use outside") } }

        let busy = busyLines()
        #expect(busy.filter { $0.contains("[info]") }.count == 1)
        #expect(busy.first { $0.contains("[info]") }?.hasSuffix("job 7001: needs 4.2 GB for linux on work (ios), but 5.9 GB is in use outside sand's guests on this Mac, which leaves 2.1 GB for guests now with host.memory.reserve 2 GB on top; it waits until that drops") == true)
        #expect(busy.contains { $0.contains("[debug]") && $0.contains("but 6 GB is in use outside") })
        #expect(f.log.count("tart clone") == 0)

        reading.set(outsideMb: 1024)
        await f.scheduler.step()
        try await f.waitFor("the boot") { await f.phase("linux-od1") != nil }
    }

    @Test func aJobHeldByVMsThatEndWhileTheOutsideFigureDriftsLogsOnceAtInfo() async throws {
        let reading = FakeHostReading(outsideMb: 1000)
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let live = HostLive(limit: MemoryLimit(physicalMb: 10240), reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: quiet, lifetime: .zero)
        let f = try await SchedulerFixture(
            yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub,
            memory: MemoryBudget(budgetMb: 8192, warmReservations: []),
            hostLive: live
        )
        try f.writeMemorySize(vm: "golden", mb: 4096, os: "linux")
        f.demand.setJobs([f.job(7001, queuedFor: 60, labels: Self.linuxLabels), f.job(7002, queuedFor: 30, labels: Self.linuxLabels)])

        let lines = f.lines
        let waiting = { @Sendable in
            lines.lines.filter { $0.contains("job 7002: needs 4.2 GB for linux on work (ios), but ") && $0.contains("in use outside sand's guests; linux-od1 4.2 GB)") }
        }

        await f.scheduler.step()
        await f.scheduler.step()
        try await f.waitFor("job 7002 to wait beside linux-od1") { waiting().contains { $0.contains("but 2.8 GB of the 7 GB for guests now is free") } }
        reading.set(outsideMb: 1300)
        await f.scheduler.step()
        try await f.waitFor("a pass that reads the drifted figure") { waiting().contains { $0.contains("but 2.5 GB of the 6.7 GB for guests now is free") } }

        #expect(waiting().filter { $0.contains("[info]") }.count == 1)
        #expect(waiting().contains { $0.contains("[debug]") && $0.contains("but 2.5 GB of the 6.7 GB for guests now is free") })
        #expect(f.lines.count("in use outside sand's guests on this Mac") == 0)
    }

    @Test func aForeignVMWithoutAReadableSizeCountsAsZeroWithOneWarning() async throws {
        let f = try await linuxFixture(budgetMb: 8192)
        f.host.place("dev-vm", running: true)
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.waitFor("the boot") { await f.phase("linux-od1") != nil }
        try await f.advance(.seconds(5))

        #expect(f.lines.count("cannot read the memory size of dev-vm, which sand did not start; it is counted as 0") == 1)
    }

    @Test func aFailedMemoryTakeGivesTheMacOSSlotBack() async throws {
        let f = try await SchedulerFixture(memory: MemoryBudget(budgetMb: 12288, warmReservations: []))
        try f.writeMemorySize(vm: "golden", mb: 8192)
        try f.writeMemorySize(vm: "by-hand", mb: 6144)
        f.host.place("by-hand", running: true)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.settlePolls()

        #expect(f.log.count("tart clone") == 0)
        #expect(await f.slots.holders() == [.foreign("by-hand")])
        #expect(await f.memory?.view().holders == [.init(name: "by-hand", mb: 6452, kind: .foreign)])
    }

    @Test func idleLinuxRunnersOfAnotherRouteStopToFreeMemoryForAnOlderMacOSJob() async throws {
        let yaml = """
            runnerTypes:
              - name: linux
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  guest: linux
                  hardware: { ramGb: 4 }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
              - name: macos-27
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            """
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, memory: MemoryBudget(budgetMb: 8602, warmReservations: []))
        try f.writeMemorySize(vm: "golden", mb: 8192)
        f.demand.setJobs([f.job(7001, queuedFor: 90, labels: Self.linuxLabels), f.job(7002, queuedFor: 80, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.waitFor("two run.sh sessions") { f.sessions.count == 2 }
        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.sessions.session(2).print("√ Listening for Jobs")
        try await f.waitForPhase("linux-od1", "listening")
        try await f.waitForPhase("linux-od2", "listening")
        f.demand.setJobs([f.job(7003, queuedFor: 60, route: 1)])
        try await f.advance(.seconds(30))
        #expect(f.lines.count("stop linux-od") == 0)

        try await f.advance(.seconds(31))
        try await f.waitFor("both stops") { f.lines.count("stop linux-od") == 2 }
        #expect(f.lines.count("boot macos-27") == 0)
        try await f.waitForVetoWindow("linux-od1")
        try await f.waitForVetoWindow("linux-od2")
        try await f.advance(.seconds(11))
        try await f.waitFor("the macOS boot") { f.lines.count("boot macos-27 on work (ios) for job 7003") == 1 }

        let stops = f.lines.lines.filter { $0.contains("stop linux-od") && $0.contains(": idle 1m 1s while macos-27 on work (ios) waits (oldest job 7003, 2m 1s)") }
        #expect(stops.count == 2)
        #expect(stops.contains { $0.contains("stop linux-od1:") } && stops.contains { $0.contains("stop linux-od2:") })
    }

    @Test func anImageThatLeftTartsCacheAfterItWasReadyIsPulledAgain() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let yaml = """
            runnerTypes:
              - name: linux
                vm:
                  source: { type: oci, image: \(image) }
                  cache: { host: CACHE }
                  guest: linux
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
            """
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, memory: MemoryBudget(budgetMb: 16384, warmReservations: []))
        let config = f.tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/ubuntu/latest/config.json")
        f.host.cacheOCI([])
        f.host.onTart("pull") { _ in
            try? FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(#"{"os":"linux","memorySize":4294967296}"#.utf8).writeUnsynced(to: config)
        }
        let first = f.job(7001, queuedFor: 60, labels: Self.linuxLabels)
        let second = f.job(7002, queuedFor: 30, labels: Self.linuxLabels)
        f.demand.setJobs([first])

        await f.scheduler.tick()
        try await f.listen(session: 1, vm: "linux-od1")
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase("linux-od1", "busy")
        try FileManager.default.removeItem(at: config)
        f.host.cacheOCI([])
        f.demand.setJobs([second])
        f.demand.setBusy(Set(f.registrations.registeredNames))

        try await f.advance(.seconds(31))
        try await f.waitFor("the image to be forgotten") { f.lines.count("is no longer in Tart's cache") == 1 }
        try await f.advance(.seconds(5))
        try await f.waitFor("the second pull") { f.log.count("tart pull") == 2 }
        try await f.advance(.seconds(5))
        try await f.waitFor("the second boot") { f.sessions.count == 2 }

        #expect(f.lines.count("image \(image) is no longer in Tart's cache; pulling it again") == 1)
        #expect(f.lines.count("cannot read the memory size") == 0)
    }

    // A route's OS label waits for its image's pull, so an image that leaves Tart's cache goes back to the preparer
    // without a memory limit too, and the demand clients see it wait until it is back.
    @Test func withoutAMemoryLimitAnImageThatLeftTartsCacheIsPulledAgainAndWaitsForItsPull() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let yaml = """
            runnerTypes:
              - name: linux
                vm:
                  source: { type: oci, image: \(image) }
                  cache: { host: CACHE }
                  guest: linux
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
            """
        let ready = ReadyImages()
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, readyImages: ready)
        let vm = try #require(f.config.resolvedRunnerTypes[0].vm)
        let detector = GuestOSDetector(tartHome: f.tartHome)
        let config = f.tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/ubuntu/latest/config.json")
        f.host.cacheOCI([])
        f.host.onTart("pull") { _ in
            try? FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(#"{"os":"linux"}"#.utf8).writeUnsynced(to: config)
        }
        f.demand.setJobs([f.job(7001, queuedFor: 60, labels: Self.linuxLabels)])
        #expect(ready.notPulled(vm, detector: detector))

        await f.scheduler.tick()
        try await f.listen(session: 1, vm: "linux-od1")
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase("linux-od1", "busy")
        #expect(!ready.notPulled(vm, detector: detector))
        try FileManager.default.removeItem(at: config)
        f.host.cacheOCI([])
        #expect(ready.notPulled(vm, detector: detector))
        f.demand.setJobs([f.job(7002, queuedFor: 30, labels: Self.linuxLabels)])
        f.demand.setBusy(Set(f.registrations.registeredNames))

        try await f.advance(.seconds(31))
        try await f.waitFor("the image to be forgotten") { f.lines.count("is no longer in Tart's cache") == 1 }
        try await f.advance(.seconds(5))
        try await f.waitFor("the second pull") { f.log.count("tart pull") == 2 }
        try await f.waitFor("the image to be ready again") { !ready.notPulled(vm, detector: detector) }
        #expect(f.lines.count("image \(image) is no longer in Tart's cache; pulling it again") == 1)
    }

    // An image Tart lists, or that sand pulled, whose config.json is not where sand looks for it, never waits for a
    // pull: its routes keep the OS label a guest sand cannot tell gets.
    @Test func anImageThatIsReadyWithoutTartsConfigurationWhereSandLooksDoesNotWaitForAPull() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let yaml = """
            runnerTypes:
              - name: linux
                vm:
                  source: { type: oci, image: \(image) }
                  cache: { host: CACHE }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
            """
        let ready = ReadyImages()
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, readyImages: ready)
        let vm = try #require(f.config.resolvedRunnerTypes[0].vm)
        let detector = GuestOSDetector(tartHome: f.tartHome)
        f.host.cacheOCI([image])
        f.demand.setJobs([f.job(7001, queuedFor: 60, labels: ["self-hosted", "macOS"])])

        await f.scheduler.tick()
        try await f.waitFor("the image to be ready") { !ready.notPulled(vm, detector: detector) }
        try await f.advance(.seconds(5))
        try await f.advance(.seconds(5))

        #expect(f.lines.count("is no longer in Tart's cache") == 0)
        #expect(detector.notPulled(vm))
        #expect(!ready.notPulled(vm, detector: detector))
        let route = try #require(DemandRoute.routes(config: f.config, entries: [0], guest: detector.guest(for:), notPulled: { ready.notPulled($0, detector: detector) }).first)
        #expect(route.labels.contains("macOS"))
        #expect(f.log.count("tart pull") == 0)
    }

    @Test func aRecordCountedAtStartWhoseVMIsGoneByTheCleanupGivesItsMemoryAndSlotBack() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [])
        await memory.addKept("macos-27-od1", mb: 8192)
        let f = try await SchedulerFixture(
            state: OnDemandState(pid: 1, runners: [SchedulerFixture.record("macos-27-od1", phase: "vmGone")]),
            memory: memory
        )
        await f.slots.addKept("macos-27-od1")

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the cleanup") { await f.phase("macos-27-od1") != nil || (try? f.recorded("macos-27-od1")) == nil }
        try await f.waitFor("the memory to come back") { await memory.view().holders.isEmpty }

        #expect(await f.slots.holders().isEmpty)
        work.cancel()
        await work.value
    }

    @Test func aKeptRecordCountedAtStartKeepsItsCoresForTheStopRules() async throws {
        let memory = MemoryBudget(budgetMb: 65536, coreBudget: 8, warmReservations: [])
        await memory.addKept("macos-27-od1", mb: 8602, cores: 6)
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record("macos-27-od1")]), memory: memory)
        try await f.runVM("macos-27-od1")
        f.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the kept record") { (try? f.recorded("macos-27-od1"))?.phase == "kept" }

        #expect(await f.scheduler.runnerCores["macos-27-od1"] == 6)
        #expect(await memory.view().holders.map(\.cores) == [6])
        work.cancel()
        await work.value
    }

    @Test func aKeptRecordCountsAtItsOwnSizeAfterARestartWhateverItsRouteGivesNow() async throws {
        let f = try await SchedulerFixture(
            state: OnDemandState(pid: 1, runners: [SchedulerFixture.record("macos-27-od1")]),
            memory: MemoryBudget(budgetMb: 16384, warmReservations: [])
        )
        try await f.runVM("macos-27-od1")
        try f.writeMemorySize(vm: "golden", mb: 8192)
        try f.writeMemorySize(vm: "macos-27-od1", mb: 12288)
        f.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))
        f.demand.setJobs([f.job(7001)])

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the kept record") { (try? f.recorded("macos-27-od1"))?.phase == "kept" }
        await f.scheduler.step()
        try await f.settlePolls()

        let keptHolders = await f.memory?.view().holders
        #expect(keptHolders == [.init(name: "macos-27-od1", mb: 12903, kind: .kept)])
        let waiting = "job 7001: needs 8.4 GB for macos-27 on work (ios), but 3.4 GB of the 16 GB for guests is free (macos-27-od1 12.6 GB, from before the restart)"
        #expect(f.lines.lines.filter { $0.contains("[info]") && $0.contains(waiting) }.count == 1)
        work.cancel()
        await work.value
    }
}
