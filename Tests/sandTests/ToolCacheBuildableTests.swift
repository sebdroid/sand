import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuildableTests {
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
        ToolCacheBuilds.unbuildable(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: GuestOSDetector(tartHome: rig.tartHome), now: now)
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

        let doctor = ToolCacheDoctor(disk: ToolCacheDisk(detector: detector), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1 << 40 }).report(config)
        #expect(doctor.issues.filter { $0.message == Self.noImage() }.map(\.severity) == [.warning])
        #expect(!doctor.lines.contains { $0.contains("not built yet") })

        let builds = ToolCacheBuilds(
            targets: [rig.target], environment: rig.environment(), root: rig.root,
            unbuildable: { ToolCacheBuilds.unbuildable(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: detector, now: Date()) },
            unbuildableRepeat: 0.05
        )
        await builds.start()
        try await waitUntil("the warning at start and once more") { rig.lines.count("[warning] host.slot \(Self.noImage())") >= 2 }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func doctorSaysWhatAFirstBuildWaitsForWhenOneCanHappen() throws {
        let rig = try CycleRig()
        let report = ToolCacheDoctor(disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1 << 40 })
            .report(try config(rig, warm: ["a"]))
        #expect(report.lines == ["tool cache image \(rig.image): \(ToolCacheDoctor.notBuiltYet(onDemand: true))"])
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: true) == "not built yet; sand builds it once, for 5 minutes in a row, a macOS slot is free of VMs and of what warm runners are owed, no macOS VM is coming up, no job sand could boot a macOS VM for is queued and no other build or facts boot runs; or now with sand prepare while sand is stopped")
        #expect(report.issues.isEmpty)
    }
}
