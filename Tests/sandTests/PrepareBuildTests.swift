import Darwin
import Foundation
import Testing
@testable import sand

/// sand prepare's build phase over a rig: the github image and, when asked, a second cache `apps` beside it, taken by
/// script entries that each keep one VM of the rig's golden image warm, on a type of their own named <entry>-vm.
private struct PrepareRig {
    let rig: CycleRig
    let keyLoads = Box<[[GitHubAppKeys.Use]]>([])

    init(_ rig: CycleRig) {
        self.rig = rig
        // Either builder may be the one that runs; only one runs at a time.
        let builders = [rig.image, appsImage(rig), rig.ubuntuImage, CycleRig.ubuntuImage(beside: appsImage(rig))].map { ToolCacheBuildSpec.builderVM(image: $0) }
        rig.answers.update { $0["shutdown -h now"] = { [host = rig.host] _ in
            for vm in builders where host.isRunning(vm) {
                host.place(vm, running: false)
            }
            return succeeded()
        } }
    }

    var stateDirectory: URL {
        rig.root.deletingLastPathComponent()
    }

    var root: URL {
        rig.root
    }

    var apps: ToolCacheFiles {
        ToolCacheFiles(image: appsImage(rig))
    }

    static func entry(_ name: String, caches: String = "[apps, github]", guest: String = "macos", source: String = "golden") -> (type: String, entry: String) {
        (
            "  - { name: \(name)-vm, vm: { source: { type: local, name: \(source) }, guest: \(guest), toolCaches: \(caches) } }",
            "  - { name: \(name), runnerType: \(name)-vm, run: ./job.sh }"
        )
    }

    static func sections(_ entries: [(type: String, entry: String)]) -> String {
        entries.isEmpty ? "" : (["runnerTypes:"] + entries.map(\.type) + ["script:"] + entries.map(\.entry)).joined(separator: "\n")
    }

    func config(entries: [(type: String, entry: String)] = [PrepareRig.entry("a")], apps: String = "{ tools: { add: { node: [\"24.*\"] } } }", extra: String = "") throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            toolCaches:
              apps: \(apps)
            \(PrepareRig.sections(entries))
            \(extra)
            """).path)
    }

    func prepare(_ config: Config, only: [String] = []) -> PrepareBuild {
        PrepareBuild(
            config: config, only: only, stateDirectory: stateDirectory, environment: rig.environment(),
            loadKeys: { [keyLoads] uses in
                keyLoads.update { $0.append(uses) }
                return GitHubAppKeys()
            },
            logger: Logger(label: "sand", minimumLevel: .debug, sink: rig.lines.sink)
        )
    }

    func index(of text: String) -> Int? {
        rig.lines.lines.firstIndex { $0.contains(text) }
    }
}

private func appsImage(_ rig: CycleRig) -> String {
    "\(rig.toolsRoot)/apps/macos-arm64.img"
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct PrepareBuildTests {
    // MARK: Building

    @Test func withServeLockFreeItBootsForFactsThenBuildsEachCacheGithubFirstAndExits0() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=26.1\nsudo=yes\n") }
        let p = PrepareRig(rig)

        let summary = try await p.prepare(try p.config()).run()

        #expect(summary == .init(built: 2))
        #expect(summary.exitCode == 0)
        #expect(summary.line == "prepare complete: 2 built, 0 up to date, 0 failed")
        let runs = rig.host.tartRunArguments
        let facts = try #require(runs.firstIndex { $0.contains(ImageFactsBoot.vmName(rig.golden)) })
        let github = try #require(runs.firstIndex { $0.contains(rig.builderVM) })
        let apps = try #require(runs.firstIndex { $0.contains(ToolCacheBuildSpec.builderVM(image: p.apps.image)) })
        #expect(facts < github && github < apps && runs.count == 3)
        #expect(rig.lines.count("system check boot of image golden: macOS 26.1, sudo yes (") == 1)
        #expect(rig.lines.count("tool cache build: builder VM \(rig.builderVM) from golden while no sand run serves") == 1)
        #expect(rig.lines.count("prepare: tool cache github macos-arm64 (macOS 26) built in ") == 1)
        #expect(rig.lines.count(" of its 90m limit, 4.1 GB used") == 2)
        #expect(rig.lines.count("prepare: tool cache apps macos-arm64 (macOS 26) built in ") == 1)
        #expect(try #require(p.index(of: "prepare: tool cache github")) < (try #require(p.index(of: "prepare: tool cache apps"))))
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile) && FileManager.default.fileExists(atPath: p.apps.lockFile))
        #expect(ServeLock.holder(root: p.root) == nil)
        #expect(p.keyLoads.get.isEmpty)
    }

    @Test func anImageInPlaceIsUpToDateAndTheSecondRunBuildsNothing() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let config = try p.config()
        #expect(try await p.prepare(config).run() == .init(built: 2))

        let again = try await p.prepare(config).run()

        #expect(again == .init(upToDate: 2))
        #expect(again.line == "prepare complete: 0 built, 2 up to date, 0 failed")
        #expect(rig.lines.count("prepare: tool cache github macos-arm64 up to date (built 1970-01-12T13:46:40Z)") == 1)
        #expect(rig.host.callCount("tart clone") == 2)
    }

    // The failure is still recorded, with its backoff, for the next sand run.
    @Test func aFailedBuildExits1AfterTheOthersAreTriedAndABackoffDoesNotHoldABuildBack() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(
            image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM,
            step: "boot", failures: 1, retryAt: Date(timeIntervalSince1970: 2_000_000), sandVersion: ImageFactsStore.runningSandVersion
        ).write(rig.directory)
        rig.fail("SAND_TCB_STEP=python", exitCode: 9, stderr: "Python 3.12.10 does not run from the volume")

        let summary = try await p.prepare(try p.config()).run()

        #expect(summary == .init(built: 1, failed: 1))
        #expect(summary.exitCode == 1)
        #expect(rig.lines.count("prepare: tool cache github macos-arm64 failed while setting up Python on the volume: ") == 1)
        #expect(rig.lines.count("prepare: tool cache apps macos-arm64 (macOS 26) built in ") == 1)
        let attempt = try #require(ToolCacheAttempt.read(rig.directory))
        #expect(attempt.state == .failed && attempt.failures == 2 && attempt.writer == .prepare)
        #expect(attempt.retryAt == Date(timeIntervalSince1970: 1_000_000 + 1_800))
    }

    @Test func onlyLimitsTheBuildsToTheCachesItsEntriesTake() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let config = try p.config(entries: [PrepareRig.entry("a", caches: "[github]"), PrepareRig.entry("b", caches: "[apps]")])

        let summary = try await p.prepare(config, only: ["b"]).run()

        #expect(summary == .init(built: 1))
        #expect(FileManager.default.fileExists(atPath: p.apps.lockFile))
        #expect(!FileManager.default.fileExists(atPath: rig.files.lockFile))
    }

    // With no cache to build, prepare still boots each served image whose version label sand has not read, unless the
    // config switches the version label off.
    @Test func withNoCacheToBuildItStillBootsAServedImageForItsVersionLabel() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=27.1\nsudo=yes\n") }
        let p = PrepareRig(rig)
        let key = try writeTempFile(contents: "key", suffix: ".pem").path
        let types = { (labels: String) in
            """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [] }\(labels) }
            github:
              - { name: work, appId: 1, privateKeyPath: \(key), organizations: [acme] }
            """
        }
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let off = try p.config(entries: [], extra: types(", labels: { version: false }"))
        #expect(ToolCacheBuilds.unknownVersions(config: off, only: [], guest: { detector.guest(for: $0) }, facts: rig.facts, detector: detector).isEmpty)
        let config = try p.config(entries: [], extra: types(""))
        #expect(ToolCacheBuilds.unknownVersions(config: config, only: [], guest: { detector.guest(for: $0) }, facts: rig.facts, detector: detector) == [rig.golden])

        let summary = try await p.prepare(config).run()

        #expect(summary == .init())
        #expect(rig.lines.count("system check boot of image golden: macOS 27.1, sudo yes (") == 1)
        let vm = try #require(config.resolvedRunnerTypes.first?.vm)
        #expect(rig.facts.routeVersion(vm, guest: .macos, detector: detector) == .known("macos-27"))
        #expect(ToolCacheBuilds.unknownVersions(config: config, only: [], guest: { detector.guest(for: $0) }, facts: rig.facts, detector: detector).isEmpty)
    }

    @Test func withoutToolCachesPrepareOnlyPulls() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let logger = Logger(label: "sand", minimumLevel: .debug, sink: rig.lines.sink)

        let code = try await Prepare.run(config: try p.config(), only: [], processRunner: rig.host, level: .critical, logSink: nil, logger: logger, pullGate: nil, build: nil)

        #expect(code == 0)
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.lines.count("prepare: local source golden for a-vm; skipping registry pull") == 1)
        #expect(rig.lines.count("prepare complete") == 1)
        #expect(ServeLock.holder(root: p.root) == nil)
    }

    @Test func aLinuxImageGetsItsFactsBootFirstAndEachCacheBuildsForMacOSThenForUbuntu() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu(os: nil, sudo: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Linux\nversion=ubuntu 24.04\nsudo=yes\n") }
        let p = PrepareRig(rig)
        let config = try p.config(entries: [PrepareRig.entry("a"), PrepareRig.entry("l", guest: "linux", source: "noble")])

        let summary = try await p.prepare(config).run()

        #expect(summary == .init(built: 4))
        let runs = rig.host.tartRunArguments
        let vms = [ImageFactsBoot.vmName(CycleRig.noble), rig.builderVM, ToolCacheBuildSpec.builderVM(image: rig.ubuntuImage)]
            + [appsImage(rig), CycleRig.ubuntuImage(beside: appsImage(rig))].map { ToolCacheBuildSpec.builderVM(image: $0) }
        let order = try vms.map { vm in try #require(runs.firstIndex { $0.contains(vm) }) }
        #expect(order == order.sorted() && runs.count == 5)
        #expect(rig.lines.count("system check boot of image noble: ubuntu 24.04, sudo yes (") == 1)
        #expect(rig.lines.count("prepare: tool cache github linux-arm64-ubuntu24.04 (Ubuntu 24.04) built in ") == 1)
        #expect(rig.lines.count("prepare: tool cache apps linux-arm64-ubuntu24.04 (Ubuntu 24.04) built in ") == 1)
        #expect(FileManager.default.fileExists(atPath: ToolCacheFiles(image: rig.ubuntuImage).lockFile))

        let again = try await p.prepare(config).run()

        #expect(again == .init(upToDate: 4))
        #expect(rig.host.tartRunArguments.count == 5)
    }

    // MARK: GitHub App keys

    @Test func appKeysAreLoadedOnlyForACacheThatAddsActions() throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let type = { (caches: String) in
            """
            runnerTypes:
              - name: macos-27
                vm: { source: { type: local, name: golden }, toolCaches: \(caches) }
            \(SchedulerFixture.defaultGitHub)
            """
        }

        #expect(p.prepare(try p.config(entries: [], extra: type("[apps]"))).keyUses().isEmpty)
        let adding = try p.config(entries: [], apps: "{ actions: { add: [my-org/deploy@v3] } }", extra: type("[apps]"))
        #expect(p.prepare(adding).keyUses().map(\.source) == [.file("/dev/null")])
        #expect(p.prepare(try p.config(entries: [], apps: "{ actions: { add: [my-org/deploy@v3] } }", extra: type("[github]"))).keyUses().isEmpty)
        #expect(p.prepare(adding).keyUses(images: [rig.image]).isEmpty)
        #expect(p.prepare(adding).keyUses(images: [p.apps.image]).map(\.source) == [.file("/dev/null")])

        // A step's action is looked up on the runners' own server first, which matters only off github.com.
        let steps = "{ steps: [{ uses: widget-org/setup-widget@v2, with: { widget-version: 2.x } }] }"
        #expect(p.prepare(try p.config(entries: [], apps: steps, extra: type("[apps]"))).keyUses().isEmpty)
        let ownServer = type("[apps]").replacingOccurrences(of: "appId: 1", with: "appId: 1\n    serverUrl: https://work.ghe.example")
        #expect(p.prepare(try p.config(entries: [], apps: steps, extra: ownServer)).keyUses().map(\.source) == [.file("/dev/null")])
    }

    // MARK: When prepare builds nothing

    @Test(arguments: [false, true])
    func withServeLockHeldByARunItBuildsNothingAndExits75(warmHoldBothSlots: Bool) async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let run = try #require({ if case .held(let held) = ServeLock.shared(root: p.root) { return held }; return nil }())
        let entries = warmHoldBothSlots ? [PrepareRig.entry("a"), PrepareRig.entry("b")] : [PrepareRig.entry("a")]

        let summary = try await p.prepare(try p.config(entries: entries)).run()

        #expect(summary == .init(left: 2))
        #expect(summary.exitCode == 75)
        #expect(rig.host.callCount("tart clone") == 0 && rig.host.callCount("tart list") == 0)
        for name in ["github", "apps"] {
            let line = warmHoldBothSlots
                ? "prepare: a sand run serves on this Mac and its warm runners hold both macOS slots, so \(name) is never built while it runs; stop it, run sand prepare, then start it again"
                : "prepare: a sand run serves on this Mac, so prepare builds nothing; it builds \(name) itself at an idle moment with a free macOS slot"
            #expect(rig.lines.count(line) == 1)
        }
        run.release()
    }

    @Test(arguments: [false, true])
    func withServeLockHeldByARunItSaysWhetherThatRunCanBuildALinuxImage(warmLeaveNoRoom: Bool) async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        try rig.serveUbuntu()
        let run = try #require({ if case .held(let held) = ServeLock.shared(root: p.root) { return held }; return nil }())
        let entries = (warmLeaveNoRoom ? ["u1", "u2"] : ["u1"]).map { PrepareRig.entry($0, caches: "[github]", guest: "linux", source: "noble") }
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(rig.toolsRoot) }, memory: { use: 12GB } }
            \(PrepareRig.sections(entries))
            """).path)
        var prepare = p.prepare(config)
        prepare.host = HostFacts(physicalMb: 65_536, cores: 16)

        let summary = try await prepare.run()

        #expect(summary.exitCode == 75)
        #expect(rig.host.callCount("tart clone") == 0)
        let line = warmLeaveNoRoom
            ? "prepare: a sand run serves on this Mac and its warm runners leave the builder of github for Ubuntu 24.04 no room in the host budget, so it is never built while it runs; stop it, run sand prepare, then start it again"
            : "prepare: a sand run serves on this Mac, so prepare builds nothing; it builds github for Ubuntu 24.04 itself at an idle moment with room in the host budget"
        #expect(rig.lines.count(line) == 1)
        run.release()
    }

    @Test func twoMacOSVMsRunningLeaveNoPlaceAndASuspendedOneDoesNotCount() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        rig.host.place("by-hand", running: true)
        rig.host.place("other-tool", running: true)
        let config = try p.config()

        let full = try await p.prepare(config).run()

        #expect(full == .init(left: 2) && full.exitCode == 75)
        #expect(rig.lines.count("prepare: 2 macOS VMs run on this Mac (by-hand and other-tool), so no builder can boot; stop one and run sand prepare again") == 1)
        #expect(rig.host.callCount("tart clone") == 0)

        rig.host.placeSuspended("other-tool")
        #expect(try await p.prepare(config).run() == .init(built: 2), "\(rig.lines.lines.suffix(20))")
    }

    // A Linux builder takes its memory in the host budget beside every VM that runs on this Mac, whoever started it.
    @Test func runningVMsThatLeaveALinuxBuilderNoMemoryStopPrepareBeforeIt() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let other = rig.tartHome.appendingPathComponent("vms/by-hand")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("{\"os\":\"linux\",\"memorySize\":4294967296,\"cpuCount\":2}".utf8).writeUnsynced(to: other.appendingPathComponent("config.json"))
        rig.host.place("by-hand", running: true)
        let p = PrepareRig(rig)
        let config = try p.config(entries: [PrepareRig.entry("l", caches: "[github]", guest: "linux", source: "noble")])
        var prepare = p.prepare(config)
        prepare.host = HostFacts(physicalMb: 10_240, cores: 8)

        let full = try await prepare.run()

        let need = MemoryText.describe(MemoryLimit.counted(4_096))
        let left = MemoryText.describe(8_192 - MemoryLimit.counted(4_096))
        #expect(full == .init(left: 1) && full.exitCode == 75)
        #expect(rig.lines.count("prepare: the VMs that run on this Mac (by-hand) leave \(left) of the host.memory budget, and a VM of noble needs \(need), so no builder can boot; stop one and run sand prepare again") == 1)
        #expect(rig.host.callCount("tart clone") == 0)

        rig.host.placeSuspended("by-hand")
        #expect(try await prepare.run() == .init(built: 1), "\(rig.lines.lines.suffix(20))")
        #expect(rig.lines.count("so no builder can boot") == 1)
    }

    // Only images that are missing or due are left, each with a line, not the ones already in place.
    @Test func aStopBeforeTheFactsBootsLeavesOnlyWhatIsMissingOrDue() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let config = try p.config()
        #expect(try await p.prepare(config).run() == .init(built: 2))
        try FileManager.default.removeItem(atPath: p.apps.image)
        try FileManager.default.removeItem(atPath: p.apps.lockFile)
        try rig.serve(rig.golden, macOS: nil)
        rig.host.place("by-hand", running: true)
        rig.host.place("other-tool", running: true)

        let summary = try await p.prepare(config).run()

        #expect(summary == .init(left: 1) && summary.exitCode == 75)
        #expect(rig.lines.count("prepare: tool cache apps macos-arm64 left: prepare stopped before it") == 1)
        #expect(rig.lines.count("2 macOS VMs run on this Mac") == 1)
        #expect(rig.lines.count("prepare: tool cache github macos-arm64 left") == 0)
    }

    @Test func aSecondPrepareSaysThatAnotherPrepareBuildsAndExits75() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let first = try #require({ if case .held(let held) = ServeLock.exclusive(root: p.root) { return held }; return nil }())

        let summary = try await p.prepare(try p.config()).run()

        #expect(summary == .init(left: 2) && summary.exitCode == 75)
        #expect(rig.lines.count("prepare: sand prepare (pid \(getpid())) is already building tool caches on this Mac, so this one builds nothing") == 1)
        #expect(rig.lines.count("a sand run serves") == 0)
        first.release()
    }

    @Test func twoWarmVMsAKilledRunLeftRunningAreNamedAsSandsOwn() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let warm = WarmRecords.directory(stateDirectory: p.stateDirectory)
        try StateFile.prepare(warm, privateParent: true)
        for vm in ["a-1", "b-1"] {
            try writeWarmRecord(warmRecord(vm: vm, name: "\(vm)-0a1b2"), in: warm)
            rig.host.place(vm, running: true)
        }

        let summary = try await p.prepare(try p.config(entries: [PrepareRig.entry("a"), PrepareRig.entry("b")])).run()

        #expect(summary == .init(left: 2) && summary.exitCode == 75)
        #expect(rig.lines.count("prepare: a-1 and b-1 are VMs a stopped sand run left running, so no builder can boot; sand destroy removes them, or the next sand run takes them over") == 1)
        #expect(rig.host.isRunning("a-1") && rig.host.isRunning("b-1"))
    }

    // MARK: A run that waits to serve

    @Test func aRunWaitingToServeStopsPrepareAfterTheBuildItIsRunning() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let (reached, gate) = holdAtFinish(rig)
        let prepare = p.prepare(try p.config())
        let running = Task { try await prepare.run() }
        try await waitUntil("the github build") { reached.get }
        #expect(ServeLock.holder(root: p.root)?.cache == "github")
        #expect(!ServeLock.runWaits(root: p.root))
        let want = try #require({ if case .held(let held) = ServeLock.shared(root: p.root, name: ServeLock.wantName) { return held }; return nil }())

        gate.set(true)
        let summary = try await running.value

        #expect(summary == .init(built: 1, left: 1) && summary.exitCode == 75)
        #expect(rig.lines.count("prepare: a sand run is waiting to serve, so prepare stops after tool cache github macos-arm64; stop sand and run sand prepare again to build the rest") == 1)
        #expect(!FileManager.default.fileExists(atPath: p.apps.lockFile))
        #expect(ServeLock.holder(root: p.root) == nil)
        want.release()
    }

    // MARK: A stopped prepare

    @Test func aStopKeepsTheNewImageAndRecordCancelsTheAttemptAndTheNextBuildPicksItUp() async throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=python"] = { call in
            guard call == 1 else {
                return succeeded("SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.15\n")
            }
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let config = try p.config(entries: [PrepareRig.entry("a", caches: "[github]")])
        let prepare = p.prepare(config)
        let running = Task { try await prepare.run() }
        try await waitUntil("the python step") { reached.get }

        running.cancel()
        _ = try await running.value

        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(record.writer == .prepare)
        #expect(rig.leftovers == [URL(fileURLWithPath: record.newImage).lastPathComponent])
        let attempt = try #require(ToolCacheAttempt.read(rig.directory))
        #expect(attempt.state == .cancelled && attempt.retryAt == nil && attempt.writer == .prepare)

        #expect(try await p.prepare(config).run() == .init(built: 1))
        #expect(rig.lines.count("tool cache build: picks up the build stopped part way at python on \(record.newImage)") == 1)
    }

    @Test(arguments: [ToolCacheWriter.prepare, .run, nil])
    func aRunningAttemptAKillLeftSettlesByItsWriter(writer: ToolCacheWriter?) async throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        var attempt = ToolCacheAttempt(image: rig.image, state: .running, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "python")
        attempt.writer = writer
        try attempt.write(rig.directory)
        let newImage = rig.files.newImage("0a1b2c3d")
        try Data("half".utf8).writeUnsynced(to: URL(fileURLWithPath: newImage))
        try ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, writer: writer, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: ToolCachePlatform.macOS.stem, majors: [26],
            newImage: newImage, stepsDone: ["prepare"], stepRunning: "python", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5400
        ).write(to: rig.files.buildRecord)
        rig.host.place(rig.builderVM, running: true)
        let environment = rig.environment()

        await ToolCacheLeftovers(root: rig.root, tart: environment.tart, attachment: .flockOnly, logger: environment.logger, now: environment.now)
            .clean(image: rig.image, listed: nil, keep: .matching(rig.spec.fingerprint))

        let settled = try #require(ToolCacheAttempt.read(rig.directory))
        if writer == .prepare {
            #expect(settled.state == .cancelled && settled.retryAt == nil && settled.failures == 0)
            #expect(settled.reason == "sand prepare stopped during the build")
        } else {
            #expect(settled.state == .failed && settled.retryAt == Date(timeIntervalSince1970: 1_000_600) && settled.failures == 1)
            #expect(settled.reason == "sand stopped during the build")
        }
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(FileManager.default.fileExists(atPath: newImage) && ToolCacheBuildRecord.read(rig.files.buildRecord) != nil)
    }

    // MARK: Doctor

    @Test func doctorSaysWhatAPrepareThatHoldsTheLockBuilds() throws {
        let rig = try CycleRig()
        let p = PrepareRig(rig)
        let held = try #require({ if case .held(let held) = ServeLock.exclusive(root: p.root, now: Date(timeIntervalSince1970: 1_000_000)) { return held }; return nil }())
        #expect(ToolCacheDoctor.preparing(try #require(ServeLock.holder(root: p.root))) == "sand prepare (pid \(getpid())) runs since 1970-01-12T13:46:40Z")
        held.update {
            $0.cache = "github"
            $0.image = rig.image
        }
        #expect(ToolCacheDoctor.preparing(try #require(ServeLock.holder(root: p.root))) == "sand prepare (pid \(getpid())) is building github macos-arm64 since 1970-01-12T13:46:40Z")
        held.release()
        #expect(ServeLock.holder(root: p.root) == nil)
    }
}
