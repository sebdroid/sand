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
        try await f.settlePolls()
        await f.scheduler.step()

        #expect(f.lines.count("job 7002: needs 4 cores for linux on work (ios), but 2 of the 6 cores for guests are free (linux-od1 4)") >= 1)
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
        f.sessions.session(1).print("√ Listening for Jobs")
        f.sessions.session(2).print("√ Listening for Jobs")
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
