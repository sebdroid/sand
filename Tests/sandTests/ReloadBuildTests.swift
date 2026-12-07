import Foundation
import Synchronization
import Testing
@testable import sand

/// The build a reload finds in a place, as the test sets it, logging what the controller asks of it.
final class FakeReloadBuilds: ReloadBuilds, Sendable {
    struct State {
        var build: ToolCacheBuilds.InSlot?
        var unwanted: String?
        var warm = 0
        // Whether the new config's warm VMs leave a Linux builder no memory or cores.
        var leavesNoBudget = false
        var answer: ToolCacheSuspendControl.Answer = .suspended(running: 360)
        var ended = "done in 9m 12s"
        // Builders an earlier sand left suspended.
        var leftSuspended: [ToolCacheBuilds.Stopped] = []
        var startsAgain: String?
        var events: [String] = []
    }

    let state = Mutex(State())
    // While set, a suspend answers only once the gate opens.
    let holdsAnswer = Mutex(false)
    let answerGate = Latch()

    static func build(blocker: String? = nil, suspended: Bool = false, suspending: Bool = false) -> ToolCacheBuilds.InSlot {
        .init(
            image: "/tools/github/macos-arm64.img", name: "github", fingerprint: "f", base: "golden", running: 360, limit: 5_400, suspended: suspended,
            suspending: suspending, blocker: blocker
        )
    }

    var events: [String] {
        state.withLock { $0.events }
    }

    func set(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    func inSlot() -> ToolCacheBuilds.InSlot? {
        state.withLock { $0.build }
    }

    func unwanted(_ build: ToolCacheBuilds.InSlot, by config: Config) -> String? {
        state.withLock { $0.unwanted }
    }

    func warmLeavesNoPlace(_ build: ToolCacheBuilds.InSlot?, by config: Config) -> Bool {
        state.withLock { build.map { $0.platform != .macOS } == true ? $0.leavesNoBudget : $0.warm >= MacOSSlots.capacity }
    }

    func suspend() async -> ToolCacheSuspendControl.Answer {
        state.withLock { $0.events.append("suspend") }
        if holdsAnswer.withLock({ $0 }) {
            await answerGate.wait()
        }
        // A build answers at its next poll, and the controller asks again at once after a refusal for now. Answered
        // at once, that loop would keep a one-thread pool to itself and the test would never look.
        if case .notNow = state.withLock({ $0.answer }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state.withLock { current in
            if case .suspended = current.answer, let build = current.build {
                current.build = .init(
                    image: build.image, name: build.name, fingerprint: build.fingerprint, base: build.base, running: build.running, limit: build.limit, suspended: true,
                    suspending: false, blocker: build.blocker, platform: build.platform
                )
            }
            if case .stopped = current.answer {
                current.build = nil
            }
            return current.answer
        }
    }

    func stop(discard: Bool) {
        state.withLock {
            $0.events.append(discard ? "discard" : "stop")
            $0.build = nil
            $0.ended = "stopped part way"
        }
    }

    func stopSuspended(leavingNoPlace config: Config) -> [ToolCacheBuilds.Stopped] {
        state.withLock { current in
            let stopped = current.leftSuspended.filter { $0.platform == .macOS ? current.warm >= MacOSSlots.capacity : current.leavesNoBudget }
            if !stopped.isEmpty {
                current.events.append("stopSuspended")
            }
            current.leftSuspended.removeAll { stopped.contains($0) }
            return stopped
        }
    }

    func hold() {
        state.withLock { $0.events.append("hold") }
    }

    func releaseHold() {
        state.withLock { $0.events.append("releaseHold") }
    }

    func noRequestWaits() {
        state.withLock { $0.events.append("noRequestWaits") }
    }

    func startsAgain(_ name: String) -> String? {
        state.withLock { $0.startsAgain }
    }

    func ended(_ image: String) -> String {
        state.withLock { $0.ended }
    }
}

private final class BuildReload: Sendable {
    let file = FakeConfigFile(ReloadSamples.first)
    let checker = FakeChecker()
    let drain = FakeDrain()
    let builds = FakeReloadBuilds()
    let manual = ManualDemandClock()
    let lines: LogLines
    let controller: ReloadController

    init(watch: Bool = false) async throws {
        lines = try LogLines()
        controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first), watch: watch, read: file.read, checker: checker, launchPath: "/usr/local/bin/sand", program: nil,
            adopted: { _ in }, clock: manual.clock, sleep: { _ in }, logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false, builds: builds)
        // A job runs, so a drain that begins holds until the test ends it.
        await drain.set(DrainStatus(warmJobs: 1))
    }

    // A change to what sand serves, seen by the watch.
    func change(to yaml: String = ReloadSamples.second) async {
        file.set(yaml)
        _ = await controller.handle(.tick)
    }

    func tick(after duration: Duration = .zero) async -> ReloadController.Outcome? {
        manual.advance(by: duration)
        return await controller.handle(.tick)
    }

    var drainEvents: [String] {
        get async { await drain.events }
    }
}

private let waiting = "reload: waiting for the tool cache build of github, which the new config still wants as it is; the running config serves until it ends (running 6m, at most 84m more), then the drain begins; send SIGHUP to cancel the build and drain now"
private let suspending = "reload: suspending the tool cache build of github, which the new config still wants as it is; the new process resumes it"
private let stoppingForWarm = "reload: stopping the tool cache build of github part way, because the new config's warm runners need its macOS slot; its new image and build record stay, so sand prepare or a later idle moment picks it up"

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ReloadBuildTests {
    @Test func withNoBuildInAPlaceTheReloadDrainsAsBefore() async throws {
        let f = try await BuildReload(watch: true)
        await f.change()

        #expect(await f.drainEvents == ["begin"])
        #expect(f.builds.events.isEmpty)
    }

    @Test(arguments: [0, 1])
    func aWantedBuildThatCanBeSuspendedNowIsSuspendedAndTheDrainStartsAtOnce(warm: Int) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.warm = warm
        }
        f.builds.holdsAnswer.withLock { $0 = true }
        await f.change()

        // The running config serves until the builder is suspended.
        try await waitUntil("the suspend asked for") { f.builds.events == ["hold", "suspend"] }
        #expect(await f.controller.isWaitingForBuild)
        #expect(await f.drainEvents.isEmpty)
        f.builds.answerGate.open()

        try await waitUntil("the drain") { f.lines.count("draining for reload: no new jobs; 1 running jobs finish first") == 1 }
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("[info] sand.reload \(suspending)") == 1)
        #expect(f.lines.count("reload: waiting for") == 0)
    }

    @Test func aWantedBuildThatCannotBeSuspendedIsWaitedForWhileTheRunningConfigServesAndTheDrainBeginsWhenItEnds() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()

        #expect(await f.controller.isWaitingForBuild)
        #expect(await f.drainEvents.isEmpty)
        #expect(f.builds.events == ["hold"])
        #expect(f.lines.count("[info] sand.reload \(waiting)") == 1)

        _ = await f.tick(after: .seconds(59))
        #expect(f.lines.count("reload: still waiting") == 0)
        _ = await f.tick(after: .seconds(1))
        #expect(f.lines.count("[info] sand.reload reload: still waiting for the tool cache build of github (running 6m, at most 84m more)") == 1)

        f.builds.set { $0.build = nil }
        _ = await f.tick(after: .seconds(5))
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("[info] sand.reload reload: the tool cache build of github ended (done in 9m 12s); draining for reload") == 1)
        #expect(!f.builds.events.contains("suspend"))
    }

    @Test(arguments: [nil, "its prepare step has not copied the share onto the builder's own disk yet"])
    func withTwoWarmMacOSVMsAWantedBuildIsStoppedPartWayWhetherOrNotItCouldBeSuspended(blocker: String?) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: blocker)
            $0.warm = 2
        }
        await f.change()

        #expect(f.builds.events == ["hold", "stop"])
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("[info] sand.reload reload: stopping the tool cache build of github part way, because the new config's warm runners need its macOS slot; its new image and build record stay, so sand prepare or a later idle moment picks it up") == 1)
        #expect(f.lines.count("reload: waiting for") == 0)
        #expect(f.lines.count("reload: suspending") == 0)
    }

    // A Linux build that cannot be suspended now is stopped part way when the new config's warm VMs leave its builder no
    // room in the host budget, and waited for otherwise.
    @Test(arguments: [true, false])
    func aLinuxBuildIsStoppedPartWayOnlyWhenTheNewConfigsWarmVMsLeaveItsBuilderNoRoom(leavesNoBudget: Bool) async throws {
        let f = try await BuildReload(watch: true)
        var build = FakeReloadBuilds.build(blocker: ToolCacheBuildPlacer.noSuspension)
        build.platform = .ubuntu("24.04")
        f.builds.set {
            $0.build = build
            $0.warm = 2
            $0.leavesNoBudget = leavesNoBudget
        }
        await f.change()

        #expect(f.builds.events == (leavesNoBudget ? ["hold", "stop"] : ["hold"]))
        #expect(await f.drainEvents == (leavesNoBudget ? ["begin"] : []))
        #expect(f.lines.count("[info] sand.reload reload: stopping the tool cache build of github part way, because the new config's warm runners leave its builder no memory or cores in the host budget; its new image and build record stay, so sand prepare or a later idle moment picks it up") == (leavesNoBudget ? 1 : 0))
        #expect(f.lines.count("[info] sand.reload \(waiting)") == (leavesNoBudget ? 0 : 1))
        #expect(f.lines.count("macOS slot") == 0)
    }

    // A suspended Linux builder holds no macOS slot, so warm macOS VMs that need both leave it for the new process.
    @Test func aLinuxBuildTheReloadSuspendsDrainsAtOnceWhateverTheWarmMacOSVMsNeed() async throws {
        let f = try await BuildReload(watch: true)
        var build = FakeReloadBuilds.build()
        build.platform = .ubuntu("24.04")
        f.builds.set {
            $0.build = build
            $0.warm = 2
        }
        await f.change()
        try await waitUntil("the drain") { await f.drainEvents == ["begin"] }

        #expect(f.builds.events == ["hold", "suspend"])
        #expect(f.lines.count("[info] sand.reload \(suspending)") == 1)
        #expect(f.lines.count("stopping the tool cache build") == 0)
    }

    @Test(arguments: ["the new config no longer uses it", "the new config changes what it holds", "the new config no longer serves the image it is built from"])
    func aBuildTheNewConfigDoesNotWantAsItIsIsCancelledAndTheDrainStarts(reason: String) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.unwanted = reason
        }
        await f.change()

        #expect(f.builds.events == ["discard"])
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("[info] sand.reload reload: cancelling the tool cache build of github: \(reason)") == 1)
    }

    @Test(arguments: [0, 1, 2])
    func aBuildSuspendedForAJobLetsTheDrainStartAtOnceAndIsStoppedWhenTheWarmVMsNeedEverySlot(warm: Int) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(suspended: true)
            $0.warm = warm
        }
        await f.change()

        #expect(await f.drainEvents == ["begin"])
        #expect(!f.builds.events.contains("suspend"))
        #expect(f.builds.events == (warm == 2 ? ["hold", "stop"] : ["hold"]))
        #expect(f.lines.count("[info] sand.reload reload: the tool cache build of github is suspended, and the new config still wants it as it is; the new process resumes it") == (warm == 2 ? 0 : 1))
        #expect(f.lines.count("[info] sand.reload \(stoppingForWarm)") == (warm == 2 ? 1 : 0))
    }

    @Test func aSuspendUnderWayWhenTheReloadComesIsLetFinishAndTheBuildThenStopped() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(suspending: true)
            $0.warm = 2
        }
        await f.change()
        #expect(await f.controller.isWaitingForBuild)
        #expect(f.builds.events == ["hold"])

        f.builds.set { $0.build = FakeReloadBuilds.build(suspended: true) }
        _ = await f.tick(after: .seconds(5))

        #expect(f.builds.events == ["hold", "stop"])
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("[info] sand.reload \(stoppingForWarm)") == 1)
    }

    @Test func aChangeThatNeedsEverySlotWhileTheReloadSuspendsTheBuildStopsItOnceSuspended() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.warm = 1
        }
        f.builds.holdsAnswer.withLock { $0 = true }
        await f.change()
        try await waitUntil("the suspend asked for") { f.builds.events == ["hold", "suspend"] }
        f.builds.set { $0.warm = 2 }
        await f.change(to: ReloadSamples.third)
        #expect(await f.drainEvents.isEmpty)

        f.builds.answerGate.open()
        try await waitUntil("the suspend") { f.builds.inSlot()?.suspended == true }
        _ = await f.tick()

        #expect(await f.controller.isDraining)
        #expect(f.builds.events == ["hold", "suspend", "stop"])
        #expect(f.lines.count("[info] sand.reload \(stoppingForWarm)") == 1)
    }

    @Test(arguments: [1, 2])
    func aBuilderAnEarlierSandLeftSuspendedIsStoppedOnlyWhenTheWarmVMsNeedEverySlot(warm: Int) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.leftSuspended = [.init(name: "github", platform: .macOS)]
            $0.warm = warm
        }
        await f.change()

        #expect(await f.drainEvents == ["begin"])
        #expect(f.builds.events == (warm == 2 ? ["stopSuspended"] : []))
        #expect(f.lines.count("[info] sand.reload \(stoppingForWarm)") == (warm == 2 ? 1 : 0))
    }

    // A Linux builder an earlier sand left suspended holds its state and its new image, so it stops part way once the
    // new config's warm VMs leave it no room in the host budget for good.
    @Test(arguments: [false, true])
    func aLinuxBuilderAnEarlierSandLeftSuspendedIsStoppedWhenTheWarmVMsLeaveItNoRoom(leavesNoBudget: Bool) async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.leftSuspended = [.init(name: "github", platform: .ubuntu("24.04"))]
            $0.leavesNoBudget = leavesNoBudget
        }
        await f.change()

        #expect(await f.drainEvents == ["begin"])
        #expect(f.builds.events == (leavesNoBudget ? ["stopSuspended"] : []))
        #expect(f.lines.count("[info] sand.reload reload: stopping the tool cache build of github part way, because the new config's warm runners leave its builder no memory or cores in the host budget") == (leavesNoBudget ? 1 : 0))
    }

    @Test func aSIGHUPDuringTheWaitStopsTheBuildPartWayAndDrainsAtOnce() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()
        #expect(await f.controller.isWaitingForBuild)

        _ = await f.controller.handle(.hangup)

        #expect(f.builds.events == ["hold", "stop"])
        #expect(await f.drainEvents == ["begin"])
        #expect(await f.controller.isDraining)
        #expect(f.lines.count("[info] sand.reload reload: cancelling the tool cache build of github: SIGHUP during the wait") == 1)
    }

    @Test func aChangeBackDuringTheWaitCallsTheReloadOffAndReleasesTheHold() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()
        await f.change(to: ReloadSamples.first)

        #expect(f.builds.events == ["hold", "releaseHold"])
        #expect(await f.drainEvents.isEmpty)
        #expect(!(await f.controller.isWaitingForBuild))
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) is back to the running config") == 1)
    }

    @Test func anInvalidChangeDuringTheWaitCallsItOff() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()
        f.checker.answer(ReloadSamples.third, .invalid(.content, ["[error] runners[0]: bad"]))
        await f.change(to: ReloadSamples.third)

        #expect(f.builds.events == ["hold", "releaseHold"])
        #expect(await f.drainEvents.isEmpty)
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) is no longer valid") == 1)
    }

    @Test func aChangeDuringTheWaitThatNoLongerWantsTheBuildCancelsItAndDrains() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()
        f.builds.set { $0.unwanted = "the new config no longer uses it" }
        await f.change(to: ReloadSamples.third)

        #expect(f.builds.events == ["hold", "discard"])
        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("reload: cancelling the tool cache build of github: the new config no longer uses it") == 1)
    }

    @Test func aDrainToStopDuringTheWaitTakesTheReloadOver() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "suspension is not proven on this Mac for macOS builders on NAT")
            $0.warm = 1
        }
        await f.change()

        f.controller.drainToStop()
        _ = await f.controller.handle(.drainToStop(.sigusr1))

        #expect(await f.controller.isDrainingToStop)
        #expect(await f.drainEvents == ["begin stop"])
        #expect(f.lines.count("drain to stop: started by SIGUSR1 during a reload, which is dropped") == 1)
        _ = await f.tick(after: .seconds(5))
        #expect(f.builds.events == ["hold"])
    }

    @Test func aRefusedSuspendFallsBackToTheWaitAndIsAskedAgainOnlyAfter5Minutes() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.answer = .refused("the free disk (3.0 GB) does not hold the builder's memory (4.3 GB), which a suspend writes to disk")
            $0.warm = 1
        }
        await f.change()
        try await waitUntil("the wait after the refusal") { f.lines.count("[info] sand.reload \(waiting)") == 1 }
        #expect(await f.drainEvents.isEmpty)

        _ = await f.tick(after: .seconds(299))
        #expect(f.builds.events == ["hold", "suspend"])
        f.builds.set { $0.answer = .suspended(running: 400) }
        _ = await f.tick(after: .seconds(1))

        try await waitUntil("the drain") { await f.controller.isDraining }
        #expect(f.builds.events == ["hold", "suspend", "suspend"])
        #expect(f.lines.count(suspending) == 2)
    }

    @Test func aSuspendRefusedForNowIsAskedAgainAtOnceWithoutAnotherLine() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.answer = .notNow("the script step holds a network connection")
            $0.warm = 1
        }
        await f.change()
        try await waitUntil("the suspend asked again") { f.builds.events.filter { $0 == "suspend" }.count >= 3 }
        #expect(await f.drainEvents.isEmpty)

        f.builds.set { $0.answer = .suspended(running: 400) }

        try await waitUntil("the drain") { await f.controller.isDraining }
        #expect(f.lines.count(suspending) == 1)
        #expect(f.lines.count("[info] sand.reload reload: the tool cache build of github cannot be suspended at this moment (the script step holds a network connection); sand asks again at its next polls") == 1)
        #expect(f.lines.count("[info] sand.reload reload: suspended the tool cache build of github at a moment it could be suspended; the new process resumes it") == 1)
        #expect(f.lines.count("reload: waiting for") == 0)
    }

    // The quiet window counts from the reload's first refusal, so a reload called off takes it along.
    @Test func aReloadCalledOffAfterARefusalForNowTakesItsQuietWindowAlong() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.answer = .notNow("the script step holds a network connection")
            $0.warm = 1
        }
        await f.change()
        try await waitUntil("the suspend asked again") { f.builds.events.filter { $0 == "suspend" }.count >= 2 }

        await f.change(to: ReloadSamples.first)

        try await waitUntil("the hold released") { f.builds.events.contains("releaseHold") }
        let events = f.builds.events.filter { $0 != "suspend" }
        #expect(events == ["hold", "noRequestWaits", "releaseHold"])
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) is back to the running config") == 1)
    }

    @Test func aBuildThatStartsAgainFromAnEmptyImageIsSaidToWhenStoppedForWarmRunners() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.warm = 2
            $0.startsAgain = "github has a script, and sand cannot know what it had half written"
        }
        await f.change()

        #expect(f.lines.count("[info] sand.reload reload: stopping the tool cache build of github part way, because the new config's warm runners need its macOS slot; the next build starts again from an empty image, because github has a script, and sand cannot know what it had half written") == 1)
    }

    @Test func aBuildThatBecomesSuspendableDuringTheWaitIsSuspendedThen() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build(blocker: "its prepare step has not copied the share onto the builder's own disk yet")
            $0.warm = 1
        }
        await f.change()
        #expect(f.lines.count(waiting) == 1)

        f.builds.set { $0.build = FakeReloadBuilds.build() }
        _ = await f.tick(after: .seconds(5))

        try await waitUntil("the drain") { await f.controller.isDraining }
        #expect(f.builds.events == ["hold", "suspend"])
        #expect(f.lines.count(suspending) == 1)
    }

    @Test func aSuspendThatFailsHasStoppedTheBuildPartWayAndTheDrainStarts() async throws {
        let f = try await BuildReload(watch: true)
        f.builds.set {
            $0.build = FakeReloadBuilds.build()
            $0.answer = .stopped("tart suspend failed: Error: SuspendFailed")
        }
        await f.change()

        try await waitUntil("the drain") { await f.controller.isDraining }
        #expect(f.lines.count("[info] sand.reload reload: the tool cache build of github ended (stopped part way); draining for reload") == 1)
    }
}
