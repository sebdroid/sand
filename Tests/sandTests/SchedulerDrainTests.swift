import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct SchedulerDrainTests {
    private static let od1 = "macos-27-od1"
    private static let od2 = "macos-27-od2"

    @Test func aDrainBootsNothingForAQueuedJobAndEndingItBootsAgain() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        try await f.settlePolls()
        try await f.advance(.seconds(30))

        #expect(f.registrations.registeredNames.isEmpty)
        #expect(f.log.count("tart clone") == 0)
        #expect(await f.scheduler.drainStatus().quiet)

        await f.scheduler.endDrain()
        try await f.waitFor("a poll after the drain ends") { f.demand.pollCount >= 1 }
        try await f.settlePolls()
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
    }

    @Test func aDrainStopsAnIdleRunnerByTheRuleAndLeavesABusyOne() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)
        f.demand.setJobs([])

        await f.scheduler.beginDrain()
        await f.scheduler.step()
        try await f.waitFor("the DELETE") { f.log.count("DELETE 42") == 1 }
        try await f.waitForPhase(Self.od2, "removing")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1, waitingForGitHub: 1))
        #expect(f.lines.count("reload: stopping 1 idle or booting on-demand runners") == 1)

        // The veto window starts from the clock when the delete's answer is handled, so it must not be advanced sooner.
        try await f.waitFor("the delete's answer") { f.lines.count("deleted runner") == 1 }
        try await f.advance(.seconds(10))
        try await f.waitForPhase(Self.od2, nil)
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1))
        #expect(await f.scheduler.bootDelays.isEmpty)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
        #expect(await f.scheduler.runnerPhases[Self.od1]?.name == "busy")

        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.waitFor("the drain to be quiet") { await f.scheduler.drainStatus().quiet }
        #expect(f.registrations.registeredNames.count == 2)
    }

    @Test func aRemovalGitHubNeverConfirmsCountsAsQuietAfterTheLimit() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500"))
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.demand.setJobs([])

        await f.scheduler.beginDrain()
        await f.scheduler.step()
        try await f.waitForPhase(Self.od1, "removing")
        #expect(await f.scheduler.drainStatus() == DrainStatus(waitingForGitHub: 1))
        try await f.advance(Drain.removalLimit - .seconds(1))
        #expect(await f.scheduler.drainStatus() == DrainStatus(waitingForGitHub: 1))
        try await f.advance(.seconds(1))
        #expect(await f.scheduler.drainStatus().quiet)
        #expect(await f.scheduler.drainStatus().quiet)
        #expect(f.lines.count("GitHub has not confirmed the removal of \(Self.od1)") == 1)
        #expect(!f.sessions.session(1).terminated)
    }

    @Test func aDrainStopsARunnerThatIsStillBooting() async throws {
        let f = try await SchedulerFixture()
        let release = Latch()
        f.host.onTart("clone") { _ in await release.wait() }
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitForPhase(Self.od1, "cloning")

        await f.scheduler.beginDrain()
        await f.scheduler.step()
        release.open()
        try await f.waitForPhase(Self.od1, nil)
        #expect(f.registrations.registeredNames.isEmpty)
        #expect(await f.scheduler.drainStatus().quiet)
    }

    @Test func aDrainPollsOnlyWhileARunnerCouldHoldAJob() async throws {
        let f = try await SchedulerFixture()
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))
        #expect(f.demand.pollCount == 0)
    }

    @Test func aTakeThatEndsDuringADrainIsNotWaitedForAndItsPollStillComes() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1))

        f.manual.advance(by: .seconds(1))
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        #expect(await f.scheduler.drainStatus().quiet)
        try await f.settlePolls()
        let polls = f.demand.pollCount
        try await f.advance(.seconds(9))
        try await f.waitFor("the take's poll during the drain") { f.demand.pollCount == polls + 1 }
        try await f.settlePolls()
        #expect(f.demand.recheckCount == 1)
        #expect(f.log.count("tart clone") == 1)

        await f.scheduler.endDrain()
        try await f.waitFor("the boot once the drain ends and that poll still listed the job") { f.demand.recheckCount == 2 }
    }

    @Test func anEndedTakeStillHoldsItsJobAfterADrainUntilItRunsOut() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        f.demand.setUnread([7001])
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.settlePolls()
        try await f.advance(.seconds(15))

        await f.scheduler.endDrain()
        try await f.waitFor("the take holding the job after the drain") { f.lines.count("job 7001: \(Self.od1) took a job and ended, likely this one") == 1 }
        try await f.settlePolls()
        try await f.advance(.seconds(14))
        #expect(f.demand.recheckCount == 1)
        try await f.advance(.seconds(2))
        try await f.waitFor("the boot once the take runs out") { f.demand.recheckCount == 2 }
    }

    @Test func anEndedTakeThatRunsOutDuringADrainHoldsNothingAfterIt() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        f.demand.setUnread([7001])
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.settlePolls()
        for _ in 0..<7 {
            try await f.advance(.seconds(5))
        }
        #expect(await f.scheduler.drainStatus().quiet)

        await f.scheduler.endDrain()
        try await f.waitFor("the boot after the drain") { f.demand.recheckCount == 2 }
        #expect(f.lines.count("took a job and ended") == 0)
    }

    @Test func aBusyRunnerWithATakeCountsOnceAndItsEndQuietsTheDrain() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        f.sessions.session(2).print("Running job: build")
        try await f.waitForPhase(Self.od2, "busy")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 2))

        f.sessions.session(1).end(exitCode: 0)
        f.sessions.session(2).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.waitForPhase(Self.od2, nil)
        #expect(await f.scheduler.drainStatus().quiet)
    }

    @Test func theDrainReportsTheSchedulerWithItsWarmHandles() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([])

        let drain = Drain(handles: [], scheduler: f.scheduler)
        await drain.begin()
        let busy = await drain.status()
        #expect(busy.onDemandJobs == 1)
        #expect(!busy.quiet)
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("the drain to be quiet") { await drain.status().quiet }
        await drain.callOff()
    }
}
