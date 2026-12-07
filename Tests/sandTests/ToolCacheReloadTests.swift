import Foundation
import Testing
@testable import sand

/// A reload over a real build: the controller, a drain and the reload's view of the builds, with the config file as
/// the test sets it, logging into the rig's lines.
private final class Reload: Sendable {
    let file: FakeConfigFile
    let checker = FakeChecker()
    let drain: Drain
    let manual = ManualDemandClock()
    let controller: ReloadController

    init(_ rig: CycleRig, builds: ToolCacheBuilds, running: String) async {
        file = FakeConfigFile(running)
        drain = Drain(handles: [], builds: builds)
        controller = ReloadController(
            running: ReloadSamples.snapshot(running), watch: true, read: file.read, checker: checker, launchPath: "/usr/local/bin/sand", program: nil,
            adopted: { _ in }, clock: manual.clock, sleep: { _ in }, logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: rig.lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false, builds: ToolCacheReloadBuilds(builds: builds, only: [], guest: { $0.guestOverride }))
    }

    // A SIGHUP after the file changed, which reloads with no settle of the watch between.
    func change(to yaml: String) async {
        file.set(yaml)
        _ = await controller.handle(.hangup)
    }

    func tick(after duration: Duration = .seconds(5)) async {
        manual.advance(by: duration)
        _ = await controller.handle(.tick)
    }
}

/// Script entries that take the rig's github image, one VM each on a type of its own, booting the image the builder
/// boots from.
private func config(_ rig: CycleRig, warm: Int, source: String = "golden", toolCaches: String = "", stopAfter: Bool = false) -> String {
    let types = (1...warm).map { index in
        "  - { name: r\(index)-vm, vm: { source: { type: local, name: \(source) }, guest: macos, toolCaches: [github] }\(stopAfter && index == 1 ? ", stopAfter: 3" : "") }"
    }
    let entries = (1...warm).map { "  - { name: r\($0), runnerType: r\($0)-vm, run: ./job.sh }" }
    return "\(rig.hostCaches)\n\(toolCaches)runnerTypes:\n\(types.joined(separator: "\n"))\nscript:\n\(entries.joined(separator: "\n"))\n"
}

private func job(_ id: Int) -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci", labels: ["self-hosted", "macos-27"], runnerGroupId: nil,
        runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

private typealias Placed = ToolCacheSuspendBuildTests.Placed

/// A build placed in a free slot whose first tool step runs until the gate opens, and the moment it may be suspended.
private func placedBuild(_ build: SuspendBuild, suspendable: Bool = true) async throws -> (placed: Placed, gate: Box<Bool>) {
    let rig = build.rig
    let (reached, gate) = build.holdFirstTool()
    let placed = try Placed(build)
    await placed.builds.start()
    try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
    await placed.pass()
    await placed.pass(after: .seconds(300))
    try await waitUntil("the step runs") {
        guard reached.get, let control = await placed.builds.control(rig.image) else {
            return false
        }
        return !suspendable || control.blocker == nil
    }
    return (placed, gate)
}

// A builder left suspended by an earlier sand, with the build record that claims it, of an image sand knows.
private func leaveSuspended(_ build: SuspendBuild) async throws {
    if case .held(let held) = ToolCacheGuard.acquire(root: build.rig.root, image: build.rig.image) {
        held.release()
    }
    let (reached, gate) = build.holdFirstTool()
    let control = ToolCacheSuspendControl()
    let task = build.build(control)
    try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
    guard case .suspended = await control.requestSuspend() else {
        Issue.record("the builder was not suspended")
        return
    }
    task.cancel()
    _ = try? await task.value
    gate.set(true)
}

private func attempt(_ rig: CycleRig) -> ToolCacheAttempt? {
    ToolCacheAttempt.read(ToolCacheGuard.directory(root: rig.root, image: rig.image))
}

private let stoppingForWarm = "[info] sand.reload reload: stopping the tool cache build of github part way, because the new config's warm runners need its macOS slot; its new image and build record stay, so sand prepare or a later idle moment picks it up"

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheReloadTests {
    // MARK: What the new config wants

    @Test func theNewConfigWantsABuildOnlyWithItsImageItsFingerprintAndTheImageItIsBuiltFromServed() async throws {
        let rig = try CycleRig()
        try rig.serve(.init(type: .local, image: nil, name: "silver"), macOS: "26.1")
        let builds = ToolCacheReloadBuilds(builds: rig.builds(), only: [], guest: { $0.guestOverride })
        let running = try Config.load(data: Data(config(rig, warm: 1).utf8))
        let target = try #require(ToolCacheBuilds.targets(config: running, only: [], guest: { $0.guestOverride }, token: { _ in nil }).first)
        #expect(target.image == rig.image && target.spec.fingerprint == rig.spec.fingerprint)
        let build = ToolCacheBuilds.InSlot(
            image: rig.image, name: "github", fingerprint: rig.spec.fingerprint, base: "golden", running: 0, limit: 5_400, suspended: false, suspending: false, blocker: nil
        )
        func unwanted(_ yaml: String) throws -> String? {
            builds.unwanted(build, by: try Config.load(data: Data(yaml.utf8)))
        }

        #expect(try unwanted(config(rig, warm: 2, stopAfter: true)) == nil)
        #expect(try unwanted(config(rig, warm: 1).replacingOccurrences(of: "toolCaches: [github]", with: "toolCaches: []")) == "the new config no longer uses it")
        #expect(try unwanted(config(rig, warm: 1, toolCaches: "toolCaches: { github: { tools: { remove: { go: [\"*\"] } } } }\n")) == "the new config changes what it holds")
        #expect(try unwanted(config(rig, warm: 1, source: "silver")) == "the new config no longer serves the image it is built from")
        #expect(builds.warmLeavesNoPlace(nil, by: try Config.load(data: Data(config(rig, warm: 2).utf8))))
        #expect(!builds.warmLeavesNoPlace(build, by: try Config.load(data: Data(config(rig, warm: 1).utf8))))
    }

    // The host-budget form for a Linux build: the warm VMs the new config keeps leave its builder no memory.
    @Test func aLinuxBuildsPlaceIsGoneWhenTheNewConfigsWarmVMsLeaveItsBuilderNoMemory() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let builds = ToolCacheReloadBuilds(builds: rig.builds(), only: [], guest: { $0.guestOverride }, detector: detector, facts: rig.facts, host: HostFacts(physicalMb: 65_536, cores: 16))
        func linux(warm: Int) throws -> Config {
            let types = (1...warm).map { "  - { name: u\($0)-vm, vm: { source: { type: local, name: noble }, guest: linux, toolCaches: [github] } }" }
            let entries = (1...warm).map { "  - { name: u\($0), runnerType: u\($0)-vm, run: ./job.sh }" }
            return try Config.load(data: Data("host: { caches: { tools: \(rig.toolsRoot) }, memory: { use: 12GB } }\nrunnerTypes:\n\(types.joined(separator: "\n"))\nscript:\n\(entries.joined(separator: "\n"))\n".utf8))
        }
        var build = ToolCacheBuilds.InSlot(
            image: rig.ubuntuImage, name: "github", fingerprint: rig.ubuntuSpec.fingerprint, base: "noble", running: 0, limit: 5_400, suspended: false, suspending: false,
            blocker: ToolCacheBuildPlacer.noSuspension
        )
        build.platform = .ubuntu("24.04")

        #expect(builds.unwanted(build, by: try linux(warm: 1)) == nil)
        #expect(!builds.warmLeavesNoPlace(build, by: try linux(warm: 1)))
        #expect(builds.warmLeavesNoPlace(build, by: try linux(warm: 2)))
    }

    // A Linux builder an earlier sand left suspended is stopped part way only when the new config's warm VMs leave it
    // no room, and its new image and record stay for the next build.
    @Test func aLinuxBuilderLeftSuspendedIsStoppedWhenTheNewConfigsWarmVMsLeaveItNoMemory() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let files = ToolCacheFiles(image: rig.ubuntuImage)
        let newImage = files.newImage("x")
        try Data().writeUnsynced(to: URL(fileURLWithPath: newImage))
        let builder = ToolCacheBuildSpec.builderVM(image: rig.ubuntuImage)
        var record = ToolCacheBuildRecord(
            fingerprint: rig.ubuntuSpec.fingerprint, contentKey: "k", builderVM: builder, base: "noble", platform: "linux-arm64-ubuntu24.04", majors: [],
            newImage: newImage, stepsDone: ["prepare"], stepRunning: "tool 1", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        record.suspended = true
        try record.write(to: files.buildRecord)
        rig.host.placeSuspended(builder)
        let all = ToolCacheBuilds(targets: [rig.target, rig.ubuntuTarget], environment: rig.environment(), root: rig.root)
        let builds = ToolCacheReloadBuilds(
            builds: all, only: [], guest: { $0.guestOverride }, detector: GuestOSDetector(tartHome: rig.tartHome), facts: rig.facts, host: HostFacts(physicalMb: 65_536, cores: 16)
        )
        func linux(warm: Int) throws -> Config {
            let types = (1...warm).map { "  - { name: u\($0)-vm, vm: { source: { type: local, name: noble }, guest: linux, toolCaches: [github] } }" }
            let entries = (1...warm).map { "  - { name: u\($0), runnerType: u\($0)-vm, run: ./job.sh }" }
            return try Config.load(data: Data("host: { caches: { tools: \(rig.toolsRoot) }, memory: { use: 12GB } }\nrunnerTypes:\n\(types.joined(separator: "\n"))\nscript:\n\(entries.joined(separator: "\n"))\n".utf8))
        }

        #expect(await builds.stopSuspended(leavingNoPlace: try linux(warm: 1)).isEmpty)
        #expect(rig.host.isListed(builder))

        #expect(await builds.stopSuspended(leavingNoPlace: try linux(warm: 2)) == [.init(name: "github", platform: .ubuntu("24.04"))])
        #expect(!rig.host.isListed(builder))
        #expect(ToolCacheBuildRecord.read(files.buildRecord)?.suspended == false)
        #expect(FileManager.default.fileExists(atPath: newImage))
    }

    // MARK: A reload during a build

    @Test func aReloadSuspendsAWantedBuildDrainsAtOnceAndTheNewProcessResumesIt() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, gate) = try await placedBuild(build)
        let running = config(rig, warm: 1)
        let reload = await Reload(rig, builds: placed.builds, running: running)
        #expect(await placed.builds.inSlot()?.base == "golden")

        await reload.change(to: config(rig, warm: 1, stopAfter: true))

        try await waitUntil("the drain") { rig.lines.count("draining for reload: no new jobs; 0 running jobs finish first") == 1 }
        #expect(await reload.controller.isDraining)
        #expect(await placed.builds.inSlot() == nil)
        #expect(rig.host.isSuspended(rig.builderVM))
        let record = try #require(build.record)
        #expect(record.suspended && record.stepRunning == "tool 1")
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(attempt(rig)?.state == .cancelled)
        #expect(rig.lines.count("[info] sand.reload reload: suspending the tool cache build of github, which the new config still wants as it is; the new process resumes it") == 1)
        #expect(rig.lines.count("stays suspended with") == 1)

        // The new process finds the suspended builder by its record, and resumes it at its first idle pass.
        gate.set(true)
        let next = try Placed(build)
        await next.builds.start()
        try await waitUntil("the host work") { await next.builds.readyImages.count == 1 }
        #expect(rig.lines.count("is due: its build was suspended part way") == 1)
        await next.pass()
        try await waitUntil("the build to end") { FileManager.default.fileExists(atPath: rig.image) }
        #expect(rig.host.callCount("tart clone") == 1)
        #expect(rig.lines.count("tool cache build of github resumed after ") == 1)
    }

    // The new process could never resume a suspended builder while its warm runners hold both slots.
    @Test(arguments: [true, false])
    func aReloadWhoseWarmRunnersNeedBothSlotsStopsAWantedBuildPartWay(suspendable: Bool) async throws {
        let rig = try CycleRig()
        let build = suspendable ? SuspendBuild(rig) : SuspendBuild(rig, verdict: .unavailable("a suspend failed: SuspendFailed"))
        let (placed, _) = try await placedBuild(build, suspendable: suspendable)
        let reload = await Reload(rig, builds: placed.builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: 2))

        #expect(await reload.controller.isDraining)
        #expect(await placed.builds.inSlot() == nil)
        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(build.record)
        #expect(record.stepRunning == "tool 1" && !record.suspended)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(attempt(rig)?.state == .cancelled && attempt(rig)?.retryAt == nil)
        #expect(rig.host.callCount("tart suspend") == 0)
        #expect(rig.lines.count(stoppingForWarm) == 1)
        #expect(rig.lines.count("reload: suspending") == 0)
        #expect(rig.lines.count("draining for reload") == 1)
    }

    // A builder already suspended for a job goes with its saved state, since the new process could never resume it.
    @Test(arguments: [1, 2])
    func aReloadStopsABuildSuspendedForAJobOnlyWhenTheNewConfigsWarmRunnersNeedBothSlots(warm: Int) async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, gate) = try await placedBuild(build)
        defer { gate.set(true) }
        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("the suspend") { await placed.slots.holders().isEmpty }
        let share = try #require(build.record?.share)
        let reload = await Reload(rig, builds: placed.builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: warm, stopAfter: true))

        #expect(await reload.controller.isDraining)
        let record = try #require(build.record)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(record.stepRunning == "tool 1")
        if warm == 2 {
            #expect(!rig.host.isListed(rig.builderVM))
            #expect(!record.suspended)
            #expect(!FileManager.default.fileExists(atPath: share))
            #expect(attempt(rig)?.state == .cancelled && attempt(rig)?.retryAt == nil)
            #expect(rig.lines.count(stoppingForWarm) == 1)
        } else {
            #expect(rig.host.isSuspended(rig.builderVM))
            #expect(record.suspended)
            #expect(FileManager.default.fileExists(atPath: share))
            #expect(rig.lines.count("[info] sand.reload reload: the tool cache build of github is suspended, and the new config still wants it as it is; the new process resumes it") == 1)
            #expect(rig.lines.count("reload: stopping") == 0)
        }
    }

    // Cutting tart suspend short could delete a builder whose saved state Tart is still writing.
    @Test func aSuspendUnderWayWhenTheReloadComesIsLetFinishAndTheBuildIsThenStoppedPartWay() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, gate) = try await placedBuild(build)
        defer { gate.set(true) }
        let saving = Box(false)
        let saved = Latch()
        rig.host.onTart("suspend") { _ in
            saving.set(true)
            await saved.wait()
        }
        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("tart suspend under way") { saving.get }
        let reload = await Reload(rig, builds: placed.builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: 2))

        #expect(await reload.controller.isWaitingForBuild)
        #expect(rig.lines.count("reload: stopping") == 0)
        saved.open()
        try await waitUntil("the suspend") { await placed.builds.inSlot()?.suspended == true }
        await reload.tick()

        #expect(await reload.controller.isDraining)
        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(build.record)
        #expect(!record.suspended && FileManager.default.fileExists(atPath: record.newImage))
        #expect(rig.lines.count(stoppingForWarm) == 1)
    }

    @Test(arguments: [1, 2])
    func aReloadStopsABuilderAnEarlierSandLeftSuspendedOnlyWhenTheNewConfigsWarmRunnersNeedBothSlots(warm: Int) async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(build)
        let share = try #require(build.record?.share)
        let builds = ToolCacheBuilds(targets: [rig.target], environment: build.environment(), root: rig.root)
        await builds.start()
        try await waitUntil("the host work") { await builds.readyImages.count == 1 }
        let reload = await Reload(rig, builds: builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: warm, stopAfter: true))

        #expect(await reload.controller.isDraining)
        let record = try #require(build.record)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(rig.host.isSuspended(rig.builderVM) == (warm == 1))
        #expect(rig.host.isListed(rig.builderVM) == (warm == 1))
        #expect(record.suspended == (warm == 1))
        #expect(FileManager.default.fileExists(atPath: share) == (warm == 1))
        #expect(rig.lines.count(stoppingForWarm) == (warm == 2 ? 1 : 0))
    }

    @Test func withOneWarmMacOSVMTheReloadWaitsForABuildThatCannotBeSuspendedAndDrainsOnceItEnds() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unavailable("a suspend failed: SuspendFailed"))
        let (placed, gate) = try await placedBuild(build, suspendable: false)
        let reload = await Reload(rig, builds: placed.builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: 1, stopAfter: true))

        #expect(await reload.controller.isWaitingForBuild)
        #expect(rig.lines.count("[info] sand.reload reload: waiting for the tool cache build of github, which the new config still wants as it is; the running config serves until it ends (running 0m, at most 90m more), then the drain begins; send SIGHUP to cancel the build and drain now") == 1)
        // While it waits, nothing new starts and nothing suspended resumes.
        #expect(await !placed.builds.mayResume)
        #expect(await placed.builds.factsWanted.isEmpty)

        gate.set(true)
        try await waitUntil("the build to end") { await placed.builds.inSlot() == nil }
        await reload.tick()

        #expect(await reload.controller.isDraining)
        #expect(FileManager.default.fileExists(atPath: rig.image))
        #expect(rig.lines.count("[info] sand.reload reload: the tool cache build of github ended (done in 0s); draining for reload") == 1)
    }

    @Test func aReloadThatNoLongerWantsTheBuildRemovesItsBuilderImageAndRecord() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, _) = try await placedBuild(build)
        let reload = await Reload(rig, builds: placed.builds, running: config(rig, warm: 1))

        await reload.change(to: config(rig, warm: 1).replacingOccurrences(of: "toolCaches: [github]", with: "toolCaches: []"))

        #expect(await reload.controller.isDraining)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record == nil)
        #expect(rig.leftovers.isEmpty)
        #expect(rig.lines.count("[info] sand.reload reload: cancelling the tool cache build of github: the new config no longer uses it") == 1)
    }

    // MARK: A drain to stop and a stop now

    @Test func aDrainToStopSuspendsABuildThatCanBeSuspendedAndWaitsForTheSuspend() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, _) = try await placedBuild(build)
        let tartSuspend = Latch()
        let entered = Box(false)
        rig.host.onTart("suspend") { _ in
            entered.set(true)
            await tartSuspend.wait()
        }
        let drain = Drain(handles: [], builds: placed.builds)

        await drain.begin(.stop)
        try await waitUntil("the suspend under way") { entered.get }

        #expect(await drain.status().suspendingBuilds == 1)
        #expect(!(await drain.status().quiet))
        tartSuspend.open()
        try await waitUntil("the drain to be quiet") { await drain.status().quiet }
        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(build.record?.suspended == true)
        #expect(attempt(rig)?.state == .cancelled)
        #expect(rig.lines.count("drain to stop: suspending the tool cache build of github; the next start resumes it") == 1)
    }

    // A stop during a suspend is a stop, not a suspend that failed, so this Mac goes on suspending builders.
    @Test func aDrainToStopWhoseSuspendOutlastsItsLimitStopsTheBuildPartWayAndTheKeyStaysProven() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        var limits = ToolCacheLimits()
        limits.drainSuspend = 0.05
        let (reached, _) = build.holdFirstTool()
        let placed = try Placed(build, environment: build.environment(limits: limits))
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        rig.host.answerTart("suspend") { _ in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
            }
            throw CancellationError()
        }
        let drain = Drain(handles: [], builds: placed.builds)

        await drain.begin(.stop)
        try await waitUntil("the drain to be quiet") { await drain.status().quiet }

        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(build.record)
        #expect(!record.suspended && record.stepRunning == "tool 1")
        #expect(build.store.verdict(for: build.key) == .proven)
        #expect(rig.lines.count("drain to stop: the tool cache build of github could not be suspended (no answer within 0s), so sand stops it part way; the next start picks it up from its record") == 1)
    }

    @Test func aDrainToStopStopsABuildThatCannotBeSuspendedPartWay() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unavailable("a suspend failed: SuspendFailed"))
        let (placed, _) = try await placedBuild(build, suspendable: false)

        await Drain(handles: [], builds: placed.builds).begin(.stop)

        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record?.stepRunning == "tool 1")
        #expect(attempt(rig)?.state == .cancelled)
    }

    @Test func aStopNowStopsTheBuildPartWayAndKeepsItsRecord() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, _) = try await placedBuild(build)

        await placed.builds.cancelAll(reason: "the stop")

        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(build.record)
        #expect(!record.suspended && FileManager.default.fileExists(atPath: record.newImage))
        #expect(attempt(rig)?.state == .cancelled)
    }

    // MARK: What the new process finds

    @Test func aSuspendedBuildOfTheConfigIsDueEvenWithAnImageInPlace() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(build)
        try await rig.built(contentKey: "k")

        let builds = ToolCacheBuilds(targets: [rig.target], environment: build.environment(), root: rig.root)
        await builds.start()

        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(await builds.suspendedImages == [rig.image])
        try await waitUntil("the host work") { rig.lines.count("tool cache build: \(rig.image) is due: its build was suspended part way") == 1 }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func theTimeAProcessServesWhileItsBuilderStaysSuspendedCountsTowardThe24Hours() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(build)
        var record = try #require(build.record)
        record.suspendedSeconds = 86_000
        try record.write(to: rig.files.buildRecord)
        let now = Box(Date(timeIntervalSince1970: 1_000_000))
        var environment = build.environment()
        environment.now = { now.get }
        let placed = try Placed(build, environment: environment)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        let busy = ToolCacheBuildPlacer.Demand(jobs: [job(1)])

        now.set(Date(timeIntervalSince1970: 1_000_399))
        await placed.pass(busy)
        #expect(rig.host.isSuspended(rig.builderVM))

        now.set(Date(timeIntervalSince1970: 1_000_401))
        await placed.pass(busy)

        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record == nil)
        #expect(rig.leftovers.isEmpty)
        #expect(attempt(rig)?.state == .failed && attempt(rig)?.retryAt != nil)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github (macos-arm64) has been suspended for more than 24 hours in all, so sand ends it; this Mac had too little idle time for it. It is tried again after the usual backoff, and sand prepare builds it while sand is stopped") == 1)
    }

    @Test func aStopAddsThePauseItsProcessServedAndLeavesTheBuilderSuspended() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(build)
        let before = try #require(build.record).suspendedSeconds
        let now = Box(Date(timeIntervalSince1970: 1_000_000))
        var environment = build.environment()
        environment.now = { now.get }
        let builds = ToolCacheBuilds(targets: [rig.target], environment: environment, root: rig.root)
        await builds.start()

        now.set(Date(timeIntervalSince1970: 1_001_000))
        await builds.cancelAll(reason: "the stop")

        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(try #require(build.record).suspendedSeconds == before + 1_000)
    }

    // MARK: The builds while a reload waits

    @Test func aHoldStopsClaimsUntilItIsReleased() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }

        await placed.builds.hold()
        #expect(await placed.builds.claim(image: rig.image, by: rig.builderVM) == nil)
        #expect(await placed.builds.factsWanted.isEmpty)
        #expect(await !placed.builds.mayResume)

        await placed.builds.releaseHold()
        #expect(await placed.builds.claim(image: rig.image, by: rig.builderVM) != nil)
        await placed.builds.abandon(rig.image)
    }

    // A reload that suspended the build and was then called off leaves the build to the placer, which frees its slot and
    // resumes it as after a job's suspend, but not while a reload holds the builds.
    @Test func thePlacerTakesOverASuspendItDidNotAskFor() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, gate) = try await placedBuild(build)
        guard case .suspended = await placed.builds.suspendInSlot() else {
            Issue.record("the builder was not suspended")
            return
        }

        await placed.pass(after: .seconds(1))
        #expect(await placed.slots.holders().isEmpty)
        await placed.builds.hold()
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(301))
        #expect(await placed.slots.holders().isEmpty)
        #expect(build.record?.suspended == true)

        await placed.builds.releaseHold()
        await placed.pass(after: .seconds(1))
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        try await waitUntil("the resume") { build.record?.suspended == false }
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.image))
    }

    // The build looks for its grant only at its next poll, later than the placer's next pass, which must not take that
    // for a suspend it did not ask for and free the place it just gave.
    @Test func aPassBeforeTheBuildTakesItsGrantLeavesItsPlaceWithIt() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        var environment = build.environment()
        environment.limits.poll = 0.25
        let (reached, gate) = build.holdFirstTool()
        let placed = try Placed(build, environment: environment)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        let held = await placed.memory.view().freeMb
        guard case .suspended = await placed.builds.suspendInSlot() else {
            Issue.record("the builder was not suspended")
            return
        }
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(301))
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])

        await placed.pass(after: .seconds(1))

        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        #expect(await placed.memory.view().freeMb == held)
        try await waitUntil("the resume") { build.record?.suspended == false }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        #expect(rig.host.callCount("tart suspend") == 1)
    }

    // A stop now that ends the build while a drain to stop waits for its suspend is not a suspend that was refused.
    @Test func aStopNowDuringADrainsSuspendSaysNothingOfASuspendRefused() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (placed, _) = try await placedBuild(build)
        let entered = Box(false)
        rig.host.answerTart("suspend") { _ in
            entered.set(true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
            }
            throw CancellationError()
        }
        let drain = Drain(handles: [], builds: placed.builds)
        await drain.begin(.stop)
        try await waitUntil("the suspend under way") { entered.get }

        await placed.builds.cancelAll(reason: "the stop")
        try await waitUntil("the drain to be quiet") { await drain.status().quiet }

        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record?.suspended == false)
        #expect(rig.lines.count("could not be suspended") == 0)
    }
}
