import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct HostReportTests {
    private let tartHome = TemporaryFolders.path("tart")

    private var detector: GuestOSDetector {
        GuestOSDetector(tartHome: tartHome)
    }

    private func config(_ host: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            \(host)
            runnerTypes:
              - name: macos-26
                vm: { source: { type: local, name: golden }, guest: macos, hardware: { ramGb: 8, cpuCores: 4 } }
              - name: ubuntu
                vm: { source: { type: local, name: golden }, guest: linux, hardware: { ramGb: 4, cpuCores: 4 } }
                maxRunners: 5
              - name: ubuntu-big
                vm: { source: { type: local, name: golden }, guest: linux, hardware: { ramGb: 4, cpuCores: 8 } }
                maxRunners: 1
            github:
              - name: work
                appId: 1
                privateKeyPath: /dev/null
                organizations: [ios]
                overrides:
                  - { runnerType: macos-26, organizations: [ios], warm: 2, maxRunners: 2 }
            """).path)
    }

    @Test func withoutACoreLimitNothingIsWarnedAndDoctorSaysSo() throws {
        let plan = CorePlan(config: try config(""), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8))

        #expect(plan.issues.isEmpty)
        #expect(plan.warmCores == 8)
        #expect(plan.doctorLines.first?.contains("; no limit, since host.cores sets none; warm VMs are given 8") == true)
    }

    @Test func aCoreLimitWarnsAboutWarmVMsAndTypesThatDoNotFit() throws {
        let plan = CorePlan(config: try config("host: { cores: { reserve: 2 } }"), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8))

        #expect(plan.issues.map(\.message) == [
            "warm VMs are given 8 cores, more than the 6 cores for guests on this Mac (8 on this Mac less host.cores.reserve 2); macos-26-warm2 waits.",
            "type ubuntu-big gives its guest 8 cores, more than the 6 cores for guests on this Mac; its jobs stay queued.",
        ])
        #expect(plan.doctorLines.first?.contains("; 6 for guests (8 on this Mac less host.cores.reserve 2); warm VMs are given 8, 0 left for on-demand VMs") == true)
        #expect(CorePlan(config: try config("host: { cores: { use: 12 } }"), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8)).issues.map(\.message).contains("host.cores.use 12 is more than this Mac's 8 cores less host.cores.reserve 0, so it has no effect."))
    }

    @Test func aWarmVMThatAloneHasMoreCoresThanTheBudgetIsSaidNeverToBoot() throws {
        let plan = CorePlan(config: try config("host: { cores: { use: 3 } }"), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8))

        #expect(plan.issues.first?.message == "warm VMs are given 8 cores, more than the 3 cores for guests on this Mac (host.cores.use 3); macos-26-warm1, macos-26-warm2 never boot, since alone each needs more.")
    }

    @Test func validateTakesTheCoresOfAnotherMac() throws {
        let path = try writeTempFile(contents: """
            host: { cores: { use: 100% } }
            runnerTypes:
              - name: big
                vm: { source: { type: oci, image: ghcr.io/acme/ubuntu:latest }, guest: linux, hardware: { ramGb: 4, cpuCores: 8 } }
                maxRunners: 1
            github:
              - { name: work, appId: 1, privateKeyPath: /dev/null, organizations: [ios] }
            """).path
        let config = try Config.load(path: path)
        let command = try Validate.parse(["--host-cores", "4"])

        #expect(command.hostCores == 4)
        #expect(command.issues(config, path: path, detector: detector, reading: FakeHostReading(outsideMb: 0), diskReading: FakeDiskReading(freeBytes: 1 << 40)).map(\.message).contains("type big gives its guest 8 cores, more than the 4 cores for guests on this Mac; its jobs stay queued."))
        #expect(throws: (any Error).self) { try Validate.parse(["--host-cores", "0"]) }
    }

    @Test func cachedImagesOverTheDiskBudgetAreAWarningOnThisMac() throws {
        let reading = FakeDiskReading(freeBytes: 1 << 40, totalBytes: 100_000_000_000)
        reading.setAllocated(36_000_000_000, under: tartHome.appendingPathComponent("cache/OCIs/a"))

        #expect(ConfigValidator.diskIssues(try config("host: { disk: { use: 30GB } }"), detector: detector, reading: reading).map(\.message) == ["cached images and caches on this Mac already take 36 GB, more than host.disk.use 30 GB; sand boots nothing until they shrink."])
        #expect(ConfigValidator.diskIssues(try config("host: { disk: { use: 30% } }"), detector: detector, reading: reading).map(\.message) == ["cached images and caches on this Mac already take 36 GB, more than host.disk.use 30 GB; sand boots nothing until they shrink."])
        #expect(ConfigValidator.diskIssues(try config("host: { disk: { use: 50GB } }"), detector: detector, reading: reading).isEmpty)
        #expect(ConfigValidator.diskIssues(try config(""), detector: detector, reading: reading).isEmpty)
    }

    @Test func doctorShowsMemoryCoresAndDiskFromOneRun() async throws {
        let reading = FakeDiskReading(freeBytes: 231_000_000_000)
        reading.setAllocated(35_000_000_000, under: tartHome.appendingPathComponent("cache/OCIs/a"))
        let lines = await Doctor.hostLines(try config(""), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8), reading: FakeHostReading(outsideMb: 2560), diskReading: reading)

        #expect(lines.first == "- memory: 24 GB on this Mac; guests get 19.5 GB now (24 GB less 2.5 GB in use outside sand's guests less host.memory.reserve 2 GB); each VM counts at 1.05 times what it is given")
        #expect(lines.contains("  warm VMs: 16.8 GB; 2.7 GB left for on-demand VMs, 0 ubuntu at a time, 0 ubuntu-big at a time"))
        #expect(lines.contains { $0.hasPrefix("- cores: 8 on this Mac") })
        #expect(lines.last == "- disk: host.disk.reserve 5 GB stays free on /System/Volumes/Data (231 GB free now); no budget; cached images take 35 GB and caches 0 GB")

        let unlimited = await Doctor.hostLines(try config("host: { memory: unlimited, disk: unlimited }"), detector: detector, host: HostFacts(physicalMb: 24576, cores: 8), reading: FakeHostReading(outsideMb: 2560), diskReading: reading)
        #expect(unlimited.first == "- memory: host.memory is unlimited, so sand does not add up the memory of its VMs")
        #expect(unlimited.last == "- disk: host.disk is unlimited, so sand does not check free space before it boots or pulls")
    }
}
