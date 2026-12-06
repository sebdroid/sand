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

    private func messages(_ config: Config, host: HostFacts? = nil, only: [String] = [], outsideMb: Int? = nil) -> [String] {
        ConfigValidator().validateMemory(config, detector: detector, host: host ?? mac24, only: only, outsideMb: outsideMb).map(\.message)
    }

    private func plan(_ config: Config, on mac: HostFacts? = nil, only: [String] = [], outsideMb: Int? = nil) throws -> MemoryPlan {
        MemoryPlan(config: config, detector: detector, limit: try #require(config.memoryLimit(on: mac ?? mac24)), only: only, outsideMb: outsideMb)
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
            "- memory: 24 GB on this Mac; guests get 22 GB (24 GB less host.memory.reserve 2 GB); each VM counts at 1.05 times what it is given",
            "  macos-26: 8 GB (image), counts as 8.4 GB, 2 warm",
            "  ubuntu: 4 GB (vm.hardware.ramGb), counts as 4.2 GB, on demand up to 5",
            "  warm VMs: 16.8 GB; 5.2 GB left for on-demand VMs, 1 ubuntu at a time",
            "  fewer fit than the caps allow; a smaller vm.hardware.ramGb, host.memory.reserve or host.memory.liveCheck changes that",
        ])
    }

    @Test func onTwentyFourGBWithMacOSUsingTwoAndAHalfTwoMacOSGuestsFitAndAFourGBGuestDoesNotFitBesideThem() throws {
        let plan = try plan(try pool(), outsideMb: 2560)

        #expect(plan.availableMb == 19968)
        #expect(plan.doctorLines == [
            "- memory: 24 GB on this Mac; guests get 19.5 GB now (24 GB less 2.5 GB in use outside sand's guests less host.memory.reserve 2 GB); each VM counts at 1.05 times what it is given",
            "  in use outside sand's guests includes macOS, other apps and any host memory sand's VMs use beyond what their guests hold",
            "  macos-26: 8 GB (image), counts as 8.4 GB, 2 warm",
            "  ubuntu: 4 GB (vm.hardware.ramGb), counts as 4.2 GB, on demand up to 5",
            "  warm VMs: 16.8 GB; 2.7 GB left for on-demand VMs, 0 ubuntu at a time",
            "  fewer fit than the caps allow; a smaller vm.hardware.ramGb, host.memory.reserve or host.memory.liveCheck changes that",
        ])
        #expect(plan.startLines().first?.text == "memory for guests: 22 GB (24 GB on this Mac less host.memory.reserve 2 GB); warm VMs hold 16.8 GB, 2.7 GB left for on-demand VMs; in use outside sand's guests now: 2.5 GB, so guests get 19.5 GB now")
        #expect(plan.crowdedWarm == nil)
        #expect(plan.issues.map(\.message) == ["warm VMs hold 16.8 of the 19.5 GB for guests on this Mac while 2.5 GB is in use outside sand's guests, so the on-demand runners of ubuntu (4.2 GB) wait until that drops or a warm VM ends; a smaller vm.hardware.ramGb, host.memory.reserve or host.memory.liveCheck changes that."])
    }

    @Test func onSixteenGBTwoMacOSGuestsOfEightGBDoNotFitSideBySideAndEverySurfaceSaysWhichKeyChangesIt() throws {
        let config = try pool()
        let mac16 = HostFacts(physicalMb: 16384)
        let plan = try plan(config, on: mac16, outsideMb: 2560)
        let line = "warm VMs (macos-26-warm1, macos-26-warm2) need 16.8 GB, more than the 11.5 GB for guests on this Mac (16 GB less 2.5 GB in use outside sand's guests less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and macos-26-warm2 waits for memory. Give them vm.hardware.ramGb: 5, or set host.memory: unlimited."

        #expect(plan.crowdedWarm == line)
        #expect(plan.startLines().contains { $0.level == .warning && $0.text == line })
        #expect(plan.doctorLines.last == "  " + line)
        #expect(messages(config, host: mac16, outsideMb: 2560).first == line)
        #expect(MemoryLimit.counted(5 * 1024) * 2 <= plan.availableMb)
        #expect(MemoryLimit.counted(6 * 1024) * 2 > plan.availableMb)
    }

    @Test func anotherMacsOtherUseIsSaidToBeCountedNotRead() throws {
        let config = try pool()
        let found = ConfigValidator().validateMemory(config, detector: detector, host: HostFacts(physicalMb: 16384), outsideMb: MemoryLimit.typicalOutsideMb, outsideAssumed: true).map(\.message)

        #expect(found.first?.contains("more than the 11.5 GB for guests on this Mac (16 GB less 2.5 GB counted for macOS and other apps less host.memory.reserve 2 GB)") == true)
        #expect(ConfigValidator().validateMemory(config, detector: detector, host: mac24, outsideMb: MemoryLimit.typicalOutsideMb, outsideAssumed: true).map(\.message) == ["warm VMs hold 16.8 of the 19.5 GB for guests on this Mac with 2.5 GB counted for macOS and other apps, so the on-demand runners of ubuntu (4.2 GB) wait until that drops or a warm VM ends; a smaller vm.hardware.ramGb, host.memory.reserve or host.memory.liveCheck changes that."])
    }

    @Test func warmVMsThatFitOnlyWithoutTheOutsideUseWarnAtStartUnlessTheyBootWithoutTheLiveCheck() throws {
        func sixes(_ top: String = "") throws -> Config {
            try Config.load(path: writeTempFile(contents: """
                \(top)
                runners:
                  - name: a
                    vm: { source: { type: local, name: golden }, guest: macos, hardware: { ramGb: 6 } }
                    provisioner: { type: script, config: { run: "true" } }
                  - name: b
                    vm: { source: { type: local, name: golden }, guest: macos, hardware: { ramGb: 6 } }
                    provisioner: { type: script, config: { run: "true" } }
                """).path)
        }
        let mac16 = HostFacts(physicalMb: 16384)

        let live = try plan(try sixes(), on: mac16, outsideMb: 2560)
        let warning = live.startLines().first { $0.level == .warning }?.text
        #expect(warning?.hasPrefix("warm VMs (a, b) need 12.6 GB, more than the 11.5 GB for guests on this Mac (16 GB less 2.5 GB in use outside sand's guests less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and b waits for memory.") == true)

        let onDemand = try plan(try sixes("host: { memory: { liveCheck: onDemand } }"), on: mac16, outsideMb: 2560)
        #expect(onDemand.crowdedWarm == nil)
    }

    @Test func aWarmVMThatAloneNeedsMoreThanTheBudgetIsSaidNeverToBoot() throws {
        try size("ghcr.io/acme/big:latest", mb: 32768)
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: big
                vm: { source: { type: oci, image: ghcr.io/acme/big:latest }, guest: macos }
                provisioner: { type: script, config: { run: "true" } }
            """).path)

        let crowded = try plan(config).crowdedWarm
        #expect(crowded == "warm VMs (big) need 33.6 GB, more than the 22 GB for guests on this Mac (24 GB less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and big never boots, since alone it needs more than the 22 GB for guests. Give them vm.hardware.ramGb: 20, or set host.memory: unlimited.")
    }

    @Test func liveCheckOffLeavesTheOutsideUseOutOfThePlan() throws {
        let plan = try plan(try pool(top: "host: { memory: { liveCheck: off } }"), outsideMb: 9000)

        #expect(plan.availableMb == 22528)
        #expect(plan.doctorLines[1] == "  host.memory.liveCheck is off, so sand counts only what its guests are given")
    }

    @Test func aUseAboveTheMacLessTheReserveHasNoEffectAndSaysSo() throws {
        #expect(messages(try pool(top: "host: { memory: { use: 30GB } }")).contains("host.memory.use 30 GB is more than this Mac's 24 GB less host.memory.reserve 2 GB, so it has no effect."))
    }

    @Test func aReserveOrAUseSetsTheMemoryForGuests() throws {
        #expect(try plan(try pool(top: "host: { memory: { reserve: 4GB } }")).budgetMb == 20480)
        #expect(try plan(try pool(top: "host: { memory: { reserve: 0GB } }")).budgetMb == 24576)

        let used = try plan(try pool(top: "host: { memory: { use: 18GB } }"))
        #expect(used.budgetMb == 18432)
        #expect(used.startLines().first?.text == "memory for guests: 18 GB (host.memory.use); warm VMs hold 16.8 GB, 1.2 GB left for on-demand VMs")
        #expect(used.doctorLines.first == "- memory: 24 GB on this Mac; guests get 18 GB (host.memory.use); each VM counts at 1.05 times what it is given")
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
        #expect(crowded.contains("warm VMs (macos-26-warm1, macos-26-warm2) need 16.8 GB, more than the 12 GB for guests on this Mac (14 GB less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and macos-26-warm2 waits for memory. Give them vm.hardware.ramGb: 5, or set host.memory: unlimited."))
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
        #expect(plan.doctorLines.contains("  warm VMs: 16.8 GB; 5.2 GB left for on-demand VMs, 1 ubuntu at a time"))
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

    @Test func aScriptEntrysVMsCountAsWarmVMsOfItsTypeAndDoctorListsThemUnderTheEntry() throws {
        let path = try writeTempFile(contents: """
            host: { cores: { use: 6 } }
            runnerTypes:
              - name: agent
                vm: { source: { type: local, name: golden }, guest: linux, hardware: { ramGb: 6, cpuCores: 4 } }
            script:
              - { name: pool, runnerType: agent, run: x, warm: 2 }
              - { name: other, runnerType: agent, run: x, warm: 2 }
            """).path
        let config = try Config.load(path: path)
        let mac16 = HostFacts(physicalMb: 16384, cores: 8)
        let plan = try plan(config, on: mac16)
        let crowded = "warm VMs (pool-1, pool-2, other-1, other-2) need 25.2 GB, more than the 14 GB for guests on this Mac (16 GB less host.memory.reserve 2 GB); sand run boots them in config order while they fit, and other-1, other-2 wait for memory. Give them vm.hardware.ramGb: 3, or set host.memory: unlimited."

        #expect(plan.warmMb == 4 * MemoryLimit.counted(6 * 1024))
        #expect(plan.crowdedWarm == crowded)
        #expect(plan.startLines().map(\.text) == ["memory for guests: 14 GB (16 GB on this Mac less host.memory.reserve 2 GB); warm VMs hold 25.2 GB, 0 GB left for on-demand VMs", crowded])
        #expect(Doctor.memoryLines(config, detector: detector, host: mac16) == [
            "- memory: 16 GB on this Mac; guests get 14 GB (16 GB less host.memory.reserve 2 GB); each VM counts at 1.05 times what it is given",
            "  pool: 6 GB (vm.hardware.ramGb), counts as 6.3 GB, 2 warm",
            "  other: 6 GB (vm.hardware.ramGb), counts as 6.3 GB, 2 warm",
            "  warm VMs: 25.2 GB; 0 GB left for on-demand VMs",
            "  " + crowded,
        ])
        let cores = CorePlan(config: config, detector: detector, host: mac16)
        #expect(cores.warmCores == 16)
        let coreWarning = "warm VMs are given 16 cores, more than the 6 cores for guests on this Mac (host.cores.use 6); pool-2, other-1, other-2 wait."
        #expect(cores.issues.map(\.message) == [coreWarning])

        let validate = try Validate.parse(["--host-memory-gb", "16", "--host-cores", "8"]).issues(config, path: path, detector: detector)
        #expect(validate.map(\.message).contains { $0.hasPrefix("warm VMs (pool-1, pool-2, other-1, other-2) need 25.2 GB") })
        #expect(validate.map(\.message).contains(coreWarning))

        #expect(try self.plan(config, on: mac16, only: ["pool"]).warmMb == 2 * MemoryLimit.counted(6 * 1024))
        #expect(try self.plan(config, on: mac16, only: ["pool"]).crowdedWarm == nil)
        #expect(CorePlan(config: config, detector: detector, host: mac16, only: ["pool"]).issues.map(\.message) == ["warm VMs are given 8 cores, more than the 6 cores for guests on this Mac (host.cores.use 6); pool-2 waits."])
        #expect(try self.plan(config, on: mac16, only: ["agent"]).warm.isEmpty)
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
        #expect(command.issues(config, path: path, detector: detector).map(\.message).contains("type big needs 33.6 GB, more than the 11.5 GB for guests on this Mac; its jobs stay queued."))
        let here = try Validate.parse([])
        let busy = here.issues(config, path: path, detector: detector, reading: FakeHostReading(outsideMb: 4096), diskReading: FakeDiskReading(freeBytes: 1 << 40))
        let physical = HostFacts.thisMac.physicalMb
        #expect(busy.map(\.message).contains("type big needs 33.6 GB, more than the \(MemoryText.describe(max(0, physical - 4096 - 2048))) for guests on this Mac; its jobs stay queued."))
        #expect(try Validate.parse([]).hostMemoryGb == nil)
        #expect(throws: (any Error).self) { try Validate.parse(["--host-memory-gb", "0"]) }
    }

    @Test func theRouteTableShowsEachRoutesMemory() throws {
        let config = try pool()
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), memory: RouteTable.memory(config, detector: detector))

        #expect(lines.contains { $0.hasSuffix("memory 8 GB, counts as 8.4 GB") })
        #expect(lines.contains { $0.hasSuffix("memory 4 GB, counts as 4.2 GB") })
        #expect(RouteTable.memory(try pool(top: "host: { memory: unlimited }"), detector: detector) == nil)
    }

    @Test func theRouteTableShowsTheMemoryOfAScriptEntrysVMsUnderItsRow() throws {
        let config = try pool(top: "script:\n  - { name: agents, runnerType: ubuntu, run: x, warm: 2 }")
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), memory: RouteTable.memory(config, detector: detector))

        #expect(Array(lines.suffix(3)) == ["script", "  agents  ubuntu  warm 2", "          memory 4 GB, counts as 4.2 GB"])
        #expect(Array(RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:))).suffix(2)) == ["script", "  agents  ubuntu  warm 2"])
    }

    @Test func theDocsGiveTheDefaultReserveTheCodeUses() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let sizing = try String(contentsOf: root.appendingPathComponent("docs/sizing.md"), encoding: .utf8)
        let reserve = "\(MemoryLimit.defaultReserveMb / 1024)GB"

        #expect(readme.contains("| `host.memory.reserve` | Memory kept back on top of what macOS and other apps use now. | `\(reserve)` |"))
        #expect(readme.contains("`host.memory: unlimited` turns the limit off"))
        #expect(sizing.contains("and defaults to \(reserve)."))
        #expect(readme.contains("| `host.disk.reserve` | Free space that sand boots and pulls nothing below. | `\(DiskLimit.defaultReserveBytes / 1_000_000_000)GB` |"))
        #expect(readme.contains("all`, `onDemand` or `off`. | `\(MemoryLimit(physicalMb: 1).liveCheck.rawValue)` |"))
        #expect(readme.contains("A memory GB is 1024 MiB, as in `ramGb`, and a disk GB is 1000 MB, as in `diskSizeGb`."))
        #expect(sizing.contains("times \(MemoryLimit.vmFactor). A macOS guest took within about 35 MiB of its size in testing"))
        let typical = Double(MemoryLimit.typicalOutsideMb) / 1024
        #expect(sizing.contains("about \(typical) GB on an idle Mac in testing"))
        let mac24 = MemoryLimit(physicalMb: 24576).ceilingMb(outsideMb: MemoryLimit.typicalOutsideMb)
        let mac16 = MemoryLimit(physicalMb: 16384).ceilingMb(outsideMb: MemoryLimit.typicalOutsideMb)
        #expect(sizing.contains("a 24 GB Mac gives its guests about \(MemoryText.describe(mac24)) with the defaults"))
        #expect(sizing.contains("On a 16 GB Mac, guests get about \(MemoryText.describe(mac16)) and only one macOS guest of 8 GB runs; give them `ramGb: 5` to run two"))
        #expect(2 * MemoryLimit.counted(5 * 1024) <= mac16 && 2 * MemoryLimit.counted(6 * 1024) > mac16)
        #expect(2 * MemoryLimit.counted(8192) <= mac24 && 2 * MemoryLimit.counted(8192) + MemoryLimit.counted(4096) > mac24)
    }
}
