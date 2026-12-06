import ArgumentParser
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct MemoryPlanTests {
    private let tartHome = TemporaryFolders.path("tart")
    private let mac24 = HostFacts(physicalMb: 24576)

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

    private func messages(_ config: Config, host: HostFacts? = nil, only: [String] = []) -> [String] {
        ConfigValidator().validateMemory(config, detector: detector, host: host ?? mac24, only: only).map(\.message)
    }

    private func plan(_ config: Config, on mac: HostFacts? = nil, only: [String] = []) throws -> MemoryPlan {
        MemoryPlan(config: config, detector: detector, limit: try #require(config.memoryLimit(on: mac ?? mac24)), only: only)
    }

    @Test func withTheDefaultReserveThePoolLeavesSixGBForOneLinuxVM() throws {
        let config = try pool()
        let plan = try plan(config)

        #expect(plan.budgetMb == 22528)
        #expect(plan.warmMb == 2 * 8602)
        #expect(plan.mostAtOnce == 2 * 8602 + 5 * 4301)
        #expect(plan.startLines().map(\.text) == [
            "memory for guests: 22 GB (24 GB on this Mac less host.memory.reserve 2 GB); warm VMs hold 16.8 GB, 5.2 GB left for on-demand VMs",
        ])
        #expect(plan.startLines().map(\.level) == [.info])
        #expect(messages(config).isEmpty)
        #expect(plan.doctorLines == [
            "- memory: 24 GB on this Mac, host.memory.reserve 2 GB, 22 GB for guests",
            "  macos-26: 8 GB (image), 2 warm",
            "  ubuntu: 4 GB (vm.hardware.ramGb), on demand up to 5",
            "  warm VMs: 16.8 GB; 5.2 GB left for on-demand VMs, 1 ubuntu at a time",
        ])
    }

    @Test func aReserveOrAUseSetsTheMemoryForGuests() throws {
        #expect(try plan(try pool(top: "host: { memory: { reserve: 4GB } }")).budgetMb == 20480)
        #expect(try plan(try pool(top: "host: { memory: { reserve: 0GB } }")).budgetMb == 24576)

        let used = try plan(try pool(top: "host: { memory: { use: 18GB } }"))
        #expect(used.budgetMb == 18432)
        #expect(used.startLines().first?.text == "memory for guests: 18 GB (host.memory.use); warm VMs hold 16.8 GB, 1.2 GB left for on-demand VMs")
        #expect(used.doctorLines.first == "- memory: 24 GB on this Mac, host.memory.use, 18 GB for guests")
        #expect(try plan(try pool(top: "host: { memory: { use: 23GB } }")).budgetMb == 22528)
        #expect(try plan(try pool(top: "host: { memory: { use: 50% } }")).budgetMb == 12288)
    }

    @Test func warmVMsOverTheBudgetSayWhichOnesWaitAndOnDemandTypesThatCannotFitSayWhy() throws {
        try size("ghcr.io/acme/big:latest", mb: 32768)
        let config = try pool(warm: 2, linuxMax: 1, extraTypes: """
              - name: macos-big
                vm: { source: { type: oci, image: ghcr.io/acme/big:latest }, guest: macos }
              - name: macos-12
                vm: { source: { type: oci, image: ghcr.io/acme/macos:latest }, guest: macos, hardware: { ramGb: 12 } }
            """)

        let found = messages(config, host: HostFacts(physicalMb: 2 * 8602 + 4301 + 2048))

        #expect(found.contains("type macos-big needs 33.6 GB, more than the 21 GB for guests on this Mac; its jobs stay queued."))
        #expect(found.contains("warm VMs hold 16.8 of the 21 GB for guests on this Mac, so the on-demand runners of macos-12 (12.6 GB) never boot."))

        let crowded = messages(config, host: HostFacts(physicalMb: 12288 + 2048))
        #expect(crowded.contains("warm VMs (macos-26-warm1, macos-26-warm2) are given 16.8 GB, more than the 12 GB for guests on this Mac (14 GB less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and macos-26-warm2 waits for memory."))
        #expect(!crowded.contains { $0.hasPrefix("warm VMs hold") })
    }

    @Test func typesThatNeverFitAreLeftOutOfTheMostAtOnce() throws {
        try size("ghcr.io/acme/big:latest", mb: 32768)
        let config = try pool(linuxMax: 1, extraTypes: """
              - name: macos-big
                vm: { source: { type: oci, image: ghcr.io/acme/big:latest }, guest: macos }
            """)

        #expect(try plan(config).mostAtOnce == 2 * 8602 + 4301)
    }

    @Test func warmMacOSVMsPastTheTwoSlotsAreNotCounted() throws {
        let config = try pool(warm: 3)
        let plan = try plan(config)

        #expect(plan.warmMb == 2 * 8602)
        #expect(!messages(config).contains { $0.contains("never boot") || $0.contains("are given") })
        #expect(plan.doctorLines.last == "  warm VMs: 16.8 GB; 5.2 GB left for on-demand VMs, 1 ubuntu at a time")
    }

    @Test func aHostValueThatIsAnErrorAddsNoMemoryWarnings() throws {
        let config = try pool(top: "host: { memory: { reserve: 30, use: 1GB } }")

        #expect(messages(config).isEmpty)
        #expect(ConfigValidator().validate(config).map(\.message).contains { $0.hasPrefix("host.memory.reserve '30' has no unit") })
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
        #expect(try plan(config).doctorLines.contains("  ubuntu: size known once ghcr.io/cirruslabs/ubuntu:latest is pulled"))
    }

    @Test func onlyNarrowsTheSums() throws {
        let config = try pool()

        #expect(try plan(config, only: ["ubuntu"]).mostAtOnce == 5 * 4301)
        #expect(messages(config, only: ["ubuntu"]).isEmpty)
    }

    @Test func withMemoryUnlimitedNothingIsCheckedOrPrinted() throws {
        let config = try pool(top: "host: { memory: unlimited }")

        #expect(messages(config, host: HostFacts(physicalMb: 4096)).isEmpty)
        #expect(Doctor.memoryLines(config, detector: detector, host: mac24) == ["- memory: host.memory is unlimited, so sand does not add up the memory of its VMs"])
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
        #expect(command.issues(config, path: path, detector: detector).map(\.message).contains("type big needs 33.6 GB, more than the 14 GB for guests on this Mac; its jobs stay queued."))
        #expect(try Validate.parse([]).hostMemoryGb == nil)
        #expect(throws: (any Error).self) { try Validate.parse(["--host-memory-gb", "0"]) }
    }

    @Test func theRouteTableShowsEachRoutesMemory() throws {
        let config = try pool()
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), memory: RouteTable.memory(config, detector: detector))

        #expect(lines.contains { $0.hasSuffix("memory 8 GB") })
        #expect(lines.contains { $0.hasSuffix("memory 4 GB") })
        #expect(RouteTable.memory(try pool(top: "host: { memory: unlimited }"), detector: detector) == nil)
    }

    @Test func theDocsGiveTheDefaultReserveTheCodeUses() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let sizing = try String(contentsOf: root.appendingPathComponent("docs/sizing.md"), encoding: .utf8)
        let reserve = "\(MemoryLimit.defaultReserveMb / 1024)GB"

        #expect(readme.contains("| `host.memory.reserve` | Memory sand never gives its VMs. | `\(reserve)` |"))
        #expect(readme.contains("`host.memory: unlimited` turns the limit off"))
        #expect(sizing.contains("and defaults to \(reserve)."))
    }
}
