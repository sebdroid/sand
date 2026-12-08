import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandDiskTests {
    private static let linuxLabels = ["self-hosted", "linux"]
    private let gib = DiskLimit.bootAllowanceBytes

    private static func linuxTypes(_ source: String) -> String {
        """
        runnerTypes:
          - name: linux
            vm:
              source: \(source)
              cache: { host: CACHE }
              guest: linux
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            maxRunners: 2
        """
    }

    @Test func aBootTheFloorRefusesClonesNothingAndRecordsNoFailureAndBootsOnceSpaceReturns() async throws {
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes)
        let tartHome = TemporaryFolders.path("disk-tart")
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome)
        let f = try await SchedulerFixture(yaml: Self.linuxTypes("{ type: local, name: golden }") + "\n" + SchedulerFixture.defaultGitHub, hostDisk: disk)
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.settlePolls()
        await f.scheduler.step()
        reading.set(freeBytes: DiskLimit.defaultReserveBytes + 100)
        await f.scheduler.step()

        #expect(f.log.count("tart clone") == 0)
        let waiting = f.lines.lines.filter { $0.contains("job 7001: needs 1.1 GB of disk to boot linux on work (ios), but /System/Volumes/Data has") }
        #expect(waiting.filter { $0.contains("[info]") }.count == 1)
        #expect(f.lines.count("backs off") == 0)
        #expect(f.lines.count("boot delay") == 0)

        reading.set(freeBytes: 100 * gib)
        await f.scheduler.step()
        try await f.waitFor("the boot") { await f.phase("linux-od1") != nil }
        #expect(await disk.view().freeBytes == 100 * gib - gib)
    }

    @Test func thePreparerStartsNoPullWhileTheFloorRefusesItAndPullsOnceItFits() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes + gib / 2)
        let f0 = TemporaryFolders.path("pull-tart")
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: f0)
        let f = try await SchedulerFixture(yaml: Self.linuxTypes("{ type: oci, image: \(image) }") + "\n" + SchedulerFixture.defaultGitHub, hostDisk: disk)
        f.host.cacheOCI([])
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.tick()
        try await f.waitFor("the refusal") { f.lines.count("not pulling \(image) yet: /System/Volumes/Data has 0.5 GB free above host.disk.reserve 5 GB") == 1 }
        #expect(f.log.count("tart pull") == 0)
        try await f.advance(.seconds(31))
        #expect(f.log.count("tart pull") == 0)
        #expect(f.lines.count("not pulling") == 1)
        #expect(f.lines.count("prepare image \(image) failed") == 0)

        reading.set(freeBytes: 100 * gib)
        try await f.advance(.seconds(31))
        try await f.waitFor("the pull") { f.log.count("tart pull") == 1 }
    }

    @Test func aRefreshOnEveryBootThatTheFloorRefusesStartsNoPullAndBootsTheCachedImage() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes + 10 * gib)
        let tartHome = TemporaryFolders.path("refresh-tart")
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome)
        let yaml = Self.linuxTypes("{ type: oci, image: \(image), refresh: always }") + "\n" + SchedulerFixture.defaultGitHub
        let source = Config.VMSource(type: .oci, image: image, name: nil, refresh: "always")
        let f = try await SchedulerFixture(yaml: yaml, hostDisk: disk, imageRefresh: ImageRefreshCoordinator(sources: [source]))
        let cached = tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/ubuntu/latest")
        try FileManager.default.createDirectory(at: cached, withIntermediateDirectories: true)
        reading.setAllocated(30_000_000_000, under: cached.resolvingSymlinksInPath())
        f.host.cacheOCI([image])
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.tick()
        try await f.waitFor("the clone") { f.log.count("tart clone") == 1 }

        #expect(f.log.count("tart pull") == 0)
        #expect(f.lines.count("refresh image \(image) failed: not pulling \(image) yet: a refresh needs 30 GB beside the cached copy") >= 1)
        #expect(f.lines.count("failed during") == 0)
    }

    @Test func anImageGoneFromTartsCacheThatTheFloorLeavesNoRoomToPullFailsNothingAndBootsOncePulled() async throws {
        let image = "ghcr.io/acme/ubuntu:latest"
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: TemporaryFolders.path("gone-tart"))
        let f = try await SchedulerFixture(yaml: Self.linuxTypes("{ type: oci, image: \(image) }") + "\n" + SchedulerFixture.defaultGitHub, hostDisk: disk)
        f.host.cacheOCI([image])
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])
        await f.scheduler.tick()
        try await f.waitFor("the floor") { f.lines.count("job 7001: needs 1.1 GB of disk to boot") >= 1 }

        f.host.cacheOCI([])
        reading.set(freeBytes: DiskLimit.defaultReserveBytes + gib * 3 / 2)
        await f.scheduler.step()
        try await f.waitFor("the refusal") { f.lines.count("not pulling \(image) yet") == 1 }
        try await f.waitFor("the runner to go") { await f.phase("linux-od1") == nil }

        #expect(f.log.count("tart pull") == 0)
        #expect(f.log.count("tart clone") == 0)
        #expect(f.lines.count("failed during") == 0)
        #expect(f.lines.count("backs off") == 0)
        #expect(f.lines.count("boot delay") == 0)

        try await f.advance(.seconds(31))
        try await f.waitFor("the pull and the boot") { f.log.count("tart pull") == 1 && f.log.count("tart clone") == 1 }
        #expect(f.lines.count("not pulling") == 1)
    }

    @Test func aBootTheFloorRefusesAfterThePickerChoseItGivesItsMemoryBack() async throws {
        let reading = FakeDiskReading(freeBytes: 100 * gib)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: TemporaryFolders.path("give-back-tart"))
        let memory = MemoryBudget(budgetMb: 16384, coreBudget: 8, warmReservations: [])
        let f = try await SchedulerFixture(yaml: Self.linuxTypes("{ type: local, name: golden }") + "\n" + SchedulerFixture.defaultGitHub, memory: memory, hostDisk: disk)
        try f.writeMemorySize(vm: "golden", mb: 4096, os: "linux")
        await f.scheduler.step()
        // Free space drops between the pass's reading and the boot's own check.
        f.host.onTart("list") { _ in reading.set(freeBytes: DiskLimit.defaultReserveBytes) }
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.settlePolls()

        #expect(f.log.count("tart clone") == 0)
        #expect(await memory.view().holders.isEmpty)
        #expect(await memory.view().freeMb == 16384)
        #expect(await memory.view().freeCores == 8)
    }

    @Test func anOnDemandBootKeepsItsAllowanceUntilItsRunnerListens() async throws {
        let reading = FakeDiskReading(freeBytes: 100 * gib)
        let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: TemporaryFolders.path("settle-tart"))
        let f = try await SchedulerFixture(yaml: Self.linuxTypes("{ type: local, name: golden }") + "\n" + SchedulerFixture.defaultGitHub, hostDisk: disk)
        f.demand.setJobs([f.job(7001, labels: Self.linuxLabels)])

        await f.scheduler.step()
        try await f.waitForPhase("linux-od1", "starting")
        try await f.settlePolls()
        await f.scheduler.step()
        try await f.settlePolls()
        #expect(await disk.view().freeBytes == 99 * gib)

        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.waitForPhase("linux-od1", "listening")
        try await f.waitFor("the allowance to settle") {
            await f.scheduler.step()
            return await disk.view().freeBytes == 100 * gib
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandCoresTests {
    @Test func withOnlyCoresLimitedASecondBootWaitsForCoresAndMemoryIsNotChecked() async throws {
        let yaml = """
            runnerTypes:
              - name: linux
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  guest: linux
                  hardware: { cpuCores: 4 }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
            """
        let memory = MemoryBudget(budgetMb: nil, coreBudget: 6, warmReservations: [])
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, memory: memory, coreSource: "(host.cores.use 6)")
        f.demand.setJobs([f.job(7001, queuedFor: 60, labels: ["self-hosted", "linux"]), f.job(7002, queuedFor: 30, labels: ["self-hosted", "linux"])])

        await f.scheduler.step()
        try await f.waitFor("the first clone") { f.log.count("tart clone") == 1 }
        await f.scheduler.step()
        try await f.waitFor("job 7002 to wait for cores") { f.lines.count("job 7002: needs 4 cores for linux on work (ios), but 2 of the 6 cores for guests are free (linux-od1 4)") >= 1 }

        #expect(f.lines.count("for guests left") == 0)
        #expect(await memory.view().holders.map(\.cores) == [4])
    }
}

extension OnDemandCoresTests {
    @Test func idleRunnersOfAnotherRouteStopToFreeCoresForAnOlderJob() async throws {
        let yaml = """
            runnerTypes:
              - name: small
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  guest: linux
                  hardware: { cpuCores: 2 }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 2
              - name: big
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  guest: linux
                  hardware: { cpuCores: 4 }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
                maxRunners: 1
            """
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub, memory: MemoryBudget(budgetMb: nil, coreBudget: 4, warmReservations: []))
        f.demand.setJobs([f.job(7001, queuedFor: 90, labels: ["self-hosted", "small"]), f.job(7002, queuedFor: 80, labels: ["self-hosted", "small"])])

        await f.scheduler.step()
        try await f.waitFor("two run.sh sessions") { f.sessions.count == 2 }
        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.sessions.session(2).print("√ Listening for Jobs")
        try await f.waitForPhase("small-od1", "listening")
        try await f.waitForPhase("small-od2", "listening")
        f.demand.setJobs([f.job(7003, queuedFor: 60, labels: ["self-hosted", "big"], route: 1)])
        try await f.advance(.seconds(30))
        #expect(f.lines.count("stop small-od") == 0)

        try await f.advance(.seconds(31))
        try await f.waitFor("both stops") { f.lines.count("stop small-od") == 2 }
        #expect(f.lines.lines.filter { $0.contains("while big on work (ios) waits (oldest job 7003") }.count == 2)
    }
}
