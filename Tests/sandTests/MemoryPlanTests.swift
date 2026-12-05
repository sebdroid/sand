import ArgumentParser
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct MemoryPlanTests {
    private let tartHome = TemporaryFolders.path("tart")
    private let mac24 = HostMemory(physicalMb: 24576)

    private var detector: GuestOSDetector {
        GuestOSDetector(tartHome: tartHome)
    }

    private func size(_ image: String, mb: Int) throws {
        let path = try #require(GuestOSDetector.ociCachePath(image))
        let url = (path + ["config.json"]).reduce(tartHome.appendingPathComponent("cache/OCIs")) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"memorySize":\#(UInt64(mb) * 1_048_576)}"#.utf8).write(to: url)
    }

    // Two warm macOS guests that keep their image's 8 GB and a Linux type at 4 GB, as a two-macOS pool.
    private func pool(warm: Int = 2, linuxMax: Int = 5, extraTypes: String = "", top: String = "") throws -> Config {
        try size("ghcr.io/acme/macos:latest", mb: 8192)
        let yaml = """
            \(top)
            runnerTypes:
              - name: macos-26
                vm: { source: { type: oci, image: ghcr.io/acme/macos:latest }, guest: macos }
              - name: ubuntu
                vm: { source: { type: oci, image: ghcr.io/acme/ubuntu:latest }, guest: linux, hardware: { ramGb: 4 } }
                maxRunners: \(linuxMax)
            \(extraTypes)
            github:
              - name: work
                appId: 1
                privateKeyPath: /dev/null
                organizations: [ios]
                overrides:
                  - { runnerType: macos-26, organizations: [ios], warm: \(warm), maxRunners: \(warm) }
            """
        return try Config.load(path: writeTempFile(contents: yaml).path)
    }

    private func messages(_ config: Config, host: HostMemory? = nil, only: [String] = []) -> [String] {
        ConfigValidator().validateMemory(config, detector: detector, host: host ?? mac24, only: only).map(\.message)
    }

    @Test func thePoolFitsTheMacWithEightGBLeftForTwoLinuxVMsAndWarnsThatItLeavesTheHostNothing() throws {
        let config = try pool()
        let plan = MemoryPlan(config: config, detector: detector, host: mac24)

        #expect(plan.budgetMb == 24576)
        #expect(plan.warmMb == 16384)
        #expect(plan.mostAtOnce == 16384 + 5 * 4096)
        #expect(plan.startLines.map(\.text) == [
            "memory for guests: 24 GB (24 GB on this Mac less hostMemoryReserveGb 0); warm VMs hold 16 GB, 8 GB left for on-demand VMs",
            "sand can give its guests up to 36 GB at once, which leaves less than 4 GB of this Mac's 24 GB for macOS itself; it stops at 24 GB (hostMemoryReserveGb 0). Set hostMemoryReserveGb: 4 to keep 4 GB back.",
        ])
        #expect(plan.startLines.map(\.level) == [.info, .warning])
        #expect(messages(config) == [plan.headroomWarning])
        #expect(plan.doctorLines == [
            "- memory: 24 GB on this Mac, hostMemoryReserveGb 0, 24 GB for guests",
            "  macos-26: 8 GB (image), 2 warm",
            "  ubuntu: 4 GB (vm.hardware.ramGb), on demand up to 5",
            "  warm VMs: 16 GB; 8 GB left for on-demand VMs, 2 ubuntu at a time",
        ])
    }

    @Test func aReserveOfFourGBKeepsTheHeadroomAndSilencesTheWarning() throws {
        let config = try pool(top: "hostMemoryReserveGb: 4")

        #expect(messages(config).isEmpty)
        #expect(MemoryPlan(config: config, detector: detector, host: mac24).budgetMb == 20480)
    }

    @Test func warmVMsOverTheBudgetSayWhichOnesWaitAndOnDemandTypesThatCannotFitSayWhy() throws {
        try size("ghcr.io/acme/big:latest", mb: 32768)
        let config = try pool(warm: 2, linuxMax: 1, extraTypes: """
              - name: macos-big
                vm: { source: { type: oci, image: ghcr.io/acme/big:latest }, guest: macos }
              - name: macos-12
                vm: { source: { type: oci, image: ghcr.io/acme/macos:latest }, guest: macos, hardware: { ramGb: 12 } }
            """)

        let found = messages(config, host: HostMemory(physicalMb: 16384 + 4096))

        #expect(found.contains("type macos-big gives its guest 32 GB, more than the 20 GB for guests on this Mac; its jobs stay queued."))
        #expect(found.contains("warm VMs hold 16 of the 20 GB for guests on this Mac, so the on-demand runners of macos-12 (12 GB) never boot."))

        let crowded = messages(config, host: HostMemory(physicalMb: 12288))
        #expect(crowded.contains("warm VMs (macos-26-warm1, macos-26-warm2) are given 16 GB, more than the 12 GB for guests on this Mac (12 GB less hostMemoryReserveGb 0); sand run boots them in config order while they fit, and macos-26-warm2 waits for memory."))
        #expect(!crowded.contains { $0.hasPrefix("warm VMs hold") })
    }

    @Test func typesThatNeverFitAreLeftOutOfTheMostAtOnce() throws {
        try size("ghcr.io/acme/big:latest", mb: 32768)
        let config = try pool(linuxMax: 1, extraTypes: """
              - name: macos-big
                vm: { source: { type: oci, image: ghcr.io/acme/big:latest }, guest: macos }
            """)

        #expect(MemoryPlan(config: config, detector: detector, host: mac24).mostAtOnce == 16384 + 4096)
    }

    @Test func warmMacOSVMsPastTheTwoSlotsAreNotCounted() throws {
        let config = try pool(warm: 3)
        let plan = MemoryPlan(config: config, detector: detector, host: mac24)

        #expect(plan.warmMb == 16384)
        #expect(!messages(config).contains { $0.contains("never boot") || $0.contains("are given") })
        #expect(plan.doctorLines.last == "  warm VMs: 16 GB; 8 GB left for on-demand VMs, 2 ubuntu at a time")
    }

    @Test func aNegativeReserveIsOnlyAnErrorAndAddsNoMemoryWarnings() throws {
        let config = try pool(top: "hostMemoryReserveGb: -1")

        #expect(messages(config).isEmpty)
        #expect(ConfigValidator().validate(config).map(\.message).contains("hostMemoryReserveGb must be 0 or more."))
    }

    @Test func aSizeKnownOnlyAfterThePullSaysHowToCountItFromTheStart() throws {
        let config = try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - name: ubuntu
                vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
                maxRunners: 2
            github:
              - { name: work, appId: 1, privateKeyPath: /dev/null, organizations: [ios] }
            """).path)

        #expect(messages(config) == ["the memory size of type ubuntu is known only once ghcr.io/cirruslabs/ubuntu:latest is pulled; set vm.hardware.ramGb to count it from the start."])
        #expect(MemoryPlan(config: config, detector: detector, host: mac24).doctorLines.contains("  ubuntu: size known once ghcr.io/cirruslabs/ubuntu:latest is pulled"))
    }

    @Test func onlyNarrowsTheSums() throws {
        let config = try pool()

        #expect(MemoryPlan(config: config, detector: detector, host: mac24, only: ["ubuntu"]).mostAtOnce == 5 * 4096)
        #expect(messages(config, only: ["ubuntu"]).isEmpty)
    }

    @Test func withTheCheckOffNothingIsCheckedOrPrinted() throws {
        let config = try pool(top: "memoryCheck: false")

        #expect(messages(config, host: HostMemory(physicalMb: 4096)).isEmpty)
        #expect(Doctor.memoryLines(config, detector: detector, host: mac24) == ["- memory: memoryCheck is off, so sand does not add up the memory of its VMs"])
    }

    @Test func validateTakesTheMemoryOfAnotherMac() throws {
        let path = try writeTempFile(contents: """
            runnerTypes:
              - name: big
                vm: { source: { type: oci, image: ghcr.io/acme/ubuntu:latest }, guest: linux, hardware: { ramGb: 32 } }
                maxRunners: 1
            github:
              - { name: work, appId: 1, privateKeyPath: /dev/null, organizations: [ios] }
            """).path
        let config = try Config.load(path: path)
        let command = try Validate.parse(["--host-memory-gb", "16"])

        #expect(command.hostMemoryGb == 16)
        #expect(command.issues(config, path: path, detector: detector).map(\.message).contains("type big gives its guest 32 GB, more than the 16 GB for guests on this Mac; its jobs stay queued."))
        #expect(try Validate.parse([]).hostMemoryGb == nil)
        #expect(throws: (any Error).self) { try Validate.parse(["--host-memory-gb", "0"]) }
    }

    @Test func theRouteTableShowsEachRoutesMemory() throws {
        let config = try pool()
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), memory: RouteTable.memory(config, detector: detector))

        #expect(lines.contains { $0.hasSuffix("memory 8 GB") })
        #expect(lines.contains { $0.hasSuffix("memory 4 GB") })
        #expect(RouteTable.memory(try pool(top: "memoryCheck: false"), detector: detector) == nil)
    }

    @Test func theDocsGiveTheDefaultsAndTheHeadroomTheCodeUses() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let sizing = try String(contentsOf: root.appendingPathComponent("docs/sizing.md"), encoding: .utf8)
        let headroom = HostMemory.recommendedHeadroomMb / 1024

        #expect(readme.contains("together are given at most the Mac's memory less this. | `\(HostMemory.defaultReserveGb)` |"))
        #expect(readme.contains("| `memoryCheck` | Whether sand limits the memory its VMs are given together. | `\(Config(runners: []).resolvedMemoryCheck)` |"))
        #expect(readme.contains("leaves macOS less than \(headroom) GB."))
        #expect(sizing.contains("Leave about \(headroom) GB for macOS itself with `hostMemoryReserveGb: \(headroom)`; `sand validate` warns when the most your config can run at once leaves less."))
        #expect(sizing.contains("defaults to \(HostMemory.defaultReserveGb), so guests may be given all of the Mac's memory"))
    }
}
