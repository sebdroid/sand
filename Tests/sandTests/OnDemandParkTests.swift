import Foundation
import Synchronization
import Testing
@testable import sand

/// Holds every call that waits in it until the test opens it, or until the waiting task is cancelled.
private final class ParkGate: Sendable {
    private let state = Mutex<(open: Bool, waiting: [UUID: CheckedContinuation<Void, Never>], entered: Int)>((false, [:], 0))

    var entered: Int {
        state.withLock { $0.entered }
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state -> Bool in
                    state.entered += 1
                    guard !state.open else {
                        return true
                    }
                    state.waiting[id] = continuation
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandParkTests {
    private static let od1 = "macos-27-od1"
    private static let typeKey = TypeKey.runnerType(0)
    private static let type = ParkUnit.runnerType(named: "macos-27")
    private static let work = ParkUnit.route(typeNamed: "macos-27", server: "work")
    private static let home = ParkUnit.route(typeNamed: "macos-27", server: "home")
    private static let twoServers = SchedulerFixture.defaultTypes + """

        github:
          - name: work
            appId: 1
            privateKeyPath: /dev/null
            organizations: [ios]
          - name: home
            appId: 1
            privateKeyPath: /dev/null
            organizations: [mac]
        """

    private static let limit = "Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded"
    private static let builder = ToolCacheBuildSpec.builderPrefix + "0a1b2c3d4e5f"

    enum LimitRefusal: CaseIterable, Sendable {
        case besideASuspendedBuilder
        case withNoBuilderSuspended
        case besideASuspendedBuilderWhileTwoOtherMacOSVMsRun
    }

    /// The VM fails `seconds.count` times, and after each failure the clock moves past the type's backoff.
    private func failVMs(_ f: SchedulerFixture, backoffs seconds: [Int], from first: Int = 1) async throws {
        for (offset, wait) in seconds.enumerated() {
            let failure = first + offset
            try await f.waitFor("failure \(failure)") { await f.scheduler.typeBackoffs[Self.typeKey]?.failures == failure }
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(wait))
        }
    }

    @Test func onDemandTypeParksAfterThreeFailedBoots() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.host.failTart("clone", times: 3)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await failVMs(f, backoffs: [10, 20, 40])
        #expect(await parks.park(of: Self.type)?.failures == 3)

        f.demand.setJobs([f.job(7001), f.job(7002)])
        try await f.advance(.seconds(300))
        try await f.advance(.seconds(30))

        #expect(f.log.count("tart clone") == 3)
        #expect(f.lines.count("[warning] sand.park runner type macos-27 is parked after 3 failed VMs in a row (last \(Self.od1), clone: ") == 1)
        #expect(f.lines.count("[info] sand.on-demand job 7002: type macos-27 is parked until the config is reloaded or sand restarts, after 3 failed VMs in a row: clone: ") == 1)
    }

    @Test func imagePullFailuresDoNotPark() async throws {
        let runner = try await OnDemandFixture()
        #expect(await runner.tracker.rechecked(.queued(runner.job)))
        await runner.tracker.failed(stage: "prepare", error: "tart pull failed")
        #expect(runner.reports.all.contains(.typeFailed("prepare: tart pull failed", counts: .uncounted)))

        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("run.sh") { f.sessions.count == 1 }
        for _ in 1...5 {
            await f.scheduler.runner(Self.od1, reported: .typeFailed("prepare: tart pull failed", counts: .uncounted))
        }

        #expect(await f.scheduler.typeBackoffs[Self.typeKey]?.failures == 5)
        #expect(await parks.all().isEmpty)
    }

    @Test func registrationFailuresDoNotPark() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        let key = RegistrationKey(type: Self.typeKey, scope: ScopeKey(apiURL: "https://api.github.com", scope: .organization("ios")))
        f.registrations.onRegister({ _ in .failed("runner group macos not found") })
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        for (failure, seconds) in [10, 20, 40].enumerated() {
            try await f.waitFor("registration failure \(failure + 1)") { await f.scheduler.registrationBackoffs[key]?.failures == failure + 1 }
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(seconds))
        }
        f.registrations.onRegister({ _ in .nameTaken })
        try await f.waitFor("registration failure 4") { await f.scheduler.registrationBackoffs[key]?.failures == 4 }
        try await f.waitForPhase(Self.od1, nil)

        #expect(await parks.all().isEmpty)
        #expect(await parks.failed(Self.type, vm: "x", error: "e") == nil)
    }

    @Test func listeningClearsTheCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.host.failTart("clone", times: 2)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await failVMs(f, backoffs: [10, 20])
        try await f.listen(session: 1, vm: Self.od1)

        #expect(await parks.failed(Self.type, vm: "macos-27-od2", error: "boot: the VM got no IP address") == nil)
        #expect(await parks.failed(Self.type, vm: "macos-27-od3", error: "boot: the VM got no IP address") == nil)
    }

    @Test func aBusyRunnerClearsTheCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.host.failTart("clone", times: 2)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await failVMs(f, backoffs: [10, 20])
        try await f.waitFor("run.sh") { f.sessions.count == 1 }
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")

        #expect(await parks.failed(Self.type, vm: "macos-27-od2", error: "boot: the VM got no IP address") == nil)
        #expect(await parks.failed(Self.type, vm: "macos-27-od3", error: "boot: the VM got no IP address") == nil)
    }

    @Test func failuresOnTwoServersCountForOneType() async throws {
        let f = try await SchedulerFixture(yaml: Self.twoServers, clientEntries: [[0], [1]], parking: true)
        let parks = try #require(f.parks)
        let workJob = f.job(7001)
        let homeJob = f.job(8001, route: 1, scope: .organization("mac"))
        f.host.failTart("clone", times: 3)
        f.clients[0].setJobs([workJob])

        await f.scheduler.step()
        try await f.waitFor("failure 1") { await f.scheduler.typeBackoffs[Self.typeKey]?.failures == 1 }
        try await f.waitForPhase(Self.od1, nil)
        // The next tick plans from the last poll, which still lists the first server's job. The recheck stops that
        // boot before it clones: a clone that fails after its boot was called off is not counted as a failure.
        f.clients[0].setJobs([])
        f.clients[0].setRecheck(.gone, forJob: workJob.job.id)
        f.clients[1].setJobs([homeJob])
        try await f.advance(.seconds(30))
        try await failVMs(f, backoffs: [20, 40], from: 2)
        #expect(await parks.park(of: Self.type)?.failures == 3)

        f.clients[0].setJobs([workJob])
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))

        #expect(f.log.count("tart clone") == 3)
        #expect(f.lines.count("[info] sand.on-demand job 7001: type macos-27 is parked until the config is reloaded or sand restarts") == 1)
        #expect(f.lines.count("[info] sand.on-demand job 8001: type macos-27 is parked until the config is reloaded or sand restarts") == 1)
    }

    // A runner that never listens can be its server's doing, so it parks the type on that server only.
    @Test func aRunnerThatNeverListensParksItsTypeOnThatServerOnly() async throws {
        let f = try await SchedulerFixture(yaml: Self.twoServers, clientEntries: [[0], [1]], parking: true)
        let parks = try #require(f.parks)
        f.clients[1].setJobs([f.job(8001, route: 1, scope: .organization("mac"))])

        await f.scheduler.step()
        for (number, seconds) in [10, 20, 40].enumerated() {
            try await f.waitFor("run.sh session \(number + 1)") { f.sessions.count == number + 1 }
            f.sessions.session(number + 1).end(exitCode: 1)
            try await f.waitFor("failure \(number + 1)") { await f.scheduler.typeBackoffs[Self.typeKey]?.failures == number + 1 }
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(seconds))
        }
        #expect(await parks.park(of: Self.home)?.failures == 3)
        #expect(await parks.park(of: Self.type) == nil)
        #expect(f.lines.count("[warning] sand.park runner type macos-27 on home is parked after 3 failed VMs in a row (last \(Self.od1), run.sh ended (exit 1) without a job)") == 1)

        f.clients[0].setJobs([f.job(7001)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 4, vm: Self.od1)

        #expect(await parks.park(of: Self.home) != nil)
        #expect(f.sessions.count == 4)
        #expect(f.lines.count("[info] sand.on-demand job 8001: type macos-27 on home is parked until the config is reloaded or sand restarts, after 3 failed VMs in a row: run.sh ended (exit 1) without a job") == 1)
    }

    @Test func stopsAndDrainsDoNotCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        let gate = ParkGate()
        f.host.onTart("clone") { _ in await gate.wait() }

        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("the first clone") { gate.entered == 1 }
        f.demand.setJobs([])
        try await f.advance(.seconds(30))
        try await f.waitForPhase(Self.od1, nil)

        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.waitFor("the second clone") { gate.entered == 2 }
        await f.scheduler.beginDrain()
        try await f.waitForPhase(Self.od1, nil)
        await f.scheduler.endDrain()

        try await f.advance(.seconds(30))
        try await f.waitFor("the third clone") { gate.entered == 3 }
        await f.scheduler.shutdown()

        #expect(await parks.all().isEmpty)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
        #expect(await parks.failed(Self.type, vm: "x", error: "e") == nil)
        #expect(await parks.failed(Self.type, vm: "y", error: "e") == nil)
    }

    // A runner removed idle without the marker keeps today's backoff and stays out of the park.
    @Test func idleStopWithoutTheMarkerDoesNotCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("run.sh") { f.sessions.count == 1 }
        try await f.waitForPhase(Self.od1, "starting")
        f.manual.advance(by: .seconds(120))
        await f.scheduler.tick()
        try await f.waitForPhase(Self.od1, "listening")
        try await f.advance(.seconds(300))
        try await f.waitFor("the idle removal") { f.log.count("DELETE") == 1 }

        #expect(await f.scheduler.typeBackoffs[Self.typeKey]?.failures == 1)
        #expect(await parks.all().isEmpty)
        for unit in [Self.type, Self.work] {
            #expect(await parks.failed(unit, vm: "x", error: "e") == nil)
            #expect(await parks.failed(unit, vm: "y", error: "e") == nil)
        }
    }

    @Test func runShEndingAfterTheMarkerDoesNotCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.sessions.session(1).end(exitCode: 1)
        try await f.waitForPhase(Self.od1, nil)

        #expect(await f.scheduler.typeBackoffs[Self.typeKey]?.failures == 1)
        #expect(await parks.failed(Self.work, vm: "x", error: "e") == nil)
        #expect(await parks.failed(Self.work, vm: "y", error: "e") == nil)
    }

    // Apple's limit refused the boot in a slot that sand's own suspended builder should have left free.
    @Test func bootsRefusedAtTheLimitBesideASuspendedBuilderParkNothing() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        f.host.placeSuspended(Self.builder)
        f.host.endTartRun(stderr: Self.limit) { $0.contains(Self.od1) }
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await failVMs(f, backoffs: [10, 20, 40])
        try await f.waitFor("failure 4") { await f.scheduler.typeBackoffs[Self.typeKey]?.failures == 4 }

        #expect(f.host.runCount(Self.od1) == 4)
        #expect(await parks.all().isEmpty)
        #expect(await parks.failed(Self.type, vm: "x", error: "e") == nil)
        #expect(await parks.failed(Self.type, vm: "y", error: "e") == nil)
        #expect(f.lines.count("[warning] sand.park") == 0)
    }

    @Test(arguments: LimitRefusal.allCases)
    func aBootRefusedAtTheLimitCountsUnlessSandsOwnSuspendedBuilderLeftTheSlot(_ refusal: LimitRefusal) async throws {
        let f = try await OnDemandFixture()
        switch refusal {
        case .besideASuspendedBuilder:
            f.host.placeSuspended(Self.builder)
        case .withNoBuilderSuspended:
            break
        case .besideASuspendedBuilderWhileTwoOtherMacOSVMsRun:
            f.host.placeSuspended(Self.builder)
            f.host.place("by-hand-1", running: true)
            f.host.place("by-hand-2", running: true)
        }
        f.host.endTartRun(stderr: Self.limit) { $0.contains(OnDemandFixture.vm) }
        let stops = Box(0)
        f.limitRefusals.onRefusedBesideSuspendedBuilder { stops.update { $0 += 1 } }

        await f.start().value

        let expected: RunnerReport = refusal == .besideASuspendedBuilder
            ? .typeFailed("boot: \(OnDemandRunnerError.refusedBesideSuspendedBuilder)", counts: .uncounted)
            : .typeFailed("boot: \(OnDemandRunnerError.ipNotReady)", counts: .vm)
        #expect(f.reports.all.contains(expected))
        #expect(stops.get == (refusal == .besideASuspendedBuilder ? 1 : 0))
    }
}
