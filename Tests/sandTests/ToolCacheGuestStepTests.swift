import Foundation
import Synchronization
import Testing
@testable import sand

private let summary = """
    SAND_TC mount=tools ok
    SAND_TC cache tools mounted=by-itself waited=2s tools=1 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0 env=0 commands=0
    SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 shadowed=0 failed=0
    SAND_TC folder tools /Users/runner/hostedtoolcache
    SAND_TC folder actions /Users/runner/actionarchivecache
    SAND_TC appended /Users/admin/.bash_profile

    """

/// An image file of whole sectors, which a VM can take as a raw disk.
private func makeImage(_ name: String = "tool-cache.img", in folder: URL? = nil) throws -> String {
    let image = try (folder ?? TemporaryFolders.make("images")).appendingPathComponent(name).path
    try Data(count: 2_048).writeUnsynced(to: URL(fileURLWithPath: image))
    return image
}

/// A warm runner over the fake host, with a Tart home, an image and a log.
private struct WarmStep {
    let tartHome: URL
    let image: String
    let lines: LogLines
    let log = EventLog()
    let host: FakeVMHost

    init(grows: String = "SAND_TC disk unchanged\n") throws {
        tartHome = try TemporaryFolders.make("tart")
        image = try makeImage()
        lines = try LogLines()
        host = FakeVMHost(vmName: "slot", tartHome: tartHome, log: log)
        host.onExec("echo pre") { [log] _ in
            log.append("preRun")
            return succeeded()
        }
        host.onStart("job.sh") { [log] _ in
            log.append("job")
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        host.onExec("grow_root") { [log] _ in
            log.append("grow step")
            return succeeded(grows)
        }
    }

    func onStep(_ answer: @escaping @Sendable () throws -> ProcessResult) {
        host.onExec("SAND_TC_ROOT") { [log] _ in
            log.append("tool cache step")
            return try answer()
        }
    }

    func run(guest: String? = nil, image: String? = nil) async throws {
        try await makeRunner(
            host: host, provisionerRun: "./job.sh", preRun: "echo pre", logLevel: .debug, logSink: lines.sink,
            guest: guest, toolCache: .handMade(image ?? self.image)
        ).run()
    }

    var stepCommands: [String] {
        host.execCommands.filter { $0.contains("SAND_TC_ROOT") }
    }
}

/// One VM's clone and boot through VMLifecycle, with a facts store and the image's key, so what a boot shows about
/// the image is kept for the next.
private struct BootRig {
    let tartHome: URL
    let images: URL
    let lines: LogLines
    let host: FakeVMHost
    let facts: ImageFactsStore
    let refusals = ToolCacheRefusals()
    let leftOut = ToolCacheSaidOnce()
    let key: String
    let guest: String

    init(guest: String = "macos") throws {
        self.guest = guest
        tartHome = try TemporaryFolders.make("tart")
        images = try TemporaryFolders.make("images")
        lines = try LogLines()
        host = FakeVMHost(vmName: "slot", tartHome: tartHome)
        let golden = tartHome.appendingPathComponent("vms/golden")
        try FileManager.default.createDirectory(at: golden, withIntermediateDirectories: true)
        try Data(#"{"os": "\#(guest == "linux" ? "linux" : "darwin")"}"#.utf8).writeUnsynced(to: golden.appendingPathComponent("config.json"))
        facts = ImageFactsStore(directory: try TemporaryFolders.make("facts"), sandVersion: "1")
        key = try #require(ImageFactsStore.key(for: .init(type: .local, image: nil, name: "golden"), detector: GuestOSDetector(tartHome: tartHome)))
    }

    func image(_ name: String) throws -> String {
        try makeImage("\(name).img", in: images)
    }

    // What the next VM of the image would attach, into a fresh Tart folder as tart clone would make it.
    func prepare(_ caches: [Config.ToolCache], facts: ImageFacts? = nil, disk: ToolCacheDisk? = nil, logger: Logger = Logger(label: "test", minimumLevel: .critical)) throws -> [String] {
        let folder = tartHome.appendingPathComponent("vms/slot")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (disk ?? self.disk).prepare(vm: "slot", config: lifecycle(caches).config.vm, facts: facts, logger: logger).map(\.name)
    }

    func clone(_ name: String, image: String) -> String {
        ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome)).clonePath(vm: "slot", name: name, image: image)
    }

    var disk: ToolCacheDisk {
        ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome), refusals: refusals, hostOSBuild: "25A1", leftOut: leftOut)
    }

    func lifecycle(_ caches: [Config.ToolCache], listed: Bool = true) -> VMLifecycle {
        makeLifecycle(
            host: host, control: RunnerControl(), guest: guest, toolCaches: caches, listed: listed, disk: disk,
            runnerCache: RunnerCache(facts: facts), logger: Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
        )
    }

    @discardableResult
    func boot(_ caches: [Config.ToolCache], listed: Bool = true) async throws -> BootOutcome {
        let lifecycle = lifecycle(caches, listed: listed)
        let attachments = try await lifecycle.cloneFresh(name: "slot", deleteLeftover: true)
        let outcome = try await lifecycle.boot(name: "slot", attachments: attachments)
        if case .ready = outcome {
            try await lifecycle.tart.stop(name: "slot")
        }
        return outcome
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheGuestStepTests {
    @Test func theGrowStepThenTheFixedScriptRunOnceSSHAnswersAndBeforePreRun() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run()

        let order = ["tart run slot", "grow step", "tool cache step", "preRun", "job"].map { w.log.first($0) }
        #expect(order.allSatisfy { $0 != nil })
        #expect(order.compactMap { $0 } == order.compactMap { $0 }.sorted())
        let escaped = ToolCacheGuest.command([.init(name: "tools", entries: nil)]).replacingOccurrences(of: "'", with: "'\"'\"'")
        #expect(w.stepCommands == ["/bin/bash -lc '\(escaped)'"])
    }

    @Test func whatTheStepLinkedIsLoggedPerCacheAndAsATotal() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("SAND_TC note tool cache: python skipped: sudo -n does not work for this user\n" + summary) }

        try await w.run()

        #expect(w.lines.count("[info] host.slot VM slot tool cache tools: tools 1, python 1, frameworks 1, actions 1, kept 0, shadowed 0, failed 0") == 1)
        #expect(w.lines.count("[debug] host.slot VM slot tool cache tools volume: mounted=by-itself waited=2s") == 1)
        #expect(w.lines.count("[info] host.slot VM slot tool cache linked: tools 1, python 1, frameworks 1, actions 1, kept 0, shadowed 0, failed 0 (") == 1)
        #expect(w.lines.count("[info] host.slot VM slot tool cache folders: tools /Users/runner/hostedtoolcache, actions /Users/runner/actionarchivecache; exports appended to /Users/admin/.bash_profile") == 1)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache: python skipped: sudo -n does not work for this user") == 1)
        #expect(w.lines.count("exported") == 0)
    }

    @Test func whatACacheExportsIsLogged() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary.replacingOccurrences(of: "env=0 commands=0", with: "env=2 commands=1") + "SAND_TC note tool cache tools: command dotnet is hidden by /usr/local/bin/dotnet; jobs run that one unless they use a setup step\n") }

        try await w.run()

        #expect(w.lines.count("[info] host.slot VM slot tool cache tools: exported 2 variables and 1 commands") == 1)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache tools: command dotnet is hidden by /usr/local/bin/dotnet; jobs run that one unless they use a setup step") == 1)
    }

    @Test func entriesThatCouldNotBeLinkedAreAWarning() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=2\n") }

        try await w.run()

        #expect(w.lines.count("[warning] host.slot VM slot tool cache: 2 entries could not be linked; those download as before") == 1)
    }

    @Test func aCacheTheGuestCannotUseIsOneWarningAndTheJobStillRuns() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("SAND_TC cache tools unavailable no-marker /Volumes/SandToolCache-tools has no .sand-tool-cache file\nSAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0\n") }

        // stopAfter 1: a run that failed or charged a backoff would end run() with an error.
        try await w.run()

        #expect(w.log.first("job") != nil)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache tools is not available for this job: the volume SandToolCache-tools has no .sand-tool-cache file, so it is not a disk sand prepared; setup actions download as before") == 1)
        #expect(w.lines.lines.filter { $0.contains("[warning]") && $0.contains("tool cache") }.count == 1)
    }

    @Test func aFailingStepIsOneWarningWithItsReasonAndTheJobStillRuns() async throws {
        let w = try WarmStep()
        w.onStep {
            throw ProcessRunnerError.failed(exitCode: 6, stdout: "", stderr: "the folder /Users/runner/hostedtoolcache cannot be made or written to\n", command: ["ssh"])
        }

        try await w.run()

        #expect(w.log.first("job") != nil)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache is not available for this job: the guest's tool cache or action archive folder cannot be made or written to (the folder /Users/runner/hostedtoolcache cannot be made or written to); setup actions download as before") == 1)
    }

    @Test func aStepThatPrintsNoSummaryIsOneWarning() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("") }

        try await w.run()

        #expect(w.lines.count("[warning] host.slot VM slot tool cache is not available for this job: the guest step printed no summary; setup actions download as before") == 1)
        #expect(w.log.first("job") != nil)
    }

    @Test func aStepThatACancelledBootStopsIsNoWarning() async throws {
        let w = try WarmStep()
        w.onStep { throw CancellationError() }

        try await w.run()

        #expect(w.lines.lines.filter { $0.contains("[warning]") && $0.contains("tool cache") }.isEmpty)
        #expect(w.lines.count("[debug] host.slot VM slot tool cache step stopped: the boot was cancelled") == 1)
    }

    @Test func aGuestThatGrowsItsDiskOrCannotIsLogged() async throws {
        for (said, line) in [
            ("SAND_TC disk grew disk2s2 from=44100000000 to=114100000000\n", "[info] host.slot VM slot grew its disk: disk2s2 from 44.1 GB to 114.1 GB ("),
            ("SAND_TC disk note sudo -n does not work\n", "[warning] host.slot VM slot keeps its image's disk size: sudo -n does not work"),
        ] {
            let w = try WarmStep(grows: said)
            w.onStep { succeeded(summary) }

            try await w.run()

            #expect(w.lines.count(line) == 1)
        }
    }

    @Test func aLinuxGuestOfAnImageNoBootHasShownGetsNoStep() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run(guest: "linux")

        #expect(w.stepCommands.isEmpty)
        #expect(w.log.first("grow step") == nil)
        #expect(w.lines.count("tool cache") == 1)
        #expect(w.lines.count("[debug] host.slot VM slot: sand does not know yet which Linux image ") == 1)
    }

    @Test func aVMThatBootsWithoutTheCloneGetsNoStep() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run(image: w.image + ".missing")

        #expect(w.stepCommands.isEmpty)
        #expect(w.log.first("grow step") == nil)
        #expect(w.log.first("job") != nil)
    }

    @Test func anOnDemandVMRunsTheStepBeforeItsRunner() async throws {
        let tartHome = try TemporaryFolders.make("tart")
        let f = try await OnDemandFixture(tartHome: tartHome, toolCache: .handMade(try makeImage()))
        f.host.onExec("SAND_TC_ROOT") { [log = f.log] _ in
            log.append("tool cache step")
            return succeeded(summary)
        }

        try await f.startListening()

        let step = try f.index("tool cache step")
        #expect(try f.index("tart run \(OnDemandFixture.vm)") < step)
        #expect(step < (try f.index("run.sh started")))
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
    }

    // MARK: Several caches on one VM

    @Test func eachCacheGetsAClonePassedToTartInTheVMsOrderAndNamedInTheStep() async throws {
        let r = try BootRig()
        let github = Config.ToolCache.handMade(try r.image("github"), name: "github")
        let dotnet = Config.ToolCache(name: "dotnet", definition: .init(env: ["DOTNET_ROOT": "${volume}/dotnet"], commands: ["dotnet": "${volume}/dotnet/dotnet"], image: try r.image("dotnet")), image: try r.image("dotnet"))

        try await r.boot([dotnet, github])

        let clones = [r.clone("dotnet", image: dotnet.image), r.clone("github", image: github.image)]
        #expect(r.host.runArguments("slot")?.suffix(4) == ["--disk", "\(clones[0]):sync=none", "--disk", "\(clones[1]):sync=none"])
        let step = try #require(r.host.execCommands.first { $0.contains("SAND_TC_ROOT") })
        #expect(step.contains("set -- '\"'\"'cache'\"'\"' '\"'\"'dotnet'\"'\"' '\"'\"'all'\"'\"' '\"'\"'env'\"'\"' '\"'\"'DOTNET_ROOT'\"'\"'"))
        #expect(step.contains("'\"'\"'cache'\"'\"' '\"'\"'github'\"'\"' '\"'\"'all'\"'\"'"))
    }

    @Test func aRefusalThatNamesOneCloneStartsAgainWithoutOnlyThatOne() async throws {
        let r = try BootRig()
        let a = Config.ToolCache.handMade(try r.image("a"), name: "a")
        let b = Config.ToolCache.handMade(try r.image("b"), name: "b")
        let refused = r.clone("b", image: b.image)
        r.host.endTartRun(stderr: "Error: disk \(refused) seems to be already in use") { $0.contains("\(refused):sync=none") }

        let outcome = try await r.boot([a, b])

        guard case .ready = outcome else {
            Issue.record("expected the VM to boot, got \(outcome)")
            return
        }
        #expect(r.host.runCount("slot") == 2)
        #expect(r.host.runArguments("slot")?.suffix(2) == ["--disk", "\(r.clone("a", image: a.image)):sync=none"])
        #expect(r.lines.count("[warning] host.slot VM slot boots without the tool cache b: tart run ended before the VM was ready with \(refused) attached (") == 1)
        #expect(r.refusals.contains(b.image, stamp: try #require(ToolCacheDisk.stamp(of: b.image))))
        #expect(!r.refusals.contains(a.image, stamp: try #require(ToolCacheDisk.stamp(of: a.image))))
    }

    @Test func aRefusalThatNamesNoCloneStartsAgainWithoutAllAndLaterBootsTryOneSuspectAtATime() async throws {
        let r = try BootRig()
        let a = Config.ToolCache.handMade(try r.image("a"), name: "a")
        let b = Config.ToolCache.handMade(try r.image("b"), name: "b")
        let c = Config.ToolCache.handMade(try r.image("c"), name: "c")
        r.host.endTartRun(stderr: "Error: Internal Virtualization error") { $0.contains("--disk") && $0.filter { $0 == "--disk" }.count == 2 }

        try await r.boot([a, b])

        #expect(r.host.runCount("slot") == 2)
        #expect(r.host.runArguments("slot")?.contains("--disk") == false)
        #expect(r.lines.count("[warning] host.slot VM slot boots without the tool caches a, b: tart run ended before the VM was ready with ") == 1)
        #expect(r.lines.count("Tart refused to start with them attached and did not say which it refused") == 1)
        #expect(r.refusals.isSuspect(a.image, stamp: try #require(ToolCacheDisk.stamp(of: a.image))))

        #expect(try r.prepare([a, b, c]) == ["a", "c"])

        try await r.boot([a])
        #expect(!r.refusals.isSuspect(a.image, stamp: try #require(ToolCacheDisk.stamp(of: a.image))))
        #expect(try r.prepare([a, b, c]) == ["a", "b", "c"])
    }

    // MARK: What a boot keeps about the image

    @Test func aVolumeThatDidNotMountIsKeptAgainstTheImageAndLaterBootsLeaveThatCacheOff() async throws {
        let r = try BootRig()
        let a = Config.ToolCache.handMade(try r.image("a"), name: "a")
        let b = Config.ToolCache.handMade(try r.image("b"), name: "b")
        r.host.onExec("grow_root") { _ in succeeded("SAND_TC disk note sudo -n does not work\n") }
        r.host.onExec("SAND_TC_ROOT") { _ in
            succeeded("""
                SAND_TC mount=a ok
                SAND_TC mount=b failed: Volume on disk5s1 failed to mount
                SAND_TC cache b unavailable not-mounted SandToolCache-b did not appear within 30s, and diskutil mount did not mount it
                SAND_TC cache a mounted=by-itself waited=0s tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=0 commands=0
                SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0

                """)
        }

        try await r.boot([a, b])

        #expect(r.lines.count("[warning] host.slot VM slot: the tool cache b (\(b.image)) did not mount in image golden (Volume on disk5s1 failed to mount); this image boots without it until the image, the cache or this Mac's macOS changes") == 1)
        let facts = try #require(r.facts.load(r.key))
        #expect(facts.grow == "sudo -n does not work")
        #expect(facts.toolCacheMount?[a.image]?.result == "ok")
        #expect(facts.toolCacheMount?[b.image]?.result == "Volume on disk5s1 failed to mount")
        #expect(facts.toolCacheMount?[b.image]?.hostOSBuild == "25A1")

        #expect(try r.prepare([a, b], facts: facts, logger: Logger(label: "host.slot", minimumLevel: .debug, sink: r.lines.sink)) == ["a"])
        #expect(r.lines.count("[debug] host.slot VM slot boots without the tool cache b: it did not mount in image golden (Volume on disk5s1 failed to mount), and neither that image, the cache nor this Mac's macOS has changed since") == 1)
        let afterUpdate = ToolCacheDisk(detector: GuestOSDetector(tartHome: r.tartHome), refusals: r.refusals, hostOSBuild: "25B2")
        #expect(try r.prepare([a, b], facts: facts, disk: afterUpdate) == ["a", "b"])
        try Data(count: 2_560).writeUnsynced(to: URL(fileURLWithPath: b.image))
        #expect(try r.prepare([a, b], facts: facts) == ["a", "b"])
    }

    @Test func versionsAGuestLeavesOutAreSaidAtInfoOncePerImageAndCacheImageAndAtDebugAfter() async throws {
        let r = try BootRig()
        let a = Config.ToolCache.handMade(try r.image("a"), name: "a")
        r.host.onExec("SAND_TC_ROOT") { _ in
            succeeded("""
                SAND_TC note tool cache a left out for macOS 14.7.2: Ruby 3.4.7 (needs 15.0)
                SAND_TC cache a mounted=by-itself waited=0s tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=0 commands=0
                SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0

                """)
        }
        let line = "host.slot VM slot tool cache a left out for macOS 14.7.2: Ruby 3.4.7 (needs 15.0)"

        try await r.boot([a])
        try await r.boot([a])
        #expect(r.lines.count("[info] \(line)") == 1)
        #expect(r.lines.count("[debug] \(line)") == 1)
        #expect(r.lines.count("[warning] \(line)") == 0)

        try Data(count: 2_560).writeUnsynced(to: URL(fileURLWithPath: a.image))
        try await r.boot([a])
        #expect(r.lines.count("[info] \(line)") == 2)
    }

    @Test func aLinuxGuestGetsItsClonesCachedNoGrowStepTheLinuxStepAndItsMountsKeptInTheFacts() async throws {
        let r = try BootRig(guest: "linux")
        _ = r.facts.update(r.key) { $0 = ImageFacts(os: "ubuntu 24.04", sudo: true) }
        let uuids = ["5d1e8a52-93a0-4f1b-b6c4-0e7d2f9a1c33", "a7c2e4f6-1b3d-4e5f-8a9b-0c1d2e3f4a5b"]
        var caches: [Config.ToolCache] = []
        for (name, uuid) in zip(["a", "b"], uuids) {
            let cache = Config.ToolCache.built(r.images.appendingPathComponent("\(name)/macos-arm64.img").path, name: name)
            let image = try #require(cache.image(for: .ubuntu("24.04")))
            try FileManager.default.createDirectory(atPath: (image as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(count: 2_048).writeUnsynced(to: URL(fileURLWithPath: image))
            let stamp = try #require(ToolCacheDisk.stamp(of: image))
            var lock = ToolCacheLock(
                fingerprint: "f", contentKey: "c", image: .init(inode: stamp.inode, bytes: stamp.size), builtAt: Date(), checkedAt: Date(),
                writer: .init(pid: 1, config: nil), builder: .init(source: "golden", vm: "b"), defaults: .init(value: "github"),
                tools: [], removed: [], skipped: [], actions: .init(release: nil, removed: [], added: [], skipped: [])
            )
            lock.uuid = uuid
            try lock.write(to: ToolCacheFiles(image: image).lockFile)
            caches.append(cache)
        }
        let images = try caches.map { try #require($0.image(for: .ubuntu("24.04"))) }
        r.host.onExec("grow_root") { _ in succeeded("SAND_TC disk unchanged\n") }
        r.host.onExec("SAND_TC_ROOT") { _ in
            succeeded("""
                SAND_TC mount=a ok
                SAND_TC mount=b failed: mount: /mnt/sand-tool-cache/b: wrong fs type, bad option, bad superblock on /dev/vdc
                SAND_TC cache b unavailable not-mounted the disk with the UUID \(uuids[1]) did not mount at /mnt/sand-tool-cache/b
                SAND_TC cache a mounted=uuid waited=0s tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0 env=0 commands=0
                SAND_TC linked tools=0 python=0 frameworks=0 actions=0 kept=0 shadowed=0 failed=0

                """)
        }

        try await r.boot(caches)

        let clones = zip(caches, images).map { r.clone($0.name, image: $1) }
        #expect(r.host.runArguments("slot")?.suffix(4) == ["--disk", "\(clones[0]):sync=none,caching=cached", "--disk", "\(clones[1]):sync=none,caching=cached"])
        #expect(!r.host.execCommands.contains { $0.contains("grow_root") })
        let step = try #require(r.host.execCommands.first { $0.contains("SAND_TC_ROOT") })
        #expect(step.contains("'\"'\"'uuid'\"'\"' '\"'\"'\(uuids[0])'\"'\"'"))
        #expect(step.contains("/dev/disk/by-uuid/") && !step.contains("diskutil"))
        let facts = try #require(r.facts.load(r.key))
        #expect(facts.grow == nil)
        #expect(facts.toolCacheMount?[images[0]]?.result == "ok")
        #expect(facts.toolCacheMount?[images[1]]?.result == "mount: /mnt/sand-tool-cache/b: wrong fs type, bad option, bad superblock on /dev/vdc")
        #expect(r.lines.count("[warning] host.slot VM slot: the tool cache b (\(images[1])) did not mount in image golden (mount: /mnt/sand-tool-cache/b: wrong fs type, bad option, bad superblock on /dev/vdc); this image boots without it until the image, the cache or this Mac's macOS changes") == 1)
        #expect(try r.prepare(caches, facts: facts) == ["a"])
    }

    @Test func aGuestThatGrowsKeepsOkInTheFacts() async throws {
        let r = try BootRig()
        r.host.onExec("grow_root") { _ in succeeded("SAND_TC disk grew disk2s2 from=1 to=2\n") }

        try await r.boot([.handMade(try r.image("a"), name: "a")])

        #expect(r.facts.load(r.key)?.grow == "ok")
    }
}
