import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandSchedulerTests {
    private static let od1 = "macos-27-od1"
    private static let od2 = "macos-27-od2"
    private static let type = TypeKey.runnerType(0)
    private static let scope = ScopeKey(apiURL: "https://api.github.com", scope: .organization("ios"))

    // MARK: Polling

    @Test func aClientPollsNoSoonerThanItsInterval() async throws {
        let f = try await SchedulerFixture()

        await f.scheduler.step()
        try await f.settlePolls()
        #expect(f.demand.pollCount == 1)

        try await f.advance(.seconds(29))
        #expect(f.demand.pollCount == 1)

        try await f.advance(.seconds(1))
        #expect(f.demand.pollCount == 2)
    }

    @Test func aVMThatEndsMakesItsClientPollAtOnce() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        let polls = f.demand.pollCount

        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([])
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)

        try await f.waitFor("a poll after the VM ended") { f.demand.pollCount > polls }
        #expect(try f.index("tart delete \(Self.od1)") < f.log.last("tart list") ?? 0)
    }

    @Test func nothingPollsWhileNoSlotCouldTakeABoot() async throws {
        let f = try await SchedulerFixture(warmReservations: ["warm-a", "warm-b"])
        f.demand.setSucceeds(false)

        await f.scheduler.step()
        for _ in 0..<10 {
            try await f.advance(.seconds(30))
        }

        #expect(f.demand.pollCount == 0)
        #expect(f.lines.count("no successful poll") == 0)
    }

    @Test func aStalledPollOfOneClientDelaysNeitherABootNorAStopForAnother() async throws {
        let f = try await SchedulerFixture(
            yaml: SchedulerFixture.defaultTypes + """

                github:
                  - name: work
                    appId: 1
                    privateKeyPath: /dev/null
                    organizations: [ios]
                  - name: other
                    serverUrl: https://example.ghe.com
                    appId: 2
                    privateKeyPath: /dev/null
                    organizations: [platform]
                """,
            clientEntries: [[0], [1]]
        )
        let stalled = f.clients[0]
        let other = f.clients[1]
        stalled.holdPolls { try? await Task.sleep(for: .seconds(3_600)) }
        other.setJobs([f.job(8001, route: 1, scope: .organization("platform"))])

        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        #expect(f.registrations.registeredNames.count == 1)

        f.manual.advance(by: .seconds(300))
        await f.scheduler.tick()
        try await f.waitFor("the idle stop") { f.log.count("DELETE 42") == 1 }

        #expect(stalled.pollCount == 1)
        #expect(await f.scheduler.pollsInFlight == 1)
    }

    @Test func aStalePollWarnsOnceAfterTwoAndAHalfIntervalsAndRecoversOnce() async throws {
        let f = try await SchedulerFixture()
        f.demand.setSucceeds(false)

        await f.scheduler.step()
        try await f.settlePolls()
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))
        #expect(f.lines.count("no successful poll of work") == 0)

        try await f.advance(.seconds(15))
        #expect(f.lines.count("no successful poll of work for 1m 15s (none since sand started)") == 1)
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))
        #expect(f.lines.count("no successful poll of work") == 1)

        f.demand.setSucceeds(true)
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))
        #expect(f.lines.count("polls of work succeed again") == 1)
        #expect(f.lines.count("no successful poll of work") == 1)
    }

    // MARK: Rechecks

    @Test(arguments: [JobRecheck.gone, .notQueued(status: "completed", conclusion: "cancelled")])
    func aRecheckThatIsNotQueuedReleasesTheSlotAndWaitsForTheNextPoll(_ answer: JobRecheck) async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        f.demand.setRecheck(answer)

        await f.scheduler.step()
        try await f.waitFor("the recheck") { f.demand.recheckCount == 1 }
        try await f.waitForPhase(Self.od1, nil)
        try await f.settlePolls()
        #expect(await f.slots.holders().isEmpty)
        #expect(f.log.count("tart clone") == 0)

        try await f.advance(.seconds(10))
        try await f.advance(.seconds(10))
        #expect(f.demand.recheckCount == 1)
        #expect(f.lines.count("no boot for job 7001: \(OnDemandScheduler.describe(answer))") == 1)

        try await f.advance(.seconds(10))
        try await f.waitFor("the second recheck") { f.demand.recheckCount == 2 }
    }

    @Test func aHeldRecheckBlocksTheScopeUntilTheHoldEnds() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        let hold = Hold(until: f.manual.at(.seconds(120)), untilDate: f.manual.startDate.addingTimeInterval(120), reason: .rateLimited)
        f.demand.setRecheck(.held(hold))

        await f.scheduler.step()
        try await f.waitFor("the recheck") { f.demand.recheckCount == 1 }
        try await f.waitForPhase(Self.od1, nil)
        f.demand.setRecheck(nil)

        try await f.advance(.seconds(30))
        try await f.advance(.seconds(30))
        #expect(f.demand.recheckCount == 1)
        #expect(f.lines.count("[info] sand.on-demand job 7001: organization ios blocked: rate limited until") == 1)

        try await f.advance(.seconds(60))
        try await f.waitFor("the boot after the hold") { f.demand.recheckCount == 2 }
    }

    // MARK: Taken jobs

    private static let linuxTypes = """
        runnerTypes:
          - name: linux
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              guest: linux
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            maxRunners: 2
        """

    // In testing, the first on-demand job: run.sh printed Running job: a second after Listening for Jobs, the
    // pass that followed still had the poll from before the boot, and the recheck still answered queued.
    @Test func aPassRightAfterTheRunnerTakesItsJobBootsNoSecondVM() async throws {
        let f = try await SchedulerFixture(yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub)
        f.demand.setJobs([f.job(700000001, queuedFor: 29, labels: ["self-hosted", "linux"])])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: "linux-od1")
        try await f.waitFor("the pass after listening") { f.lines.count("[info] sand.on-demand job 700000001: served by linux-od1 (listening)") == 1 }
        let decisions = f.decisionLines(job: 700000001)

        try await f.sessions.session(1).print("Running job: hello")
        try await f.waitForPhase("linux-od1", "busy")
        try await f.waitFor("the pass after the take") { f.decisionLines(job: 700000001) > decisions }

        #expect(await f.phase("linux-od2") == nil)
        #expect(f.lines.count("VM linux-od2") == 0)
        #expect(f.demand.recheckCount == 1)
        #expect(f.lines.count("[info] sand.on-demand job 700000001: linux-od1 has just taken a job, likely this one; no boot until a poll shows which") == 1)

        f.manual.advance(by: .seconds(5))
        await f.scheduler.step()
        try await f.settlePolls()
        #expect(await f.phase("linux-od2") == nil)

        f.demand.setJobs([])
        f.demand.setBusy([f.registrations.registeredNames[0]])
        try await f.advance(.seconds(25))
        #expect(await f.phase("linux-od2") == nil)
        #expect(f.demand.recheckCount == 1)
    }

    @Test func aPollThatDidNotReadTheJobAgainKeepsTheTakeUntilItsEnd() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        try await f.advance(.seconds(15))

        try await f.sessions.session(1).print("Running job: deploy")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7001: \(Self.od1) has just taken a job") == 1 }
        f.demand.setSucceeds(false)
        try await f.advance(.seconds(15))
        #expect(await f.phase(Self.od2) == nil)
        #expect(f.demand.recheckCount == 1)

        try await f.advance(.seconds(15))
        #expect(f.demand.recheckCount == 1)
        try await f.advance(.milliseconds(100))
        try await f.waitFor("the boot once the take ended") { f.demand.recheckCount == 2 }
    }

    @Test func aSuccessfulPollThatDidNotReadTheJobAgainKeepsTheTakeUntilItsEnd() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        try await f.sessions.session(1).print("Running job: deploy")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7001: \(Self.od1) has just taken a job") == 1 }
        f.demand.setUnread([7001])
        try await f.advance(.seconds(10))
        #expect(f.demand.pollCount == 2)
        try await f.advance(.seconds(20))
        #expect(f.demand.recheckCount == 1)

        try await f.advance(.milliseconds(100))
        try await f.waitFor("the boot once the take ended") { f.demand.recheckCount == 2 }
    }

    @Test func aRunnerThatTookAnotherJobLeavesItsOwnJobWaitingForThePollTenSecondsLater() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        try await f.sessions.session(1).print("Running job: deploy")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7001: \(Self.od1) has just taken a job") == 1 }
        try await f.advance(.seconds(9))
        #expect(f.demand.pollCount == 1)
        #expect(f.demand.recheckCount == 1)

        f.demand.setBusy([f.registrations.registeredNames[0]])
        try await f.advance(.seconds(1))
        try await f.waitFor("the boot for the job still queued") { f.demand.recheckCount == 2 }
        #expect(f.demand.pollCount == 2)
        #expect(f.manual.clock.instant() == f.manual.at(.seconds(10)))
    }

    @Test func aWarmRunnersTakeHoldsTheJobItWasServingUntilAPollShowsIt() async throws {
        let warm = WarmRunnerInfo(vm: "warm-a", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))
        let f = try await SchedulerFixture(warmReservations: ["warm-a"], warmRunners: [warm])
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.warmRunner("warm-a", didEnter: .started(runnerName: "macos-27-warm1"))
        await f.scheduler.warmRunner("warm-a", didEnter: .listening)
        try await f.waitFor("the warm runner serving") { f.lines.count("[info] sand.on-demand job 7001: served by warm-a (listening)") == 1 }

        await f.scheduler.warmRunner("warm-a", didEnter: .busy)
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7001: warm-a has just taken a job") == 1 }
        try await f.advance(.seconds(5))
        #expect(await f.phase(Self.od1) == nil)

        try await f.advance(.seconds(25))
        try await f.waitFor("the boot once a settled poll still lists the job") { f.demand.recheckCount == 1 }
    }

    @Test func aRunnerThatTookAJobAndEndedHoldsItUntilThePollTenSecondsLater() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.manual.advance(by: .seconds(1))
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("the take outliving its runner") { f.lines.count("[info] sand.on-demand job 7001: \(Self.od1) took a job and ended") == 1 }
        try await f.settlePolls()
        #expect(f.demand.pollCount == 2)
        try await f.advance(.seconds(8))
        #expect(f.demand.recheckCount == 1)

        try await f.advance(.seconds(1))
        try await f.waitFor("the boot once that poll still lists the job") { f.demand.recheckCount == 2 }
        #expect(f.demand.pollCount == 3)
    }

    @Test func aTakeASnapshotShowedBusyHoldsNothingAfterItsRunnerFinishesAndEnds() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        try await f.advance(.seconds(29))
        try await f.sessions.session(1).print("Running job: deploy")
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7001: \(Self.od1) has just taken a job") == 1 }
        f.demand.setJobs([])
        f.demand.setBusy([f.registrations.registeredNames[0]])
        try await f.advance(.seconds(1))
        #expect(f.demand.pollCount == 2)

        f.demand.setBusy([])
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(2))
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("the poll the end started") { f.demand.pollCount == 3 }
        try await f.waitFor("the boot for the new job") { f.demand.recheckCount == 2 }
        #expect(f.lines.count("took a job and ended") == 0)
    }

    @Test func aWarmRunnersTakeOutlivesItsVM() async throws {
        let warm = WarmRunnerInfo(vm: "warm-a", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))
        let f = try await SchedulerFixture(warmReservations: ["warm-a"], warmRunners: [warm])
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.warmRunner("warm-a", didEnter: .started(runnerName: "macos-27-warm1"))
        await f.scheduler.warmRunner("warm-a", didEnter: .listening)
        await f.scheduler.warmRunner("warm-a", didEnter: .busy)
        f.manual.advance(by: .seconds(2))
        await f.scheduler.warmRunner("warm-a", didEnter: .finished(jobSeen: true, exitCode: 0))
        try await f.waitFor("the warm slot restarting") { f.lines.count("[info] sand.on-demand job 7001: served by warm-a (chosen)") == 1 }
        try await f.settlePolls()
        try await f.advance(.seconds(5))
        try await f.waitFor("the take of the finished warm runner once its slot did not restart") { f.lines.count("[info] sand.on-demand job 7001: warm-a took a job and ended") == 1 }
        try await f.advance(.seconds(2))
        #expect(await f.phase(Self.od1) == nil)

        try await f.advance(.seconds(1))
        try await f.waitFor("the boot once the poll ten seconds after the take still lists the job") { f.demand.recheckCount == 1 }
    }

    @Test func aTakesClientPollsTenSecondsAfterItWhileNoRouteHasRoom() async throws {
        let f = try await SchedulerFixture(yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub)
        f.demand.setJobs([f.job(7001, labels: ["self-hosted", "linux"]), f.job(7002, labels: ["self-hosted", "linux"])])
        await f.scheduler.step()
        try await f.waitFor("two run.sh sessions") { f.sessions.count == 2 }
        for session in 1...2 {
            try await f.sessions.session(session).print("√ Listening for Jobs")
            try await f.sessions.session(session).print("Running job: hello")
        }
        try await f.waitForPhase("linux-od1", "busy")
        try await f.waitForPhase("linux-od2", "busy")
        try await f.settlePolls()
        let polls = f.demand.pollCount

        try await f.advance(.seconds(9))
        #expect(f.demand.pollCount == polls)
        try await f.advance(.seconds(1))
        try await f.waitFor("the poll ten seconds after the takes") { f.demand.pollCount == polls + 1 }
        try await f.settlePolls()
        try await f.advance(.seconds(30))
        #expect(f.demand.pollCount == polls + 1)
        #expect(f.demand.recheckCount == 2)
    }

    // In testing, three Linux jobs under a cap of two. Both runners took their jobs while nothing polled, so when
    // the first one ended the pass still read all three as queued and made four more boot decisions: two stopped only
    // by the recheck, one for the third job, and one more when that job's runner took it.
    @Test func threeLinuxJobsUnderACapOfTwoGetOneBootEachAndNoRecheckThatIsNotQueued() async throws {
        let f = try await SchedulerFixture(yaml: Self.linuxTypes + "\n" + SchedulerFixture.defaultGitHub)
        let labels = ["self-hosted", "linux"]
        let jobs = [
            f.job(700000002, queuedFor: 6, labels: labels),
            f.job(700000003, queuedFor: 5, labels: labels),
            f.job(700000004, queuedFor: 4, labels: labels),
        ]
        f.demand.setJobs(jobs)
        await f.scheduler.step()
        try await f.waitFor("two run.sh sessions") { f.sessions.count == 2 }
        f.demand.setRecheck(.notQueued(status: "completed", conclusion: "success"), forJob: jobs[0].job.id)
        f.demand.setRecheck(.notQueued(status: "in_progress", conclusion: nil), forJob: jobs[1].job.id)

        try await f.advance(.seconds(16))
        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.sessions.session(2).print("√ Listening for Jobs")
        try await f.advance(.seconds(2))
        try await f.sessions.session(1).print("Running job: hello")
        try await f.waitFor("the first take") { await f.scheduler.runnerPhases.values.filter { $0 == .busy }.count == 1 }
        try await f.advance(.seconds(1))
        try await f.sessions.session(2).print("Running job: hello")
        try await f.waitForPhase("linux-od1", "busy")
        try await f.waitForPhase("linux-od2", "busy")
        try await f.advance(.seconds(5))
        f.demand.setJobs([jobs[2]])
        f.demand.setBusy(Set(f.registrations.registeredNames))
        try await f.advance(.seconds(4))
        try await f.advance(.seconds(1))

        try await f.advance(.seconds(20))
        f.manual.advance(by: .milliseconds(600))
        try await f.sessions.session(2).end(exitCode: 0)
        try await f.waitFor("the boot for the third job") { f.demand.recheckCount == 3 }
        f.manual.advance(by: .milliseconds(1_700))
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("run.sh for the third job") { f.sessions.count == 3 }
        try await f.advance(.seconds(14))
        try await f.sessions.session(3).print("√ Listening for Jobs")
        try await f.sessions.session(3).print("Running job: hello")
        try await f.waitFor("the take of the third job") {
            f.lines.lines.contains { $0.contains("[info] sand.on-demand job \(jobs[2].job.id): linux-od") && $0.contains("has just taken a job") }
        }
        f.demand.setJobs([])
        try await f.advance(.seconds(10))

        #expect(f.lines.count("; VM linux-od") == 3)
        #expect(f.demand.recheckCount == 3)
        #expect(f.lines.count("no boot for job") == 0)
    }

    @Test func aRunnerStoppedIdleThatTakesANewJobHoldsItFromABoot() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.demand.setJobs([])
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(240))

        let open = Mutex(false)
        f.demand.holdPolls {
            while !open.withLock({ $0 }) {
                await pauseIgnoringCancellation(for: .milliseconds(2))
            }
        }
        f.demand.setJobs([f.job(7002)])
        f.registrations.onDelete(.busy("Runner is currently running a job and cannot be deleted."))
        f.manual.advance(by: .seconds(30))
        await f.scheduler.tick()
        try await f.waitForPhase(Self.od1, "busy")
        open.withLock { $0 = true }
        try await f.settlePolls()
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job 7002: \(Self.od1) has just taken a job") == 1 }

        #expect(await f.phase(Self.od2) == nil)
        #expect(f.demand.recheckCount == 1)
    }

    // In testing, two macOS jobs with both slots free. The first job's runner took it and finished it within nine
    // seconds while the last poll still listed it as queued, and the second job got three boots in two minutes.
    @Test func aJobItsRunnerTookAndFinishedBeforeAPollShowedItBootsNoThirdVM() async throws {
        let f = try await SchedulerFixture()
        let first = f.job(700000005, queuedFor: 18)
        let booted = Mutex(false)
        f.host.onIP(wait: 90) { call in
            while call > 1, !booted.withLock({ $0 }) {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            return succeeded("10.0.0.2\n")
        }
        f.demand.setJobs([first])
        await f.scheduler.step()
        try await f.waitFor("run.sh on od1") { f.sessions.count == 1 }
        try await f.advance(.seconds(30))
        let second = f.job(700000006, queuedFor: 0)
        f.demand.setJobs([first, second])
        try await f.advance(.seconds(30))
        try await f.waitForPhase(Self.od2, "booting")
        let secondBoots = "for job \(second.job.id) ("
        let decisions: @Sendable () -> Int = { f.decisionLines(job: first.job.id) + f.decisionLines(job: second.job.id) }

        try await f.advance(.seconds(16))
        try await f.listen(session: 1, vm: Self.od1)
        try await f.advance(.seconds(2))
        let beforeTake = decisions()
        try await f.sessions.session(1).print("Running job: probe")
        try await f.waitFor("the pass after the take") { decisions() > beforeTake }
        #expect(f.lines.count("[info] sand.on-demand job \(first.job.id): \(Self.od1) has just taken a job") == 1)
        #expect(f.lines.count(secondBoots) == 1)
        #expect(f.lines.count("[info] sand.on-demand job \(second.job.id): served by \(Self.od2) (booting)") == 1)

        f.manual.advance(by: .milliseconds(8_500))
        let polling = Mutex(false)
        f.demand.holdPolls {
            while !polling.withLock({ $0 }) {
                await pauseIgnoringCancellation(for: .milliseconds(2))
            }
        }
        f.demand.setJobs([second])
        let beforeEnd = decisions()
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitFor("the pass after od1 ended") { decisions() > beforeEnd }
        #expect(f.lines.count(secondBoots) == 1)
        #expect(f.lines.count("[info] sand.on-demand job \(first.job.id): \(Self.od1) took a job and ended") == 1)
        polling.withLock { $0 = true }
        try await f.settlePolls()
        try await f.advance(.milliseconds(1_500))
        #expect(f.lines.count("stop macos-27-od") == 0)

        booted.withLock { $0 = true }
        try await f.listen(session: 2, vm: Self.od2)
        try await f.sessions.session(2).print("Running job: hello")
        try await f.waitFor("the take of the second job") { f.lines.count("[info] sand.on-demand job \(second.job.id): \(Self.od2) has just taken a job") == 1 }

        #expect(f.lines.count(secondBoots) == 1)
        #expect(f.lines.count("stop macos-27-od") == 0)
        #expect(f.demand.recheckCount == 2)
    }

    // A stop seen in testing: one queued job for two booting runners, where the tie on phase went to the lower
    // name and stopped od2, 28 s into its boot. Here od1 ends and its name comes back for a later boot, so the runner
    // booted last has the lower name, and the stop must take it.
    @Test func ofTwoBootingRunnersForOneJobTheStopTakesTheLaterBootWhateverTheirNames() async throws {
        let f = try await SchedulerFixture()
        let released = Mutex(false)
        f.host.onIP(wait: 90) { call in
            while call > 1, !released.withLock({ $0 }) {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            return succeeded("10.0.0.2\n")
        }
        defer { released.withLock { $0 = true } }
        let first = f.job(7001)
        f.demand.setJobs([first])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")

        let second = f.job(7002, queuedFor: 0)
        f.demand.setJobs([second])
        try await f.advance(.seconds(30))
        try await f.waitForPhase(Self.od2, "booting")
        try await f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, nil)
        try await f.settlePolls()

        let third = f.job(7003, queuedFor: 0)
        f.demand.setJobs([second, third])
        try await f.advance(.seconds(30))
        try await f.waitForPhase(Self.od1, "booting")
        #expect(f.lines.count("stop macos-27-od") == 0)

        f.demand.setJobs([second])
        try await f.advance(.seconds(30))
        try await f.waitFor("the stop") { f.lines.count("stop macos-27-od") == 1 }

        #expect(f.lines.count("stop \(Self.od1): no queued job left") == 1)
        #expect(f.lines.count("job \(second.job.id) goes to \(Self.od2) (booting, started 1m ago), not to this one (booting, started 30s ago)") == 1)
        #expect(await f.phase(Self.od2) == "booting")
    }

    private static let warmMix = """
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            maxRunners: 2
        github:
          - name: work
            appId: 1
            privateKeyPath: /dev/null
            organizations: [ios]
            overrides: [{ runnerType: macos-27, warm: 1, maxRunners: 2 }]
        """
    private static let warm1 = WarmRunnerInfo(vm: "macos-27-warm1", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))

    // In testing, one macOS route with a warm runner and room for one on-demand runner. Two jobs started at once:
    // the warm runner took the first, and od1 booted for the second. The warm runner's next VM registered before
    // unpacking the runner, so it read starting while od1, ready for SSH 18 s earlier and unpacking, read booting,
    // and od1 was stopped. Kept, od1 takes the job, and warm1 comes up idle for the next one.
    @Test func aWarmRunnerThatRegisteredBeforeUnpackingLeavesTheOnDemandRunnerAheadOfItRunning() async throws {
        let f = try await SchedulerFixture(yaml: Self.warmMix, warmReservations: [Self.warm1.vm], warmRunners: [Self.warm1])
        let extracts = Sessions(log: f.log)
        f.host.onStart("tar xzf", withLines: { _, lines in extracts.handle(lines) })
        let warm = Self.warm1.vm
        let job = f.job(700000007, queuedFor: 6)
        let boots = "for job \(job.job.id) ("
        await f.scheduler.warmRunner(warm, didEnter: .started(runnerName: "macos-27-a0001"))
        await f.scheduler.warmRunner(warm, didEnter: .listening)
        await f.scheduler.step()
        try await f.settlePolls()

        f.demand.setJobs([job])
        f.demand.setBusy(["macos-27-a0001"])
        await f.scheduler.warmRunner(warm, didEnter: .busy)
        try await f.advance(.seconds(10))
        try await f.waitFor("od1 unpacking the runner") { extracts.count == 1 }
        #expect(f.lines.count("\(boots)ios/app, queued 16s): oldest unmet job; 1 of 2 macOS slots free; VM \(Self.od1)") == 1)
        #expect(await f.phase(Self.od1) == "booting")

        f.manual.advance(by: .milliseconds(16_730))
        f.demand.setBusy([])
        await f.scheduler.warmRunner(warm, didEnter: .finished(jobSeen: true, exitCode: 0))
        try await f.settlePolls()
        f.manual.advance(by: .milliseconds(540))
        await f.scheduler.warmRunner(warm, didEnter: .booting)
        try await f.advance(.milliseconds(23_470))
        let passes = f.lines.count("job \(job.job.id): ")
        await f.scheduler.warmRunner(warm, didEnter: .started(runnerName: "macos-27-27bf4"))
        try await f.waitFor("the pass after warm1 started") { f.lines.count("job \(job.job.id): ") > passes }
        #expect(f.lines.count("stop \(Self.od1)") == 0)
        #expect(f.lines.count("served by \(warm)") == 0)
        #expect(f.lines.lines.last { $0.contains("job \(job.job.id): ") }?.hasSuffix("served by \(Self.od1) (booting)") == true)

        try await f.advance(.milliseconds(31_260))
        try await extracts.session(1).end(exitCode: 0)
        try await f.waitForPhase(Self.od1, "starting")
        try await f.advance(.seconds(3))
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: hello")
        try await f.waitForPhase(Self.od1, "busy")
        try await f.waitFor("the pass after the take") { f.lines.count("[info] sand.on-demand job \(job.job.id): served by \(warm) (starting)") == 1 }
        f.demand.setJobs([])
        f.demand.setBusy([f.registrations.registeredNames[0]])
        let polls = f.demand.pollCount
        try await f.advance(.seconds(10))
        try await f.waitFor("the poll ten seconds after the take") { f.demand.pollCount > polls }
        try await f.settlePolls()

        try await f.advance(.milliseconds(8_284))
        await f.scheduler.warmRunner(warm, didEnter: .listening)
        try await f.advance(.seconds(30))

        #expect(f.lines.count("stop \(Self.od1)") == 0)
        #expect(await f.phase(Self.od1) == "busy")
        #expect(f.lines.count(boots) == 1)
        #expect(f.demand.recheckCount == 1)
    }

    // A boot seen in testing, with the warm runner listening while the on-demand one still unpacks.
    @Test func aWarmRunnerThatListensFirstTakesTheJobAndItsTakeHoldsItFromABoot() async throws {
        let f = try await SchedulerFixture(yaml: Self.warmMix, warmReservations: [Self.warm1.vm], warmRunners: [Self.warm1])
        let extracts = Sessions(log: f.log)
        f.host.onStart("tar xzf", withLines: { _, lines in extracts.handle(lines) })
        let warm = Self.warm1.vm
        let job = f.job(700000007, queuedFor: 6)
        let boots = "for job \(job.job.id) ("
        await f.scheduler.warmRunner(warm, didEnter: .started(runnerName: "macos-27-a0001"))
        await f.scheduler.warmRunner(warm, didEnter: .listening)
        await f.scheduler.step()
        try await f.settlePolls()
        f.demand.setJobs([job])
        f.demand.setBusy(["macos-27-a0001"])
        await f.scheduler.warmRunner(warm, didEnter: .busy)
        try await f.advance(.seconds(10))
        try await f.waitFor("od1 unpacking the runner") { extracts.count == 1 }

        f.manual.advance(by: .milliseconds(16_730))
        f.demand.setBusy([])
        await f.scheduler.warmRunner(warm, didEnter: .finished(jobSeen: true, exitCode: 0))
        try await f.settlePolls()
        f.manual.advance(by: .milliseconds(540))
        await f.scheduler.warmRunner(warm, didEnter: .booting)
        try await f.advance(.milliseconds(23_470))
        await f.scheduler.warmRunner(warm, didEnter: .started(runnerName: "macos-27-27bf4"))
        try await f.advance(.seconds(10))
        #expect(f.lines.count("stop \(Self.od1)") == 0)

        await f.scheduler.warmRunner(warm, didEnter: .listening)
        try await f.waitFor("the stop of od1") { f.lines.count("stop \(Self.od1)") == 1 }
        #expect(f.lines.count("job \(job.job.id) goes to \(warm) (listening, started 33s ago), not to this one (booting, started 50s ago)") == 1)
        f.manual.advance(by: .milliseconds(1_471))
        await f.scheduler.warmRunner(warm, didEnter: .busy)
        try await f.waitFor("the take") { f.lines.count("[info] sand.on-demand job \(job.job.id): \(warm) has just taken a job") == 1 }
        f.demand.setJobs([])
        f.demand.setBusy(["macos-27-27bf4"])
        let polls = f.demand.pollCount
        try await f.advance(.seconds(10))
        try await f.waitFor("the poll ten seconds after the take") { f.demand.pollCount > polls }
        try await f.settlePolls()
        try await f.advance(.seconds(30))

        #expect(f.lines.count(boots) == 1)
        #expect(f.demand.recheckCount == 1)
    }

    @Test func aJobQueuedAsAWarmRunnerEndsCleanlyWaitsForItsNextVMAndBootsOnlyIfThatDoesNotStart() async throws {
        let warm = WarmRunnerInfo(vm: "warm-a", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))
        let f = try await SchedulerFixture(warmReservations: ["warm-a"], warmRunners: [warm])
        await f.scheduler.warmRunner("warm-a", didEnter: .started(runnerName: "macos-27-warm1"))
        await f.scheduler.warmRunner("warm-a", didEnter: .listening)
        f.demand.setBusy(["macos-27-warm1"])
        await f.scheduler.warmRunner("warm-a", didEnter: .busy)
        await f.scheduler.step()
        try await f.settlePolls()
        try await f.advance(.seconds(60))

        f.demand.setBusy([])
        f.demand.setJobs([f.job(7002, queuedFor: 0)])
        await f.scheduler.warmRunner("warm-a", didEnter: .finished(jobSeen: true, exitCode: 0))
        try await f.waitFor("the pass after the poll the end started") { f.lines.count("[info] sand.on-demand job 7002: served by warm-a (chosen)") == 1 }
        f.manual.advance(by: .milliseconds(540))
        await f.scheduler.warmRunner("warm-a", didEnter: .booting)
        try await f.waitFor("the warm runner booting") { f.lines.count("[info] sand.on-demand job 7002: served by warm-a (booting)") == 1 }
        try await f.advance(.seconds(30))
        #expect(f.demand.recheckCount == 0)
        #expect(await f.phase(Self.od1) == nil)

        await f.scheduler.warmRunner("warm-a", didEnter: .finished(jobSeen: true, exitCode: 0))
        try await f.advance(.milliseconds(4_900))
        #expect(f.demand.recheckCount == 0)
        try await f.advance(.milliseconds(100))
        try await f.waitFor("the boot once the warm slot did not start its next VM") { f.demand.recheckCount == 1 }
    }

    @Test func aWarmRunnerThatExitsZeroWithoutAJobIsSupplyWhileItRestartsAndOneThatFailsIsNot() async throws {
        let warm = WarmRunnerInfo(vm: "warm-a", routeIndex: 0, apiURL: "https://api.github.com", scope: .organization("ios"))
        let f = try await SchedulerFixture(warmReservations: ["warm-a"], warmRunners: [warm])
        await f.scheduler.warmRunner("warm-a", didEnter: .started(runnerName: "macos-27-warm1"))
        await f.scheduler.warmRunner("warm-a", didEnter: .listening)
        await f.scheduler.step()
        try await f.settlePolls()

        f.demand.setJobs([f.job(7002, queuedFor: 0)])
        await f.scheduler.warmRunner("warm-a", didEnter: .finished(jobSeen: false, exitCode: 0))
        try await f.waitFor("the pass after the poll the end started") { f.lines.count("[info] sand.on-demand job 7002: served by warm-a (chosen)") == 1 }
        f.manual.advance(by: .milliseconds(540))
        await f.scheduler.warmRunner("warm-a", didEnter: .booting)
        try await f.waitFor("the warm runner booting") { f.lines.count("[info] sand.on-demand job 7002: served by warm-a (booting)") == 1 }
        try await f.advance(.seconds(30))
        #expect(f.demand.recheckCount == 0)

        await f.scheduler.warmRunner("warm-a", didEnter: .finished(jobSeen: true, exitCode: 1))
        try await f.waitFor("the boot after a failed run") { f.demand.recheckCount == 1 }
    }

    // MARK: Registration

    @Test func a409RetriesOnceWithANewNameWrittenFirst() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onRegister({ _ in .nameTaken }, { name in .registered(JITRunner(id: 42, name: name, encodedConfig: "jit")) })
        let written = Mutex<[String?]>([])
        f.registrations.holdRegistration { [store = f.store] in
            let name = try? store.read().runners.first { $0.vm == Self.od1 }?.runnerName
            written.withLock { $0.append(name ?? nil) }
        }
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        let names = f.registrations.registeredNames
        #expect(names.count == 2 && names[0] != names[1])
        #expect(written.withLock { $0 } == names.map(Optional.some))
        #expect(await f.scheduler.registrationBackoffs.isEmpty)
    }

    @Test func aSecond409AddsARegistrationBackoffAndLooksNothingUp() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onRegister({ _ in .nameTaken })
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("two registrations") { f.registrations.registeredNames.count == 2 }
        try await f.waitForPhase(Self.od1, nil)

        let key = RegistrationKey(type: Self.type, scope: Self.scope)
        let backoff = try #require(await f.scheduler.registrationBackoffs[key])
        #expect(backoff.failures == 1)
        #expect(backoff.until == f.manual.at(.seconds(10)))
        #expect(f.log.count("find") == 0 && f.log.count("DELETE") == 0)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
        #expect(!f.host.isListed(Self.od1))
    }

    // MARK: Listening

    @Test func noMarkerWithinTwoMinutesListensWithOneWarningPerTypeAndAnIdleRemovalIsATypeFailure() async throws {
        let earlier = OnDemandState(pid: 1, backoffs: [
            RecordedBackoff(key: "type macos-27", failures: 2, until: Date(timeIntervalSince1970: 1_799_999_000), lastError: "earlier"),
        ])
        let f = try await SchedulerFixture(state: earlier)
        f.demand.setJobs([f.job(7001), f.job(7002)])

        await f.scheduler.step()
        try await f.waitFor("two run.sh sessions") { f.sessions.count == 2 }
        try await f.waitForPhase(Self.od1, "starting")
        try await f.waitForPhase(Self.od2, "starting")

        f.manual.advance(by: .seconds(120))
        await f.scheduler.tick()
        try await f.waitForPhase(Self.od1, "listening")
        try await f.waitForPhase(Self.od2, "listening")
        try await f.waitFor("the warning") { f.lines.count("printed no 'Listening for Jobs' within 2m") == 1 }
        #expect(await f.scheduler.typeBackoffs[Self.type]?.failures == 2)

        try await f.advance(.seconds(300))
        try await f.waitFor("the idle removals") { f.log.count("DELETE") == 2 }

        #expect(await f.scheduler.typeBackoffs[Self.type]?.failures == 4)
        #expect(f.lines.count("printed no 'Listening for Jobs' within 2m") == 1)
    }

    // MARK: Delays and backoffs

    @Test func wastedBootsDelayTheLabelSetForOneTwoFourEightAndThenTenMinutes() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        let key = BootDelayKey(routeIndex: 0, labels: ["self-hosted", "macos-27"])

        await f.scheduler.step()
        for (round, minutes) in [1, 2, 4, 8, 10, 10].enumerated() {
            try await f.listen(session: round + 1, vm: Self.od1)
            try await f.advance(.seconds(300))
            try await f.waitFor("the idle stop") { (try? f.recorded(Self.od1)?.registrationGone) == true }

            let delay = try #require(await f.scheduler.bootDelays[key])
            #expect(delay.wasted == round + 1)
            #expect(delay.until == f.manual.clock.instant() + .seconds(minutes * 60))

            try await f.advance(.seconds(10))
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(minutes * 60 - 20))
            #expect(f.sessions.count == round + 1)
            try await f.advance(.seconds(20))
        }
        #expect(try f.store.read().bootDelays.first?.wasted == 6)
        #expect(try f.store.read().bootDelays.first?.routeIdentity == "work, macos-27, organization ios")
    }

    // Moving warm from an overrides entry to the type renames the route, but it serves the same server, type and targets.
    @Test func aDelayFollowsItsRouteWhenItsLabelChanges() async throws {
        let later = Date(timeIntervalSince1970: 1_800_003_600)
        let state = OnDemandState(
            pid: 1,
            bootDelays: [
                RecordedBootDelay(route: "github work: overrides[0] (macos-27)", labels: ["macos-27", "self-hosted"], wasted: 3, until: later, routeIdentity: "work, macos-27, organization ios"),
                RecordedBootDelay(route: "github work: macos-27", labels: ["macos-27", "self-hosted", "xl"], wasted: 2, until: later, routeIdentity: "work, macos-27, organization platform"),
            ]
        )
        let f = try await SchedulerFixture(state: state)

        await f.scheduler.step()

        let now = f.manual.clock.instant()
        #expect(await f.scheduler.bootDelays == [BootDelayKey(routeIndex: 0, labels: ["self-hosted", "macos-27"]): BootDelay(wasted: 3, until: now + .seconds(600))])
    }

    @Test func anIdleStopThatFindsTheRunnerBusyIsNoWastedBoot() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))

        try await f.advance(.seconds(300))
        try await f.waitForPhase(Self.od1, "busy")

        #expect(await f.scheduler.bootDelays.isEmpty)
        try await f.waitFor("the refund in the file") { (try? f.store.read().bootDelays.isEmpty) == true }
        #expect(f.log.count("tart stop") == 0)
    }

    // The jobs endpoint lags, so a poll sent before the delete may still list the runner busy when it is answered
    // after it, and that is no job taken after the delete.
    @Test func aBusyNameInAPollSentBeforeTheDeleteDoesNotKeepTheVM() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)
        f.demand.setJobs([])
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(210))

        let open = Mutex(false)
        let held = Mutex(0)
        let demand = f.demand
        f.demand.holdPolls {
            // Only the held poll lists the runner busy; the polls after it no longer do.
            guard held.withLock({ $0 += 1; return $0 }) == 1 else {
                demand.setBusy([])
                return
            }
            while !open.withLock({ $0 }) {
                await pauseIgnoringCancellation(for: .milliseconds(2))
            }
        }
        f.manual.advance(by: .seconds(30))
        await f.scheduler.tick()
        try await f.waitFor("the poll before the delete") { held.withLock { $0 } == 1 }
        f.manual.advance(by: .seconds(30))
        await f.scheduler.tick()
        try await f.waitFor("the idle stop") { f.log.count("DELETE 42") == 1 }
        try await f.waitForVetoWindow(Self.od1)

        f.demand.setBusy([f.registrations.registeredNames[0]])
        open.withLock { $0 = true }
        try await f.settlePolls()
        try await f.advance(.seconds(10))

        try await f.waitForPhase(Self.od1, nil)
        #expect(f.lines.count("took a job after its runner was deleted") == 0)
        #expect(try await f.sessions.session(1).terminated)
    }

    @Test func aRunnerStoppedWhileItRegistersServesNoNewJob() async throws {
        let f = try await SchedulerFixture()
        let open = Mutex(false)
        f.registrations.holdRegistration {
            while !open.withLock({ $0 }) {
                await pauseIgnoringCancellation(for: .milliseconds(2))
            }
        }
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("the registration") { f.registrations.registeredNames.count == 1 }

        f.demand.setJobs([])
        try await f.advance(.seconds(30))
        try await f.waitFor("the stop") { f.lines.count("stop \(Self.od1): no queued job left") == 1 }
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))

        try await f.waitFor("a boot for the new job") { await f.phase(Self.od2) != nil }
        open.withLock { $0 = true }
        try await f.waitForPhase(Self.od1, nil)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od1)"))
    }

    @Test func anIdleRemovalIsNoWastedBootWhenItsJobLeftTheQueue() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        f.demand.setJobs([])
        try await f.advance(.seconds(30))
        try await f.waitFor("the poll that no longer lists the job") { f.demand.pollCount == 2 }
        try await f.settlePolls()
        try await f.advance(.seconds(270))
        try await f.waitFor("the idle stop") { f.log.count("DELETE") == 1 }

        #expect(await f.scheduler.bootDelays.isEmpty)
    }

    // In testing, sand warned of a lost session right after sand itself stopped and deleted an idle VM.
    @Test func anIdleStopEndsTheSessionWithoutAWarningWhileASessionThatDropsByItselfWarns() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        f.demand.setJobs([])
        try await f.advance(.seconds(300))
        try await f.waitFor("the idle stop") { f.log.count("DELETE 42") == 1 }
        try await f.waitForVetoWindow(Self.od1)
        try await f.advance(.seconds(10))
        try await f.waitForPhase(Self.od1, nil)
        #expect(try await f.sessions.session(1).terminated)
        #expect(f.lines.count("lost; runner state unknown") == 0)
        #expect(f.lines.count("github runner exited") == 0)

        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.advance(.seconds(60))
        try await f.listen(session: 2, vm: Self.od1)
        try await f.sessions.session(2).end(exitCode: 255)
        try await f.waitForPhase(Self.od1, nil)
        #expect(f.lines.count("[warning] host.\(Self.od1) session to \(Self.od1) lost; runner state unknown") == 1)
    }

    @Test func typeFailuresBackOffTenSecondsDoublingToFiveMinutes() async throws {
        let f = try await SchedulerFixture()
        f.host.failTart("clone", times: 7)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        for (failure, seconds) in [10, 20, 40, 80, 160, 300, 300].enumerated() {
            try await f.waitFor("failure \(failure + 1)") { await f.scheduler.typeBackoffs[Self.type]?.failures == failure + 1 }
            let backoff = try #require(await f.scheduler.typeBackoffs[Self.type])
            #expect(backoff.until == f.manual.clock.instant() + .seconds(seconds))
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(seconds))
        }
        try await f.listen(session: 1, vm: Self.od1)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
    }

    private static let refusedDiskTypes = """
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              diskSizeGb: 10
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
          - name: macos-28
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
        """

    // In testing, tart refused a disk smaller than the image's, and sand backed the type off and
    // cloned again after 10, 20 and 40 seconds.
    @Test func aSizeTartRefusesIsOneConfigErrorAndItsRouteBootsNothingMoreWhileOtherTypesGoOn() async throws {
        let f = try await SchedulerFixture(yaml: Self.refusedDiskTypes + "\n" + SchedulerFixture.defaultGitHub)
        let sentence = "new disk size of 10 GB should be larger than the current disk size of 20 GB"
        f.host.failTart("set", times: 100, stderr: sentence)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("the refusal") { await f.scheduler.refusedRoutes[0] != nil }
        try await f.waitForPhase(Self.od1, nil)
        for _ in 0..<10 {
            try await f.advance(.seconds(60))
        }

        #expect(f.log.count("tart clone") == 1)
        #expect(f.log.count("tart set") == 1)
        #expect(await f.scheduler.typeBackoffs.isEmpty)
        #expect(f.lines.count("backs off") == 0)
        #expect(f.lines.count("[error]") == 1)
        #expect(f.lines.count("[error] sand.on-demand tart refuses vm.diskSizeGb: \"\(sentence)\"") == 1)
        #expect(f.lines.count("[info] sand.on-demand job 7001: route \(f.routes[0].title) boots nothing until the config is reloaded or sand restarts") == 1)
        #expect(await !f.holdsSlot(Self.od1))

        f.demand.setJobs([f.job(7001), f.job(7002, labels: ["self-hosted", "macos-28"], route: 1)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 1, vm: "macos-28-od1")
        #expect(f.log.count("tart clone macos-27") == 1)
    }

    // In testing, after the clone's config failed, the cleanup stopped a VM that never ran, and the
    // runner's teardown then stopped and deleted it again although it was gone, with a warning for each.
    @Test func aVMWhoseCloneDidNotSucceedGetsNoStopAndNoSecondDelete() async throws {
        let yaml = SchedulerFixture.defaultTypes.replacingOccurrences(of: "cache: { host: CACHE }", with: "cache: { host: CACHE }\n      diskSizeGb: 30")
        let f = try await SchedulerFixture(yaml: yaml + "\n" + SchedulerFixture.defaultGitHub)
        f.host.failTart("clone", times: 1)
        f.host.failTart("set", times: 1)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("the failed clone") { await f.scheduler.typeBackoffs[Self.type]?.failures == 1 }
        try await f.waitForPhase(Self.od1, nil)
        #expect(f.events == ["tart clone \(Self.od1)"])

        try await f.advance(.seconds(10))
        try await f.waitFor("the failed config") { await f.scheduler.typeBackoffs[Self.type]?.failures == 2 }
        try await f.waitForPhase(Self.od1, nil)
        #expect(f.events == ["tart clone \(Self.od1)", "tart clone \(Self.od1)", "tart set \(Self.od1)", "tart delete \(Self.od1)"])
        #expect(f.lines.count("failed to stop") == 0)
        #expect(f.lines.count("failed to delete") == 0)
        #expect(f.lines.count("stop VM") == 0)
    }

    @Test func tartsMinimumCoresAndMemoryAreRefusalsOfTheirKeys() {
        func refusal(_ stderr: String, command: [String] = ["tart", "set", "vm", "--cpu", "1"]) -> TartSizeRefusal? {
            TartSizeRefusal(ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: stderr, command: command))
        }
        #expect(refusal("Error: VM should have 4 CPU cores at minimum (requested 1)\n") == TartSizeRefusal(key: "vm.hardware.cpuCores", sentence: "Error: VM should have 4 CPU cores at minimum (requested 1)"))
        #expect(refusal("LessThanMinimalResourcesError: VM should have 4294967296 bytes of memory at minimum (requested 2147483648)")?.key == "vm.hardware.ramGb")
        #expect(refusal("New disk size of 10 GB should be larger than the current disk size of 20 GB")?.key == "vm.diskSizeGb")
        #expect(refusal("VM should have 4 CPU cores at minimum (requested 1)", command: ["tart", "clone", "a", "b"]) == nil)
        #expect(refusal("the specified VM \"vm\" does not exist") == nil)
    }

    @Test func aBackoffsJitterOnlyLengthensItByLessThanTenPercent() async throws {
        let f = try await SchedulerFixture(jitter: { Double.random(in: 0..<BootPacing.jitterLimit) })
        f.host.failTart("clone", times: 3)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        for (failure, seconds) in [10.0, 20.0, 40.0].enumerated() {
            try await f.waitFor("failure \(failure + 1)") { await f.scheduler.typeBackoffs[Self.type]?.failures == failure + 1 }
            let backoff = try #require(await f.scheduler.typeBackoffs[Self.type])
            let length = (backoff.until - f.manual.clock.instant()).seconds
            #expect(length >= seconds && length < seconds * 1.1)
            try await f.waitForPhase(Self.od1, nil)
            try await f.advance(.seconds(seconds * 1.1))
        }
    }

    @Test func delaysAndBackoffsReloadFromTheFileWithTheirCaps() async throws {
        let label = "github work: macos-27"
        let later = Date(timeIntervalSince1970: 1_800_003_600)
        let past = Date(timeIntervalSince1970: 1_799_999_000)
        let state = OnDemandState(
            pid: 1,
            bootDelays: [
                RecordedBootDelay(route: label, labels: ["macos-27", "self-hosted"], wasted: 3, until: later),
                RecordedBootDelay(route: label, labels: ["macos-27", "self-hosted", "xl"], wasted: 2, until: past),
            ],
            backoffs: [
                RecordedBackoff(key: "type macos-27", failures: 5, until: later, lastError: "clone failed"),
                RecordedBackoff(key: "registration macos-27 https://api.github.com organization ios", failures: 2, until: Date(timeIntervalSince1970: 1_800_000_100), lastError: "group not found"),
            ]
        )
        let f = try await SchedulerFixture(state: state)

        await f.scheduler.step()

        let now = f.manual.clock.instant()
        let delays = await f.scheduler.bootDelays
        #expect(delays[BootDelayKey(routeIndex: 0, labels: ["self-hosted", "macos-27"])] == BootDelay(wasted: 3, until: now + .seconds(600)))
        #expect(delays[BootDelayKey(routeIndex: 0, labels: ["self-hosted", "macos-27", "xl"])] == BootDelay(wasted: 2, until: now))
        #expect(await f.scheduler.typeBackoffs[Self.type] == Backoff(failures: 5, until: now + .seconds(300), lastError: "clone failed"))
        #expect(await f.scheduler.registrationBackoffs[RegistrationKey(type: Self.type, scope: Self.scope)] == Backoff(failures: 2, until: now + .seconds(100), lastError: "group not found"))
    }

    // MARK: Names

    @Test func aRunningVMSandDidNotStartTakesASlotUntilItStops() async throws {
        let f = try await SchedulerFixture()
        try await f.runVM("by-hand")
        f.demand.setJobs([f.job(7001), f.job(7002)])

        await f.scheduler.step()
        try await f.waitFor("one boot") { await f.phase(Self.od1) != nil }
        await f.scheduler.step()
        try await f.waitFor("job 7002 to wait for a slot") { f.lines.count("no free macOS slot (held by ") >= 1 }
        try await f.settlePolls()

        #expect(await f.phase(Self.od2) == nil)
        #expect(await f.slots.holders().contains(.foreign("by-hand")))

        try await Tart(processRunner: f.host, logger: Logger(label: "test", minimumLevel: .critical)).stop(name: "by-hand")
        try await f.advance(.seconds(5))

        try await f.waitFor("the second boot") { await f.phase(Self.od2) != nil }
        #expect(!(await f.slots.holders().contains(.foreign("by-hand"))))
    }

    @Test func aTartListThatHangsHoldsABootBackOnlyForItsLimit() async throws {
        let f = try await SchedulerFixture(listLimit: .milliseconds(50))
        f.host.onTart("list") { _ in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.waitFor("the warning") { f.lines.count("not booting: cannot list VMs to pick a free name: tart list did not answer within") >= 1 }
        try await f.advance(.seconds(5))

        #expect(f.log.count("tart clone") == 0)
        #expect(await f.phase(Self.od1) == nil)
    }

    @Test func onDemandNamesSkipNumbersUsedByRecordsAndByTart() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let recorded = OnDemandRecord(
            vm: Self.od1, route: "github work: macos-27", type: "macos-27", guest: "macos", apiURL: "https://api.github.com", app: .appId(1),
            scope: .organization("ios"), runnerName: nil, runnerId: nil, phase: "cloning", registrationGone: false, createdAt: date, phaseSince: date
        )
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [recorded]))
        try await Tart(processRunner: f.host, logger: Logger(label: "test", minimumLevel: .critical)).clone(source: "golden", name: Self.od2)
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()

        try await f.waitFor("the clone") { f.log.count("tart clone macos-27-od3") == 1 }
        #expect(OnDemandScheduler.vmName(prefix: "ubuntu", taken: ["ubuntu-od1", "ubuntu-od3"]) == "ubuntu-od2")
    }

    // MARK: Shutdown

    @Test func shutdownDeletesIdleRunnersBeforeEveryStopAndStopsABusyOneWithoutADelete() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onRegister(
            { name in .registered(JITRunner(id: 41, name: name, encodedConfig: "jit-1")) },
            { name in .registered(JITRunner(id: 42, name: name, encodedConfig: "jit-2")) }
        )
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)

        work.cancel()
        await work.value

        let delete = try f.index("DELETE 42")
        #expect(f.log.count("DELETE") == 1)
        #expect(delete < (try f.index("tart stop \(Self.od1)")))
        #expect(delete < (try f.index("tart stop \(Self.od2)")))
        #expect(delete < f.log.first("run.sh terminated") ?? Int.max)
        #expect(!f.host.isListed(Self.od1) && !f.host.isListed(Self.od2))
        #expect(try f.recorded(Self.od2) == nil)
        let busy = try #require(try f.recorded(Self.od1))
        #expect(busy.phase == "vmGone" && busy.runnerId == 41 && !busy.registrationGone)
        #expect(await f.slots.holders().isEmpty)
    }

    // The busy runner reports its job, its VM goes, and its one DELETE then finds it free; the idle one is not told.
    @Test func shutdownTellsABusyRunnerBeforeItsTeardownAndDeletesItOnceItReported() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onRegister(
            { name in .registered(JITRunner(id: 41, name: name, encodedConfig: "jit-1")) },
            { name in .registered(JITRunner(id: 42, name: name, encodedConfig: "jit-2")) }
        )
        f.host.onExec(RunnerControl.tellCommand) { [f] _ in
            f.log.append("pkill")
            try await f.sessions.session(1).print("2026-01-01 10:00:00Z: Job build completed with result: Canceled")
            try await f.sessions.session(1).end(exitCode: 0)
            return succeeded()
        }
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")
        f.demand.setJobs([f.job(7002)])
        try await f.advance(.seconds(30))
        try await f.listen(session: 2, vm: Self.od2)

        work.cancel()
        await work.value

        #expect(f.log.count("pkill") == 1)
        #expect(try f.index("pkill") < f.index("tart stop \(Self.od1)"))
        #expect(try await f.sessions.session(1).terminated == false)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od2)"))
        #expect(f.log.count("DELETE 41") == 1)
        #expect(try f.index("pkill") < f.index("DELETE 41"))
        #expect(try f.recorded(Self.od1) == nil && f.recorded(Self.od2) == nil)
        #expect(f.lines.count("stop now: telling the runners of \(Self.od1) to stop their jobs first") == 1)
        #expect(await f.scheduler.cutJobsAtShutdown)
    }

    @Test func aShutdownWithoutABusyRunnerCutsNoJobOff() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)

        work.cancel()
        await work.value

        #expect(!f.host.isListed(Self.od1))
        #expect(await !f.scheduler.cutJobsAtShutdown)
    }

    // GitHub called the runner busy when its idle removal went out, before run.sh printed Running job.
    @Test func aRunnerGitHubCalledBusyBeforeRunningJobIsToldAtAStop() async throws {
        let f = try await SchedulerFixture()
        f.host.onExec(RunnerControl.tellCommand) { [f] _ in
            f.log.append("pkill")
            try await f.sessions.session(1).print("2026-01-01 10:00:00Z: Job build completed with result: Canceled")
            try await f.sessions.session(1).end(exitCode: 0)
            return succeeded()
        }
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)
        f.registrations.onDelete(.busy("Runner is currently running a job and cannot be deleted."))
        try await f.advance(.seconds(300))
        try await f.waitForPhase(Self.od1, "busy")

        work.cancel()
        await work.value

        #expect(f.log.count("pkill") == 1)
        #expect(try f.index("pkill") < f.index("tart stop \(Self.od1)"))
    }

    @Test func aShutdownWaitsForReportsOnlyUntilTheDeadlineItIsGiven() async throws {
        let f = try await SchedulerFixture()
        f.host.onExec(RunnerControl.tellCommand) { _ in succeeded() }
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")

        let started = ContinuousClock.now
        await f.scheduler.shutdown(reportBy: started + .milliseconds(300))
        let took = ContinuousClock.now - started
        work.cancel()
        await work.value

        #expect(took < RunnerControl.reportLimit / 2, "\(took)")
        #expect(try await f.sessions.session(1).terminated)
        #expect(f.lines.count("the runner on \(Self.od1) did not exit within ") == 1)
    }

    @Test func aBusyRunnerThatDoesNotReportInTimeKeepsItsRecord() async throws {
        let f = try await SchedulerFixture(reportLimit: .milliseconds(300))
        f.host.onExec(RunnerControl.tellCommand) { _ in succeeded() }
        f.host.onTart("stop") { [f] arguments in
            f.log.append("stop timeout \(arguments.firstIndex(of: "--timeout").map { arguments[$0 + 1] } ?? "none")")
        }
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)
        try await f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(Self.od1, "busy")

        work.cancel()
        await work.value

        #expect(try await f.sessions.session(1).terminated)
        #expect(f.log.count("DELETE") == 0)
        #expect(!f.host.isListed(Self.od1))
        #expect(try f.recorded(Self.od1)?.phase == "vmGone")
        #expect(await f.scheduler.cutJobsAtShutdown)
        // The VM gets what is left of the window after the report deadline.
        let timeouts = f.log.entries.filter { $0.hasPrefix("stop timeout ") }.compactMap { Int($0.dropFirst("stop timeout ".count)) }
        #expect(!timeouts.isEmpty && timeouts.allSatisfy { (VMDestroyer.shortestStopLimit...10).contains($0) }, "\(f.log.entries)")
    }

    // GitHub handed the idle runner a job before its Running job line: the busy answer to its DELETE tells it too.
    @Test func aBusyAnswerAtShutdownTellsTheRunnerAsWell() async throws {
        let f = try await SchedulerFixture()
        f.registrations.onDelete(.busy("Runner is still running a job"), .deleted)
        f.host.onExec(RunnerControl.tellCommand) { [f] _ in
            f.log.append("pkill")
            try await f.sessions.session(1).print("2026-01-01 10:00:00Z: Job build completed with result: Canceled")
            try await f.sessions.session(1).end(exitCode: 0)
            return succeeded()
        }
        f.demand.setJobs([f.job(7001)])
        let work = Task { await f.scheduler.run() }
        try await f.listen(session: 1, vm: Self.od1)

        work.cancel()
        await work.value

        #expect(f.log.count("pkill") == 1)
        #expect(try f.index("DELETE 42") < f.index("pkill"))
        #expect(try f.index("pkill") < f.index("tart stop \(Self.od1)"))
        #expect(f.log.count("DELETE 42") == 2)
        #expect(try f.recorded(Self.od1) == nil)
    }

    @Test func aFailingStopAfterEntryShutsTheSchedulerDownThroughTheRule() async throws {
        struct WarmEntryFailed: Error {}
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])

        let result = await Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { await f.scheduler.run() }
                group.addTask {
                    try await f.listen(session: 1, vm: Self.od1)
                    throw WarmEntryFailed()
                }
                // The first failure ends the body, which cancels the other children.
                while try await group.next() != nil {}
            }
        }.result

        #expect(throws: WarmEntryFailed.self) { try result.get() }
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od1)"))
        #expect(!f.host.isListed(Self.od1))
        #expect(try f.recorded(Self.od1) == nil)
    }

    @Test func aSecondShutdownWaitsForTheFirst() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: Self.od1)

        async let first: Void = f.scheduler.shutdown()
        async let second: Void = f.scheduler.shutdown()
        _ = await (first, second)

        #expect(f.log.count("DELETE") == 1)
        #expect(f.log.count("tart delete \(Self.od1)") == 1)
    }
}
