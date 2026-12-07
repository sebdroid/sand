import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuildableTests {
    private static let host = HostFacts(physicalMb: 65_536, cores: 16)

    // Warm runners entries that take the rig's github image, each one warm VM, and an on-demand type beside them.
    private func config(_ rig: CycleRig, warm: [String] = ["a", "b"], linux: [String] = [], onDemandOnly: Bool = false) throws -> Config {
        let entry = { (name: String, guest: String) in
            """
              - name: \(name)
                vm: { source: { type: local, name: golden }, guest: \(guest), toolCaches: [\(onDemandOnly ? "" : "github")] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """
        }
        return try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runners:
            \((warm.map { entry($0, "macos") } + linux.map { entry($0, "linux") }).joined(separator: "\n"))
            runnerTypes:
              - name: od
                vm: { source: { type: local, name: golden }, toolCaches: [github] }
            \(SchedulerFixture.defaultGitHub)
            """).path)
    }

    private func unbuildable(_ rig: CycleRig, _ config: Config, now: Date = Date(timeIntervalSince1970: 1_000_000)) -> [ToolCacheBuilds.Unbuildable] {
        ToolCacheBuilds.unbuildable(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: GuestOSDetector(tartHome: rig.tartHome), host: Self.host, now: now)
    }

    private static func noImage(_ names: String = "runner a, runner b") -> String {
        "tool cache github has no image for macOS and cannot be built while sand serves this config: the warm macOS runners (\(names), 2 VMs) hold both macOS slots, and a build never takes a warm runner's slot. VMs boot without github and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count by one."
    }

    @Test func twoWarmMacOSVMsAndNoImageGiveTheWarning() throws {
        let rig = try CycleRig()
        let found = unbuildable(rig, try config(rig))
        #expect(found.map(\.text) == [Self.noImage()])
        #expect(found.first?.isWarning == true)
    }

    // Together the warm macOS runners hold both slots, so the warning names each one, also one that does not take it.
    @Test func theWarningNamesEveryWarmMacOSRunnerItCounts() throws {
        let rig = try CycleRig()
        let config = try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runners:
              - name: a
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github] }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: b
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path)
        #expect(unbuildable(rig, config).map(\.text) == [Self.noImage()])
    }

    @Test func oneWarmMacOSVMLeavesASlotThatComesFree() throws {
        let rig = try CycleRig()
        #expect(unbuildable(rig, try config(rig, warm: ["a"])).isEmpty)
    }

    @Test func aLinuxTypeIsLeftOutOfTheCount() throws {
        let rig = try CycleRig()
        #expect(unbuildable(rig, try config(rig, warm: ["a"], linux: ["noble"])).isEmpty)
    }

    // Only on-demand VMs take the cache, and under two warm macOS VMs they never boot, so nothing misses it.
    @Test func aCacheOnlyOnDemandTypesTakeGetsNoWarning() throws {
        let rig = try CycleRig()
        #expect(unbuildable(rig, try config(rig, onDemandOnly: true)).isEmpty)
    }

    @Test func anImageInPlaceThatIsNotDueGetsNoWarning() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k")
        #expect(unbuildable(rig, try config(rig)).isEmpty)
    }

    enum Due: String, CaseIterable, Sendable {
        case config, major, refresh
    }

    // A changed config is a warning; a newly served macOS version or a refresh that is due is an info line.
    @Test(arguments: Due.allCases)
    func anImageThatIsDueGetsTheRebuildFormWithItsReason(due: Due) async throws {
        let rig = try CycleRig()
        var now = Date(timeIntervalSince1970: 1_000_000)
        let reason: String
        switch due {
        case .config:
            try await rig.built(fingerprint: "another config", contentKey: "k")
            reason = "the config changed"
        case .major:
            try await rig.built(contentKey: "k", majors: [15])
            reason = "macOS 26 is now served"
        case .refresh:
            try await rig.built(contentKey: "k")
            now = now.addingTimeInterval(7 * 86_400)
            reason = "7d since it was last checked"
        }

        let found = unbuildable(rig, try config(rig), now: now)

        #expect(found.map(\.text) == [
            "tool cache github (macos-arm64) is due for a rebuild (\(reason)) and cannot be rebuilt while sand serves this config: its warm macOS runners hold both macOS slots. VMs keep its current image, built 1970-01-12T13:46:40Z. Run sand prepare while sand is stopped to rebuild it.",
        ])
        #expect(found.first?.isWarning == (due == .config))
    }

    // validate, run and doctor work it out the same way, from the files alone.
    @Test func validateRunAndDoctorAgree() async throws {
        let rig = try CycleRig()
        let config = try config(rig)
        let path = try writeTempFile(contents: "").path
        let detector = GuestOSDetector(tartHome: rig.tartHome)

        let validate = try Validate.parse(["--config", path]).issues(
            config, path: path, detector: detector, reading: FakeHostReading(outsideMb: 0), diskReading: FakeDiskReading(freeBytes: 1 << 40),
            stateDirectory: rig.root.deletingLastPathComponent()
        )
        #expect(validate.filter { $0.message == Self.noImage() }.map(\.severity) == [.warning])

        let doctor = ToolCacheDoctor(disk: ToolCacheDisk(detector: detector), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1 << 40 }, host: Self.host).report(config)
        #expect(doctor.issues.filter { $0.message == Self.noImage() }.map(\.severity) == [.warning])
        #expect(!doctor.lines.contains { $0.contains("not built yet") })

        let builds = ToolCacheBuilds(
            targets: [rig.target], environment: rig.environment(), root: rig.root,
            unbuildable: { ToolCacheBuilds.unbuildable(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: detector, host: Self.host, now: Date()) },
            unbuildableRepeat: 0.05
        )
        await builds.start()
        try await waitUntil("the warning at start and once more") { rig.lines.count("[warning] host.slot \(Self.noImage())") >= 2 }
        await builds.cancelAll(reason: "the stop")
    }

    // MARK: Linux

    // Warm runners entries of noble, the rig's Ubuntu 24.04 image of 4 GB and 2 cores, that take github.
    private func linuxConfig(_ rig: CycleRig, warm: Int, host: String) throws -> Config {
        let runners = (1...warm).map { index in
            """
              - name: u\(index)
                vm: { source: { type: local, name: noble }, guest: linux, toolCaches: [github] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """
        }
        return try Config.load(data: Data("host: { caches: { tools: \(rig.toolsRoot) }, \(host) }\nrunners:\n\(runners.joined(separator: "\n"))\n".utf8))
    }

    private static let linuxNoMemory = "tool cache github has no image for Ubuntu 24.04 and cannot be built while sand serves this config: its builder needs 4.2 GB of memory, but the warm runners (runner u1, runner u2, 2 VMs) hold 8.4 of the 12 GB of memory for guests, and a build never takes a warm runner's room. VMs boot without github and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count."

    @Test func warmLinuxVMsThatLeaveTheBuilderNoMemoryGiveTheLinuxWarning() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let found = unbuildable(rig, try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }"))
        #expect(found.map(\.text) == [Self.linuxNoMemory])
        #expect(found.first?.isWarning == true)
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 1, host: "memory: { use: 12GB }")).isEmpty)
    }

    @Test func warmLinuxVMsThatLeaveTheBuilderNoCoresGiveTheLinuxWarningNamingCores() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 2, host: "memory: unlimited, cores: { use: 4 }")).map(\.text) == [
            "tool cache github has no image for Ubuntu 24.04 and cannot be built while sand serves this config: its builder needs 2 cores, but the warm runners (runner u1, runner u2, 2 VMs) hold 4 of the 4 cores for guests, and a build never takes a warm runner's room. VMs boot without github and their setup actions download as before. To build it, stop sand, run sand prepare, and start sand again; or lower a warm count.",
        ])
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 1, host: "memory: unlimited, cores: { use: 4 }")).isEmpty)
    }

    // sand prepare would not fit it either, so the warning's advice would not help.
    @Test func aBuilderThatNeverFitsTheBudgetGetsNoWarning() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 1, host: "memory: { use: 3GB }")).isEmpty)
    }

    // Until a boot recorded Ubuntu with passwordless sudo, the image has no platform, so nothing is built for it.
    @Test(arguments: [("debian 12", true), ("ubuntu 24.04", false)] as [(String, Bool)])
    func aLinuxImageWithNoPlatformGetsNoWarning(os: String, sudo: Bool) throws {
        let rig = try CycleRig()
        try rig.serveUbuntu(os: os, sudo: sudo)
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }")).isEmpty)
        try rig.serveUbuntu(os: nil, sudo: nil)
        #expect(unbuildable(rig, try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }")).isEmpty)
    }

    @Test func aDueLinuxImageGetsTheRebuildFormNamingWhatTheBuilderLacks() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        try rig.builtUbuntu(fingerprint: "another config")
        let found = unbuildable(rig, try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }"))
        #expect(found.map(\.text) == [
            "tool cache github (linux-arm64-ubuntu24.04) is due for a rebuild (the config changed) and cannot be rebuilt while sand serves this config: its warm runners leave its builder no memory in the host budget. VMs keep its current image, built 1970-01-12T13:46:40Z. Run sand prepare while sand is stopped to rebuild it.",
        ])
        #expect(found.first?.isWarning == true)
    }

    // validate and doctor read the facts files in sand's state folder.
    @Test func validateAndDoctorGiveTheLinuxWarningFromTheFilesAlone() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let state = rig.root.deletingLastPathComponent()
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        try rig.copyFacts(of: CycleRig.noble, to: state)
        let config = try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }")
        let path = try writeTempFile(contents: "").path

        let validate = try Validate.parse(["--config", path, "--host-memory-gb", "64", "--host-cores", "16"]).issues(
            config, path: path, detector: detector, reading: FakeHostReading(outsideMb: 0), diskReading: FakeDiskReading(freeBytes: 1 << 40), stateDirectory: state
        )
        #expect(validate.filter { $0.message == Self.linuxNoMemory }.map(\.severity) == [.warning])

        let doctor = ToolCacheDoctor(disk: ToolCacheDisk(detector: detector), stateDirectory: state, capacity: { _ in 1 << 40 }, host: Self.host).report(config)
        #expect(doctor.issues.filter { $0.message == Self.linuxNoMemory }.map(\.severity) == [.warning])
        #expect(!doctor.lines.contains { $0.contains("not built yet") })
    }

    // sand run says it at start and fetches nothing for the image, since no builder of it could start.
    @Test func runSaysTheLinuxWarningAndFetchesNothingForTheImage() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let config = try linuxConfig(rig, warm: 2, host: "memory: { use: 12GB }")
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let builds = ToolCacheBuilds(
            targets: [rig.ubuntuTarget], environment: rig.environment(), root: rig.root,
            unbuildable: { ToolCacheBuilds.unbuildable(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: detector, host: Self.host, now: Date()) }
        )
        await builds.start()
        try await waitUntil("the image is left alone") {
            rig.lines.count("[info] host.slot tool cache build: \(rig.ubuntuImage) is due, and the warm runners leave its builder no room in the host budget while this config serves, so sand fetches nothing for it; sand prepare builds it while sand is stopped") == 1
        }
        #expect(rig.lines.count("[warning] host.slot \(Self.linuxNoMemory)") == 1)
        #expect(rig.data.http.requests.isEmpty)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func doctorSaysWhatAFirstBuildWaitsForWhenOneCanHappen() throws {
        let rig = try CycleRig()
        let report = ToolCacheDoctor(
            disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1 << 40 }, host: Self.host
        ).report(try config(rig, warm: ["a"]))
        #expect(report.lines == ["tool cache image \(rig.image): \(ToolCacheDoctor.notBuiltYet(onDemand: true))"])
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: true) == "not built yet; sand builds it once, for 5 minutes in a row, a macOS slot is free of VMs and of what warm runners are owed, no macOS VM is coming up, no job sand could boot a macOS VM for is queued and no other build or facts boot runs; or now with sand prepare while sand is stopped")
        #expect(report.issues.isEmpty)
    }
}

extension CycleRig {
    // A built github image for Ubuntu 24.04 with its lock file, as a Linux builder leaves it.
    func builtUbuntu(fingerprint: String? = nil, uuid: String = "6f1c2a7e-0b9d-4c55-9f3e-2d8a1b7c4e60") throws {
        try Data("built".utf8).write(to: URL(fileURLWithPath: ubuntuImage))
        var lock = ToolCacheLock(
            fingerprint: fingerprint ?? ubuntuSpec.fingerprint, contentKey: "k", image: toolCacheFileIdentity(ubuntuImage)!, builtAt: Date(timeIntervalSince1970: 1_000_000),
            checkedAt: Date(timeIntervalSince1970: 1_000_000), writer: .init(pid: getpid(), config: "/etc/sand.yml"), builder: .init(source: "noble", vm: ToolCacheBuildSpec.builderVM(image: ubuntuImage)),
            defaults: .init(value: "github"),
            tools: [.init(tool: .node, version: "24.23.0", pattern: "24.*", from: "defaults", url: "u", bytes: 1, sha256: "s", digestChecked: false)],
            removed: [], skipped: [], actions: .init(release: .init(tag: "v1.0.60", url: "u", bytes: 1, sha256: "s", digestChecked: true), removed: [], added: [], skipped: []),
            platform: ToolCachePlatform.ubuntu("24.04").stem, majors: nil
        )
        lock.uuid = uuid
        try lock.write(to: ToolCacheFiles(image: ubuntuImage).lockFile)
    }

    // The facts the rig recorded for an image, in the facts folder of a state folder, where validate and doctor read them.
    func copyFacts(of source: Config.VMSource, to state: URL) throws {
        let detector = GuestOSDetector(tartHome: tartHome)
        let key = try #require(ImageFactsStore.key(for: source, detector: detector))
        let recorded = facts.load(key)
        _ = ImageFactsStore.standard(stateDirectory: state).update(key) { $0 = recorded ?? ImageFacts() }
    }
}
