import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct SchedulerDrainTests {
    private static let od1 = "macos-27-od1"
    private static let od2 = "macos-27-od2"

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainBootsNothingForAQueuedJobAndEndingItBootsAgain(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.beginDrain(purpose: purpose)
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

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainStopsAnIdleRunnerByTheRuleAndLeavesABusyOne(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)
        f.demand.setJobs([])

        await f.scheduler.beginDrain(purpose: purpose)
        await f.scheduler.step()
        try await f.waitFor("the DELETE") { f.log.count("DELETE 42") == 1 }
        try await f.waitForPhase(Self.od2, "removing")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1, waitingForGitHub: 1))
        #expect(f.lines.count("\(purpose.name): stopping 1 idle or booting on-demand runners") == 1)

        try await f.waitForVetoWindow(Self.od2)
        try await f.advance(.seconds(10))
        try await f.waitForPhase(Self.od2, nil)
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1))
        #expect(await f.scheduler.bootDelays.isEmpty)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
        #expect(await f.scheduler.runnerPhases[Self.od1]?.name == "busy")

        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.waitFor("the drain to be quiet") { await f.scheduler.drainStatus().quiet }
        #expect(f.registrations.registeredNames.count == 2)
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aRemovalGitHubNeverConfirmsCountsAsQuietAfterTheLimit(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture()
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500"))
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.demand.setJobs([])

        await f.scheduler.beginDrain(purpose: purpose)
        await f.scheduler.step()
        try await f.waitForPhase(Self.od1, "removing")
        #expect(await f.scheduler.drainStatus() == DrainStatus(waitingForGitHub: 1))
        try await f.advance(Drain.removalLimit - .seconds(1))
        #expect(await f.scheduler.drainStatus() == DrainStatus(waitingForGitHub: 1))
        try await f.advance(.seconds(1))
        #expect(await f.scheduler.drainStatus().quiet)
        #expect(await f.scheduler.drainStatus() == DrainStatus(leftBehind: purpose == .stop ? 1 : 0))
        #expect(f.lines.count("\(purpose.name): GitHub has not confirmed the removal of \(Self.od1)") == 1)
        #expect(f.lines.count("; \(purpose.shutdown) tries once more and keeps its record") == 1)
        #expect(try await f.sessions.session(1).terminated == false)
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainStopsARunnerThatIsStillBooting(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture()
        let release = Latch()
        f.host.onTart("clone") { _ in await release.wait() }
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitForPhase(Self.od1, "cloning")

        await f.scheduler.beginDrain(purpose: purpose)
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
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1))

        f.manual.advance(by: .seconds(1))
        try await f.sessions.session(1).end(exitCode: 0)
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
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.sessions.session(1).end(exitCode: 0)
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
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.sessions.session(1).end(exitCode: 0)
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
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)
        await f.scheduler.beginDrain()
        await f.scheduler.step()
        try await f.sessions.session(2).print("Running job: build")
        try await f.waitForPhase(Self.od2, "busy")
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 2))

        try await f.sessions.session(1).end(exitCode: 0)
        try await f.sessions.session(2).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.waitForPhase(Self.od2, nil)
        #expect(await f.scheduler.drainStatus().quiet)
    }

    @Test func theDrainReportsTheSchedulerWithItsWarmHandles() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([])

        let drain = Drain(handles: [], scheduler: f.scheduler)
        await drain.begin()
        let busy = await drain.status()
        #expect(busy.onDemandJobs == 1)
        #expect(!busy.quiet)
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("the drain to be quiet") { await drain.status().quiet }
        await drain.callOff()
    }

    // A sand started again after a kill can get SIGUSR1 before its cleanup has listed the VMs, whose jobs may run.
    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainToStopWaitsForRecordsTheStartCleanupHasNotTakenUp(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        try await f.runVM(Self.od1)
        f.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))
        await f.scheduler.beginDrain(purpose: purpose)
        #expect(await f.scheduler.drainStatus() == (purpose == .stop ? DrainStatus(stopping: 1) : DrainStatus()))

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the kept record") { (try? f.recorded(Self.od1))?.phase == "kept" }
        #expect(await f.scheduler.drainStatus() == DrainStatus(onDemandJobs: 1))
        work.cancel()
        await work.value
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainToStopCountsARecordWhoseAppIsGoneAndWaitsForAHeldOne(_ purpose: DrainPurpose) async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [
            SchedulerFixture.record(Self.od1, app: .appId(99)),
            SchedulerFixture.record(Self.od2, runnerName: nil, runnerId: nil, phase: "cloning"),
        ]))
        try await f.runVM(Self.od1)
        let work = Task { await f.scheduler.run() }
        try await f.waitFor("both records taken up") { await f.scheduler.runnerPhases.count == 2 }
        await f.scheduler.beginDrain(purpose: purpose)

        #expect(await f.scheduler.drainStatus() == (purpose == .stop ? DrainStatus(stopping: 1, leftBehind: 1) : DrainStatus()))
        #expect(await f.scheduler.recordedVMs().sorted() == [Self.od1, Self.od2])
        work.cancel()
        await work.value
    }
}
