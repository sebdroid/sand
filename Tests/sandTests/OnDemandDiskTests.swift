import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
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
