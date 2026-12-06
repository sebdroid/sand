import Foundation
import Testing
@testable import sand

// A warm VM whose health check fails during a job asks GitHub through the stop rule, with its session alive, before
// it goes.
@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmBusyHealthCheckTests {
    private typealias Fixture = WarmLeftoverFixture
    private static let delete = "DELETE /orgs/org/actions/runners/42"
    private static let deletePath = "/orgs/org/actions/runners/42"
    private static let busy = #"{"message":"Runner slot is currently running a job and cannot be deleted."}"#
    private static let probeFailure = "probe failed 3 times in a row"

    private func startJob(_ f: Fixture) async throws -> (Task<Void, Error>, FakeListener) {
        let task = f.start()
        let session = try await f.waitForSession(1)
        session.print("Running job: build")
        return (task, session)
    }

    // The run is not counted and the loop goes on to its next VM, which the test does not need.
    private func expectHealthCheckEnd(_ f: Fixture, _ task: Task<Void, Error>, _ message: String = Self.probeFailure, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await f.waitFor("the run to end on its health check", sourceLocation: sourceLocation) {
            f.lines.count("run did not complete (vm=slot): healthcheck failed: \(message); it does not count toward stopAfter") == 1
        }
        task.cancel()
        _ = await task.result
    }

    @Test func a204LetsTheVMGoAfterGitHubWasAskedWithTheSessionAlive() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, _) = try await startJob(f)

        f.failHealthProbes()
        try await expectHealthCheckEnd(f, task)

        #expect(try f.index(Self.delete) < f.index("run.sh terminated"))
        #expect(try f.index("run.sh terminated") < f.index("tart stop slot"))
        #expect(f.count(Self.delete) == 1)
        #expect(f.sleeps.durations.isEmpty)
        #expect(f.records.isEmpty)
        #expect(f.lines.count("health check of slot failed during a job (\(Self.probeFailure)); asking GitHub before the VM goes") == 1)
    }

    @Test func a422KeepsTheVMAndTheSessionUntilGitHubLetsGo() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, session) = try await startJob(f)

        f.failHealthProbes()
        try await f.waitForWait()

        #expect(f.count(Self.delete) == 1)
        #expect(!session.ended)
        #expect(f.count("tart stop") == 0 && f.host.isRunning(Fixture.vm))
        #expect(f.records.map(\.phase) == ["registered"])
        #expect(f.lines.count("keeping VM slot while GitHub says runner slot-") == 1)

        f.sleeps.release()
        try await expectHealthCheckEnd(f, task)

        #expect(f.count(Self.delete) == 2)
        #expect(try #require(f.log.last(Self.delete)) < f.index("run.sh terminated"))
        #expect(try f.index("run.sh terminated") < f.index("tart stop slot"))
        #expect(f.sleeps.durations == [.seconds(30)])
        #expect(f.records.isEmpty)
    }

    @Test func theWaitSaysEveryTenMinutesHowLongItHasWaited() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        let (task, _) = try await startJob(f)
        f.failHealthProbes()
        for _ in 0..<20 {
            try await f.waitForWait()
            f.sleeps.release()
        }
        try await f.waitForWait()

        #expect(f.count(Self.delete) == 21)
        let name = try #require(f.records.first?.runnerName)
        #expect(f.lines.count("[info] host.slot keeping VM slot while GitHub says runner \(name) is busy: Runner slot is currently running a job and cannot be deleted.") == 1)
        #expect(f.lines.count("[debug] host.slot keeping VM slot while GitHub says runner \(name) is busy:") == 20)
        #expect(f.lines.count("[info] host.slot still waiting for runner \(name) in VM slot (10m); GitHub last said it is busy") == 1)
        task.cancel()
        _ = await task.result
    }

    @Test func aSessionThatEndsDuringTheWaitEndsItAsAFinishedRun() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        let (task, session) = try await startJob(f)
        f.failHealthProbes()
        try await f.waitForWait()

        session.end(exitCode: 0)
        try await task.value

        #expect(try f.index("tart delete slot") < #require(f.log.last(Self.delete)))
        #expect(f.count("run.sh terminated") == 0)
        #expect(f.records.map(\.phase) == ["registered"])
    }

    @Test func aJobThatEndedBeforeGitHubLetTheRunnerGoEndsAsAFinishedRun() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, session) = try await startJob(f)
        session.print("Job build completed with result: Succeeded")

        f.failHealthProbes()
        try await f.waitForWait()

        #expect(f.count(Self.delete) == 1)
        #expect(f.sleeps.durations == [Runner.jobEndGrace])
        #expect(!session.ended && f.host.isRunning(Fixture.vm))
        session.end(exitCode: 0)
        try await task.value

        #expect(f.count("run.sh terminated") == 0)
        #expect(f.lines.count("healthCheck failed; terminating provisioner command wait") == 0)
        #expect(f.lines.count("restart scheduled (provisioner exited)") == 1)
        #expect(f.lines.count("healthcheck failed") == 0)
        #expect(f.records.isEmpty)
    }

    @Test func aRunShThatDoesNotExitAfterTheGraceEndsWithTheHealthCheck() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, session) = try await startJob(f)
        session.print("Job build completed with result: Succeeded")

        f.failHealthProbes()
        try await f.waitForWait()
        f.sleeps.release()
        try await expectHealthCheckEnd(f, task)

        #expect(f.sleeps.durations == [Runner.jobEndGrace])
        #expect(try f.index("run.sh terminated") < f.index("tart stop slot"))
    }

    @Test func aJobThatEndedInAVMThatStoppedBeforeGitHubLetItGoEndsWithTheHealthCheckAtOnce() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let stopped = OnceFlag()
        f.api.before { [f] key in
            if key == Self.delete, !stopped.isSet {
                stopped.set()
                f.stopLeftover()
            }
        }
        let (task, session) = try await startJob(f)
        session.print("Job build completed with result: Succeeded")

        f.failHealthProbes()
        try await expectHealthCheckEnd(f, task)

        #expect(f.sleeps.durations.isEmpty)
    }

    @Test func withoutAJobTheVMGoesAtOnceAndIsDeregisteredAfter() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let task = f.start()
        _ = try await f.waitForSession(1)

        f.failHealthProbes()
        try await expectHealthCheckEnd(f, task)

        #expect(try f.index("run.sh terminated") < f.index("tart stop slot"))
        #expect(try f.index("tart delete slot") < f.index(Self.delete))
        #expect(f.lines.count("asking GitHub before the VM goes") == 0)
    }

    @Test func aVMThatStoppedGoesAtOnceDuringAJob() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        let (task, _) = try await startJob(f)

        f.stopLeftover()
        try await expectHealthCheckEnd(f, task, "vm stopped")

        #expect(try f.index("tart delete slot") < f.index(Self.delete))
        #expect(f.count(Self.delete) == 1)
        #expect(f.lines.count("asking GitHub before the VM goes") == 0)
    }

    @Test func gitHubThatCannotBeAskedKeepsTheVMAndTheSessionLikeABusyAnswer() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 500, body: #"{"message":"Server Error"}"#)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, session) = try await startJob(f)

        f.failHealthProbes()
        try await f.waitForWait()

        #expect(f.count(Self.delete) == 1)
        #expect(!session.ended)
        #expect(f.count("tart stop") == 0 && f.host.isRunning(Fixture.vm))
        #expect(f.records.map(\.phase) == ["registered"])
        #expect(f.lines.count("keeping VM slot while GitHub cannot be asked about runner slot-") == 1)

        f.sleeps.release()
        try await expectHealthCheckEnd(f, task)

        #expect(f.count(Self.delete) == 2)
        #expect(try #require(f.log.last(Self.delete)) < f.index("run.sh terminated"))
        #expect(f.sleeps.durations == [.seconds(30)])
        #expect(f.records.isEmpty)
    }

    @Test func aVMDeletedDuringTheWaitEndsItWithoutAskingAgain() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        let (task, _) = try await startJob(f)
        f.failHealthProbes()
        try await f.waitForWait()

        f.stopLeftover()
        f.sleeps.release()
        // The loop settles the record before it waits out its backoff for the next VM.
        try await f.waitFor("the next VM's backoff") { f.lines.count("restart backoff 1.0s (healthcheck failed: \(Self.probeFailure))") == 1 }
        try await expectHealthCheckEnd(f, task)

        #expect(f.count(Self.delete) == 2)
        #expect(try f.index("tart delete slot") < #require(f.log.last(Self.delete)))
        #expect(f.sleeps.durations == [.seconds(30)])
        #expect(f.records.isEmpty)
    }

    @Test func aStopNowDuringTheWaitTellsTheRunnerOverTheHeldSession() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        let (work, session) = try await startJob(f)
        f.host.onExec(RunnerControl.tellCommand) { [log = f.log] _ in
            log.append("told")
            session.print("Job build completed with result: Canceled")
            session.end(exitCode: 0)
            return succeeded()
        }
        f.failHealthProbes()
        try await f.waitForWait()

        let cutOff = await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)], reportLimit: .seconds(5))

        #expect(cutOff)
        #expect(f.host.callCount(RunnerControl.tellCommand) == 1)
        #expect(try f.index("told") < (f.log.first("run.sh terminated") ?? Int.max))
        #expect(try f.index("told") < f.index("tart stop slot"))
        #expect(!f.host.isListed(Fixture.vm))
        #expect(f.lines.count("runner session ended after the work was cancelled") == 1)
        #expect(f.lines.count("healthCheck failed; terminating provisioner command wait") == 0)
    }

    @Test func aDrainToStopCountsTheSlotBusyWhileItWaits() async throws {
        let f = try Fixture(healthCheckDelay: 0)
        f.api.base.answer("DELETE", Self.deletePath, status: 422, body: Self.busy)
        f.api.base.answer("DELETE", Self.deletePath, status: 204)
        let (task, session) = try await startJob(f)
        f.failHealthProbes()
        try await f.waitForWait()

        await f.drain.drain(purpose: .stop)

        #expect(await f.drain.advance() == .busy)
        #expect(!session.ended && f.host.isRunning(Fixture.vm))
        f.sleeps.release()
        try await expectHealthCheckEnd(f, task)
        #expect(await f.drain.advance() == .quiet)
        #expect(f.count(Self.delete) == 2)
    }
}
