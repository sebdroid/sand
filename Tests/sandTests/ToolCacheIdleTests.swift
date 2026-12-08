import Foundation
import Testing
@testable import sand

/// A placer on its own over a rig's builds, on a manual clock the test moves between passes.
private struct PlacerRig {
    let rig: CycleRig
    let builds: ToolCacheBuilds
    let slots: MacOSSlots
    let manual = ManualDemandClock()
    let placer: ToolCacheBuildPlacer

    init(
        _ rig: CycleRig, builds: ToolCacheBuilds? = nil, bases: [Config.RunnerConfig]? = nil, slots: MacOSSlots = MacOSSlots(warmReservations: []), memory: MemoryBudget? = nil,
        hostDisk: HostDisk? = nil, countsForeign: Bool = false
    ) {
        self.rig = rig
        let builds = builds ?? rig.builds()
        self.builds = builds
        self.slots = slots
        placer = ToolCacheBuildPlacer(
            builds: builds, bases: (bases ?? [rig.base]).map { .init(config: $0, onDemand: false) }, slots: slots, memory: memory, hostDisk: hostDisk,
            tart: Tart(processRunner: rig.host, logger: Logger(label: "test", minimumLevel: .critical)), guestDetector: GuestOSDetector(tartHome: rig.tartHome),
            clock: manual.clock, countsForeign: countsForeign, logger: Logger(label: "sand.tool-cache", minimumLevel: .debug, sink: rig.lines.sink)
        )
    }

    func pass(after duration: Duration = .zero, _ demand: ToolCacheBuildPlacer.Demand = .init()) async {
        manual.advance(by: duration)
        await placer.pass(demand)
    }

    var building: Bool {
        get async { await slots.holders().contains(.builder(rig.builderVM)) }
    }
}

/// The github image for macOS and for Ubuntu 24.04, each served by a VM of its platform, with their host work done.
private func bothPlatforms(_ rig: CycleRig, memory: MemoryBudget? = nil) async throws -> PlacerRig {
    try rig.serveUbuntu()
    let builds = ToolCacheBuilds(targets: [rig.target, rig.ubuntuTarget], environment: rig.environment(), root: rig.root)
    let placed = PlacerRig(rig, builds: builds, bases: [rig.base, rig.ubuntuBase], memory: memory)
    await builds.start()
    try await waitUntil("the host work of both") { await builds.readyImages.count == 2 }
    return placed
}

private func linuxJob(_ id: Int) -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: "ios/server", name: "test", workflowName: "ci", labels: ["self-hosted", "linux"],
        runnerGroupId: nil, runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

private func job(_ id: Int, repository: String = "ios/app") -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: repository, name: "build", workflowName: "ci", labels: ["self-hosted", "macos-27"],
        runnerGroupId: nil, runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheIdleTests {
    // MARK: The verdict

    enum Break: String, CaseIterable, Sendable {
        case job, stalePoll, booting, noPlace, underWay
    }

    @Test(arguments: Break.allCases)
    func eachConditionBreaksIdleness(condition: Break) {
        var snapshot = ToolCacheIdle.Snapshot(freePlaces: 1)
        #expect(ToolCacheIdle.reason(snapshot) == nil)
        let expected: ToolCacheIdle.Reason
        switch condition {
        case .job:
            snapshot.jobs = ["ios/app (self-hosted, macos-27)"]
            expected = .job("ios/app (self-hosted, macos-27)")
        case .stalePoll:
            snapshot.stalePoll = "work"
            expected = .stalePoll("work")
        case .booting:
            snapshot.booting = ["macos-27-od1"]
            expected = .booting("macos-27-od1")
        case .noPlace:
            snapshot.freePlaces = 0
            expected = .noPlace
        case .underWay:
            snapshot.underWay = "the tool cache build of github"
            expected = .underWay("the tool cache build of github")
        }
        #expect(ToolCacheIdle.reason(snapshot) == expected)
        var window = ToolCacheIdle.Window()
        #expect(window.verdict(snapshot: snapshot, now: .now) == .busy(expected))
    }

    @Test func theWindowRestartsOnABreak() {
        let start = ContinuousClock.now
        let idle = ToolCacheIdle.Snapshot(freePlaces: 1)
        var window = ToolCacheIdle.Window()
        #expect(window.verdict(snapshot: idle, now: start) == .settling(since: start))
        #expect(window.verdict(snapshot: idle, now: start + .seconds(299)) == .settling(since: start))
        #expect(window.verdict(snapshot: ToolCacheIdle.Snapshot(booting: ["macos-27-od1"], freePlaces: 1), now: start + .seconds(299)) == .busy(.booting("macos-27-od1")))
        #expect(window.verdict(snapshot: idle, now: start + .seconds(300)) == .settling(since: start + .seconds(300)))
        #expect(window.verdict(snapshot: idle, now: start + .seconds(599)) == .settling(since: start + .seconds(300)))
        #expect(window.verdict(snapshot: idle, now: start + .seconds(600)) == .idle)
    }

    // Without a proven suspend, a job could wait a whole build for a first build that started without the window.
    @Test func aFirstBuildSkipsTheWindowOnlyOnceSuspendingIsProvenAndAFactsBootNeverWaitsForIt() {
        let settling = ToolCacheIdle.Verdict.settling(since: .now)
        #expect(!ToolCacheIdle.allowsBuild(settling, firstBuild: true, suspensionProven: false))
        #expect(ToolCacheIdle.allowsBuild(settling, firstBuild: true, suspensionProven: true))
        #expect(!ToolCacheIdle.allowsBuild(settling, firstBuild: false, suspensionProven: true))
        #expect(ToolCacheIdle.allowsBuild(.idle, firstBuild: false, suspensionProven: false))
        #expect(!ToolCacheIdle.allowsBuild(.busy(.noPlace), firstBuild: true, suspensionProven: true))
        #expect(ToolCacheIdle.allowsFactsBoot(settling))
        #expect(!ToolCacheIdle.allowsFactsBoot(.busy(.noPlace)))
    }

    // MARK: The placer

    @Test func aBuildStartsOnlyOnceTheMacHasBeenIdleForTheWholeWindow() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let placed = PlacerRig(rig)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.pass()
        await placed.pass(after: .seconds(299))
        #expect(await !placed.building)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: the Mac has to stay idle for 5m first") == 1)

        await placed.pass(after: .seconds(1))
        try await waitUntil("the build in the free slot") { reached.get }
        #expect(await placed.building)
        #expect(await placed.slots.freeForOnDemand() == 1)
        gate.set(true)
        try await waitUntil("the build to end and give its slot back") { await placed.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
    }

    // A job that comes and goes, a VM coming up and a poll too old each start the window again.
    @Test func aBreakDuringTheWindowStartsItAgainAndSaysWhy() async throws {
        let rig = try CycleRig()
        let placed = PlacerRig(rig)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.pass()
        await placed.pass(after: .seconds(200), .init(jobs: [job(1)]))
        await placed.pass(after: .seconds(10))
        await placed.pass(after: .seconds(290))
        await placed.pass(after: .seconds(5), .init(booting: ["macos-27-od1"]))
        await placed.pass(after: .seconds(5), .init(stalePoll: "work"))
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(299))
        #expect(await !placed.building)
        #expect(rig.lines.count("tool cache build of github waits: a queued job of ios/app (self-hosted, macos-27) could take the place") == 1)
        #expect(rig.lines.count("tool cache build of github waits: VM macos-27-od1 is coming up") == 1)
        #expect(rig.lines.count("tool cache build of github waits: the last poll of work is too old to tell that no job waits") == 1)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: the Mac has to stay idle for 5m first") == 3)

        await placed.pass(after: .seconds(1))
        try await waitUntil("the build") { await placed.building }
        await placed.builds.cancelAll(reason: "the stop")
    }

    enum WarmState: String, CaseIterable, Sendable {
        case reserved, booting, registering, betweenVMs
    }

    // Both slots are owed to warm runners, whatever each one is doing, so no build is placed, first build or refresh.
    @Test(arguments: WarmState.allCases, [true, false])
    func noBuildIsEverPlacedInASlotOwedToAWarmRunner(state: WarmState, firstBuild: Bool) async throws {
        let rig = try CycleRig()
        if !firstBuild {
            try await rig.built(contentKey: "an older list", checkedAt: Date(timeIntervalSince1970: 0))
        }
        let slots = MacOSSlots(warmReservations: ["w1", "w2"])
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let placed = PlacerRig(rig, slots: slots)
        if state != .reserved {
            #expect(try await slots.acquireWarm("w1", guest: .macos, logger: quiet))
            #expect(try await slots.acquireWarm("w2", guest: .macos, logger: quiet))
        }
        switch state {
        case .booting:
            await placed.placer.warmRunner("w1", didEnter: .booting)
        case .registering:
            await placed.placer.warmRunner("w1", didEnter: .started(runnerName: "w1-abc"))
        case .reserved, .betweenVMs:
            break
        }
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        for _ in 0..<4 {
            await placed.pass(after: .seconds(300))
        }

        #expect(await !placed.building)
        #expect(await placed.slots.holders().allSatisfy { if case .warm = $0 { true } else { false } })
        #expect(rig.host.callCount("tart clone") == 0)
        await placed.builds.cancelAll(reason: "the stop")
    }

    // With no on-demand route, the placer watches the warm runners' phases itself: one coming up breaks idleness, and
    // the build goes in the slot no warm runner is owed once it listens and the window has passed.
    @Test func onItsOwnTheBuildWaitsForAWarmRunnerComingUpAndTakesOnlyTheSlotNotOwed() async throws {
        let rig = try CycleRig()
        let slots = MacOSSlots(warmReservations: ["w1"])
        #expect(try await slots.acquireWarm("w1", guest: .macos, logger: Logger(label: "test", minimumLevel: .critical)))
        let placed = PlacerRig(rig, slots: slots)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.placer.warmRunner("w1", didEnter: .booting)
        await placed.pass()
        await placed.pass(after: .seconds(600))
        #expect(await !placed.building)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: VM w1 is coming up") == 1)

        await placed.placer.warmRunner("w1", didEnter: .listening)
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(300))
        try await waitUntil("the build") { await placed.building }
        #expect(Set(await slots.holders()) == [.warm("w1"), .builder(rig.builderVM)])
        await placed.builds.cancelAll(reason: "the stop")
    }

    // The place is what MacOSSlots.freeForOnDemand counts, so a VM sand did not start takes it like any other.
    @Test func thePlaceIsWhatFreeForOnDemandCounts() async throws {
        let rig = try CycleRig()
        let slots = MacOSSlots(warmReservations: ["w1"])
        await slots.setForeign(["someone-elses"])
        let placed = PlacerRig(rig, slots: slots)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.pass()
        await placed.pass(after: .seconds(600))
        #expect(await !placed.building)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: no macOS slot is free of VMs and of what warm runners are owed") == 1)

        await slots.setForeign([])
        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(300))
        try await waitUntil("the build in the slot the foreign VM left") { await placed.building }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // One build at a time: a second cache waits for the one under way, and its window starts once that one ends.
    @Test func aBuildUnderWayHoldsBackEveryOtherBuild() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let other = URL(fileURLWithPath: rig.toolsRoot).appendingPathComponent("other/macos-arm64.img").path
        let otherTarget = ToolCacheBuildTarget(spec: ToolCacheBuildSpec(.built(other, name: "other", definition: .init(tools: .init(add: ["node": ["24.*"]]))))!, sources: rig.sources.get)
        let builds = ToolCacheBuilds(targets: [rig.target, otherTarget], environment: rig.environment(), root: rig.root)
        let placed = PlacerRig(rig, builds: builds)
        await builds.start()
        try await waitUntil("the host work of both") { await builds.readyImages.count == 2 }

        await placed.pass()
        await placed.pass(after: .seconds(300))
        try await waitUntil("the first build") { reached.get }
        await placed.pass(after: .seconds(600))
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])

        gate.set(true)
        try await waitUntil("the first build to end") { await !placed.building }
        await placed.pass(after: .seconds(1))
        #expect(await placed.slots.holders().isEmpty)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of other waits: the Mac has to stay idle for 5m first") == 1)
        #expect(rig.lines.count("tool cache build of other waits: the tool cache build of github runs") == 0)
        await builds.cancelAll(reason: "the stop")
    }

    // On its own, the placer looks again for a VM it counted that sand did not start, so the slot comes back when the
    // VM ends.
    // MARK: Two platforms

    @Test func aQueuedLinuxJobHoldsBackTheLinuxBuildAndNotTheMacOSOne() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let placed = try await bothPlatforms(rig)
        var demand = ToolCacheBuildPlacer.Demand()
        demand.linuxJobs = [linuxJob(1)]

        await placed.pass(demand)
        await placed.pass(after: .seconds(300), demand)

        try await waitUntil("the macOS build") { reached.get }
        #expect(await placed.building)
        #expect(await placed.builds.phase(rig.ubuntuImage) == .ready)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github for Ubuntu 24.04 waits: a queued job of ios/server (self-hosted, linux) could take the place") == 1)
        #expect(rig.lines.count("tool cache build of github waits: a queued job") == 0)
        gate.set(true)
        await placed.builds.cancelAll(reason: "the stop")
    }

    @Test func aQueuedMacOSJobHoldsBackTheMacOSBuildAndALinuxBuildTakesNoSlotButItsMemoryAndCores() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let memory = MemoryBudget(budgetMb: 16_000, coreBudget: 8, warmReservations: [])
        let placed = try await bothPlatforms(rig, memory: memory)
        let demand = ToolCacheBuildPlacer.Demand(jobs: [job(1)])

        await placed.pass(demand)
        await placed.pass(after: .seconds(300), demand)

        try await waitUntil("the Linux build") { reached.get }
        let builder = ToolCacheBuildSpec.builderVM(image: rig.ubuntuImage)
        #expect(await placed.builds.phase(rig.ubuntuImage) == .building(builder))
        #expect(await placed.slots.holders().isEmpty)
        #expect(await memory.view().holders == [.init(name: builder, mb: MemoryLimit.counted(4096), kind: .onDemand, cores: 2)])
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: a queued job of ios/app (self-hosted, macos-27) could take the place") == 1)
        #expect(rig.lines.count("tool cache build: builder VM \(builder) from noble in room in the host budget") == 1)

        // One build at a time: the macOS one waits for the Linux one, whatever its own platform's idleness.
        await placed.pass(after: .seconds(600))
        #expect(await placed.builds.phase(rig.image) == .ready)
        #expect(await placed.slots.holders().isEmpty)

        let waiting = linuxJob(2)
        var linux = ToolCacheBuildPlacer.Demand()
        linux.waitingForBudget = [waiting]
        await placed.pass(linux)
        #expect(rig.lines.count("a queued job of ios/server (self-hosted, linux) waits for the room in the host budget of the tool cache build of github for Ubuntu 24.04, which sand does not end for a job and cannot suspend now (suspension is not proven on this Mac); it runs at most 80m more") == 1)

        // A macOS job short of the memory the Linux builder holds waits for that build too.
        await placed.pass(ToolCacheBuildPlacer.Demand(jobs: [job(3)], waitingForBudget: [job(3)]))
        #expect(rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the room in the host budget of the tool cache build of github for Ubuntu 24.04, which sand does not end for a job and cannot suspend now (suspension is not proven on this Mac); it runs at most 80m more") == 1)
        gate.set(true)
        try await waitUntil("the Linux build to end and give its room back") { await memory.view().holders.isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A Linux builder's place is room in the host budget: while the budget is full the window does not run, so the
    // build starts only once the room has been free for the whole window.
    @Test func aFullHostBudgetHoldsBackTheLinuxBuildForTheWholeWindow() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let memory = MemoryBudget(budgetMb: 16_000, coreBudget: 8, warmReservations: [])
        #expect(await memory.takeOnDemand("od-1", mb: 14_000))
        let placed = try await bothPlatforms(rig, memory: memory)
        let busy = ToolCacheBuildPlacer.Demand(jobs: [job(1)])

        await placed.pass(busy)
        await placed.pass(after: .seconds(600), busy)
        #expect(await placed.builds.phase(rig.ubuntuImage) == .ready)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github for Ubuntu 24.04 waits: the host budget has no room for a Linux builder") == 1)

        await memory.release(.onDemand("od-1"))
        await placed.pass(after: .seconds(1), busy)
        #expect(await placed.builds.phase(rig.ubuntuImage) == .ready)
        await placed.pass(after: .seconds(300), busy)
        try await waitUntil("the Linux build") { reached.get }
        gate.set(true)
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A suspended build holds no place, but it is still the one build: the other platform's build waits for its end.
    @Test func aSuspendedLinuxBuildIsTheOneBuildAndResumesBeforeTheMacOSBuildStarts() async throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let build = SuspendBuild(rig, platform: .linux)
        let (reached, gate) = build.holdFirstTool()
        let memory = MemoryBudget(budgetMb: 16_000, warmReservations: [])
        let builds = ToolCacheBuilds(targets: [rig.target, rig.ubuntuTarget], environment: build.environment(), root: rig.root)
        let placed = PlacerRig(rig, builds: builds, bases: [rig.base, rig.ubuntuBase], memory: memory)
        await builds.start()
        try await waitUntil("the host work of both") { await builds.readyImages.count == 2 }
        let busy = ToolCacheBuildPlacer.Demand(jobs: [job(1)])
        await placed.pass(busy)
        try await waitUntil("the Linux build runs and may be suspended") {
            guard reached.get, let control = await builds.control(build.image) else {
                return false
            }
            return control.blocker == nil
        }
        var linux = ToolCacheBuildPlacer.Demand()
        linux.linuxJobs = [linuxJob(1)]
        linux.waitingForBudget = [linuxJob(1)]
        await placed.pass(linux)
        try await waitUntil("the suspend") { await memory.view().holders.isEmpty && rig.host.isSuspended(build.builderVM) }

        await placed.pass(after: .seconds(1))
        await placed.pass(after: .seconds(600))
        #expect(await builds.phase(rig.image) == .ready)
        #expect(await placed.slots.holders().isEmpty)
        try await waitUntil("the Linux build resumes") { build.record?.suspended == false }
        #expect(await memory.view().holders.map(\.name) == [build.builderVM])
        await placed.pass(after: .seconds(600))
        #expect(await builds.phase(rig.image) == .ready)
        #expect(rig.host.runCount(rig.builderVM) == 0)

        gate.set(true)
        try await waitUntil("the Linux build to end") { await memory.view().holders.isEmpty }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func onItsOwnAVMSandDidNotStartGivesItsSlotBackWhenItEnds() async throws {
        let rig = try CycleRig()
        let slots = MacOSSlots(warmReservations: ["w1"])
        #expect(try await slots.acquireWarm("w1", guest: .macos, logger: Logger(label: "test", minimumLevel: .critical)))
        let placed = PlacerRig(rig, slots: slots, countsForeign: true)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }
        rig.host.place("someone-elses", running: true)

        await placed.pass()
        await placed.pass(after: .seconds(300))
        #expect(await !placed.building)
        #expect(Set(await slots.holders()) == [.warm("w1"), .foreign("someone-elses")])

        rig.host.place("someone-elses", running: false)
        await placed.pass(after: .seconds(5))
        await placed.pass(after: .seconds(300))
        try await waitUntil("the build in the slot the VM left") { await placed.building }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A pass asked for while one reads Tart runs after it, so two passes never take the same builder's place and one
    // never gives back what the other took.
    @Test func passesRunOneAfterAnother() async throws {
        let rig = try CycleRig()
        let (reached, gate) = holdAtFinish(rig)
        let memory = MemoryBudget(budgetMb: nil, coreBudget: 8, warmReservations: [])
        let placed = PlacerRig(rig, memory: memory, countsForeign: true)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }
        await placed.pass()
        placed.manual.advance(by: .seconds(300))
        let listing = Box(0)
        let release = Latch()
        rig.host.onTart("list") { _ in
            listing.update { $0 += 1 }
            await release.wait()
        }

        let first = Task { await placed.placer.pass() }
        try await waitUntil("the first pass to read Tart") { listing.get == 1 }
        // The second pass is folded into the first, so it returns while the first still waits for Tart.
        await placed.placer.pass()
        #expect(listing.get == 1)
        release.open()
        await first.value
        try await waitUntil("the build") { reached.get }

        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        #expect(await memory.view().holders.map(\.name) == [rig.builderVM])
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
    }

    // Each kind of reason is said once until it changes, whichever job or VM it names.
    @Test func aReasonIsSaidOnceWhateverJobItNames() async throws {
        let rig = try CycleRig()
        let placed = PlacerRig(rig)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.pass(.init(jobs: [job(1)]))
        await placed.pass(after: .seconds(5), .init(jobs: [job(2, repository: "ios/other")]))
        await placed.pass(after: .seconds(5), .init(jobs: [job(3, repository: "ios/third")]))
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: a queued job of") == 1)
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A first build takes a facts boot first; the boot needs a pass in which the Mac is idle, but not the window.
    @Test func aFactsBootNeedsAnIdlePassButNotTheWindow() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=26.1\nsudo=yes\n") }
        let placed = PlacerRig(rig)
        await placed.builds.start()
        #expect(await placed.builds.factsWanted.map(\.resolvedSource) == ["golden"])

        await placed.pass(.init(jobs: [job(1)]))
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.lines.count("system check boot of image golden waits: a queued job of ios/app (self-hosted, macos-27) could take the place") == 1)

        await placed.pass()
        try await waitUntil("the system check boot") { rig.lines.count("system check boot of image golden: macOS 26.1, sudo yes (") == 1 }
        try await waitUntil("its slot back") { await placed.slots.holders().isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // With no cache to build, a queued job that waits for an image's version label still gets a system check boot of that
    // image: in a pass where the Mac is idle, not again for the same copy within the hour, and at once for a new copy.
    @Test func aJobWaitingForAVersionGetsASystemCheckBootOfItsImage() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=27.1\nsudo=yes\n") }
        let builds = ToolCacheBuilds(targets: [], environment: rig.environment(), root: rig.root)
        let placed = PlacerRig(rig, builds: builds)
        await builds.start()
        #expect(await builds.factsWanted.isEmpty)
        let checked = "system check boot of image golden: macOS 27.1, sudo yes ("

        await placed.pass(.init(jobs: [job(1)], versionFacts: ["golden"]))
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.lines.count("system check boot of image golden waits: a queued job of ios/app (self-hosted, macos-27) could take the place") == 1)

        await placed.pass(.init(versionFacts: ["golden"]))
        try await waitUntil("the system check boot") { rig.lines.count(checked) == 1 }
        try await waitUntil("its slot back") { await placed.slots.holders().isEmpty }

        await placed.pass(after: .seconds(60), .init(versionFacts: ["golden"]))
        #expect(rig.host.callCount("tart clone") == 1)

        let config = rig.tartHome.appendingPathComponent("vms/golden/config.json")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_900_000_000)], ofItemAtPath: config.path)
        await placed.pass(after: .seconds(60), .init(versionFacts: ["golden"]))
        try await waitUntil("the system check boot of the new copy") { rig.lines.count(checked) == 2 }
        try await waitUntil("its slot back") { await placed.slots.holders().isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A route's version can go unread at any time while sand runs, so sand run keeps the builds that give it a system
    // check boot even with no cache to build, unless the config switches the version label off.
    @Test func runSetupKeepsTheBuildsForVersionLabelsWithNoCacheToBuild() throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: "27.1")
        let key = try writeTempFile(contents: "key", suffix: ".pem").path
        let builds = { (labels: String) throws -> ToolCacheBuilds? in
            let config = try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [] }\(labels) }
            github:
              - { name: work, appId: 1, privateKeyPath: \(key), organizations: [acme] }
            """).path)
            return RunSetup.makeToolCacheBuilds(
                config: config, only: [], guest: { $0.guestOverride }, keys: GitHubAppKeys(), credentials: GitHubCredentialCache(), environment: rig.environment(),
                stateDirectory: rig.root.deletingLastPathComponent(), host: HostFacts(physicalMb: 65_536, cores: 16)
            )
        }

        #expect(try builds("") != nil)
        #expect(try builds(", labels: { version: false }") == nil)
    }

    // MARK: What the builder takes

    @Test func aBuildThatTheDiskCannotHoldWaitsAndSaysSoOnceAnHour() async throws {
        let rig = try CycleRig()
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: 30_000_000_000), tartHome: rig.tartHome)
        let placed = PlacerRig(rig, hostDisk: disk)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }

        await placed.pass()
        await placed.pass(after: .seconds(300))
        await placed.pass(after: .seconds(1_800))
        #expect(await !placed.building)
        let line = "tool cache build of github waits: 30.0 GB free on /System/Volumes/Data, and it needs 34.3 GB: 24.3 GB for the image it writes and the builder's memory, and 10.0 GB that stays free, the larger of host.disk.reserve and 10 GB"
        #expect(rig.lines.count("[info] sand.tool-cache \(line)") == 1)
        await placed.pass(after: .seconds(1_800))
        #expect(rig.lines.count("[info] sand.tool-cache \(line)") == 2)
        #expect(await disk.view().freeBytes == 30_000_000_000)
        await placed.builds.cancelAll(reason: "the stop")
    }

    // The build counts against host.disk.reserve beside what a boot was admitted for, and holds what it writes, so a
    // build and a boot are never let in on the same free space.
    @Test func aBuildAndABootAreNeverLetInOnTheSameFreeSpace() async throws {
        let rig = try CycleRig()
        let disk = HostDisk(limit: DiskLimit(reserveBytes: 10_000_000_000), reading: FakeDiskReading(freeBytes: 35_000_000_000), tartHome: rig.tartHome)
        let placed = PlacerRig(rig, hostDisk: disk)
        await placed.builds.start()
        try await waitUntil("the host work") { await rig.phase(placed.builds) == .ready }
        #expect(await disk.admitBoot("macos-27-od1", warm: false) == .fits)

        await placed.pass()
        await placed.pass(after: .seconds(300))
        #expect(await !placed.building)
        #expect(rig.lines.count("tool cache build of github waits: 33.9 GB free on /System/Volumes/Data, and it needs 34.3 GB:") == 1)

        await disk.forget("macos-27-od1")
        await placed.pass(after: .seconds(1))
        try await waitUntil("the build") { await placed.building }
        #expect(await disk.view().freeBytes == 35_000_000_000 - 20_000_000_000 - 4_096 * 1_048_576)
        #expect(await disk.admitBoot("macos-27-od2", warm: false) != .fits)
        await placed.builds.cancelAll(reason: "the stop")
    }
}

// Lets the build run until the gate opens, at its last guest step.
func holdAtFinish(_ rig: CycleRig) -> (reached: Box<Bool>, gate: Box<Bool>) {
    let gate = Box(false)
    let reached = Box(false)
    rig.answers.update { $0["SAND_TCB_STEP=finish"] = { _ in
        reached.set(true)
        while !gate.get { try await Task.sleep(for: .milliseconds(5)) }
        return succeeded("SAND_TCB unmounted\n")
    } }
    return (reached, gate)
}
