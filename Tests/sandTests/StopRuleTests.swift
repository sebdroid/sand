import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct StopRuleTests {
    private static let vm = OnDemandFixture.vm
    private static let busyMessage = "Runner macos-27-0a1b2 is currently running a job and cannot be deleted."

    @Test func anIdleRemovalDeletesFirstWaitsTheVetoThenDestroysAndReleases() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()

        await f.tracker.stop()

        #expect(await f.tracker.phase.name == "removing")
        f.manual.advance(by: .seconds(9))
        await f.tracker.tick()
        #expect(f.log.count("tart stop") == 0)
        #expect(try f.recorded()?.registrationGone == true)
        #expect(await f.holdsSlot())

        f.manual.advance(by: .seconds(1))
        await f.tracker.tick()

        #expect(await f.tracker.phase == .gone)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
        #expect(!f.host.isListed(Self.vm))
        #expect(try f.recorded() == nil)
        #expect(!(await f.holdsSlot()))
        #expect(f.log.count("DELETE") == 1)
    }

    @Test func aJobThatShowsWithinTheVetoKeepsTheVMUntilItsSessionEnds() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        await f.tracker.stop()

        f.manual.advance(by: .seconds(3))
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.manual.advance(by: .seconds(10))
        await f.tracker.tick()
        #expect(f.log.count("tart stop") == 0)
        #expect(f.host.isRunning(Self.vm))

        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")

        #expect(f.log.count("DELETE") == 1)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
        #expect(f.reports.all.contains(.finishedJob))
        #expect(try f.recorded() == nil)
    }

    @Test func aRunningJobSeenWhileADeleteIsRetriedKeepsTheVMWhenTheRetryAnswers204() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.registrations.onDelete(.failed("no answer from api.github.com"), .deleted)
        await f.tracker.stop()
        #expect(await f.tracker.phase == .removing)

        f.manual.advance(by: .seconds(10))
        f.listener.print("Running job: build")
        try await f.waitFor("the job sign") { await f.tracker.jobSeen }
        f.manual.advance(by: .seconds(20))
        await f.tracker.tick()

        #expect(f.log.count("DELETE") == 2)
        #expect(await f.tracker.phase == .busy)
        f.manual.advance(by: .seconds(11))
        await f.tracker.tick()
        #expect(f.log.count("tart stop") == 0)
        #expect(!f.listener.terminated)

        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")
        #expect(f.log.count("DELETE") == 2)
        #expect(try #require(f.log.last("DELETE")) < f.index("tart stop \(Self.vm)"))
    }

    @Test func theRunnersNameInASnapshotAfterThe204KeepsTheVMUntilItsSessionEnds() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        await f.tracker.stop()

        f.manual.advance(by: .seconds(4))
        await f.tracker.seenBusy(takenAt: f.manual.clock.instant())
        #expect(await f.tracker.phase == .busy)
        f.manual.advance(by: .seconds(10))
        await f.tracker.tick()
        #expect(f.log.count("tart stop") == 0)

        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")
        #expect(f.log.count("DELETE") == 1)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
    }

    @Test func aStopWhileTheFirstRecordIsWrittenLeavesNoRecordAndClonesNothing() async throws {
        let gate = SyncGate()
        let f = try await OnDemandFixture(stateCalls: gate.calls(blocking: 1))
        let task = await f.start(on: gate.executor)
        try await f.waitFor("the first write") { gate.isWaiting }

        await f.tracker.stop()
        #expect(await f.tracker.phase == .gone)
        gate.open()
        await task.value

        #expect(await f.tracker.phase == .gone)
        #expect(try f.recorded() == nil)
        #expect(f.log.count("tart clone") == 0)
        #expect(!(await f.holdsSlot()))
        #expect(f.reports.phases == ["gone"])
    }

    @Test func aStopWhileTheNameIsWrittenSendsNoRegistrationAndDestroysTheVM() async throws {
        let gate = SyncGate()
        let f = try await OnDemandFixture(stateCalls: gate.calls(blocking: 2))
        await f.start(on: gate.executor)
        try await f.waitFor("the name's write") { gate.isWaiting }
        #expect(await f.tracker.phase == .booting)

        let stopping = Task { await f.tracker.stop() }
        try await f.waitForPhase("destroying")
        gate.open()
        await stopping.value

        #expect(await f.tracker.phase == .gone)
        #expect(f.registrations.registeredNames.isEmpty)
        #expect(f.log.count("find") == 0 && f.log.count("DELETE") == 0)
        #expect(!f.host.isListed(Self.vm))
        #expect(try f.recorded() == nil)
    }

    @Test func aSessionLostDuringALongJobRetriesSoonOnceThenOncePerPoll() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.registrations.onDelete(.busy(Self.busyMessage))

        f.listener.end(exitCode: 255)
        try await f.waitForPhase("kept")
        #expect(f.log.count("DELETE") == 1)

        f.manual.advance(by: .seconds(5))
        await f.tracker.tick()
        #expect(f.log.count("DELETE") == 2)

        for _ in 0..<5 {
            f.manual.advance(by: .seconds(5))
            await f.tracker.tick()
        }
        #expect(f.log.count("DELETE") == 2)

        f.manual.advance(by: .seconds(5))
        await f.tracker.tick()
        #expect(f.log.count("DELETE") == 3)
        #expect(f.host.isRunning(Self.vm))
        #expect(await f.holdsSlot())
    }

    @Test func aVMGoneRecordIsDroppedWithAnErrorAfter24Hours() async throws {
        let f = try await OnDemandFixture()
        let record = OnDemandRecord(
            vm: Self.vm, route: "macos-27 on work", type: "macos-27", guest: "macos", apiURL: "https://api.github.com", app: .appId(1),
            scope: .organization("ios"), runnerName: "macos-27-0a1b2", runnerId: 42, phase: "vmGone", registrationGone: false,
            createdAt: f.manual.startDate, phaseSince: f.manual.startDate
        )
        await f.records.put(record)
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tracker = TrackedRunner(
            record: record,
            phase: .vmGone,
            recordWritten: true,
            slot: nil,
            slots: f.slots,
            records: f.records,
            registrations: f.registrations,
            teardown: VMTeardown(tart: Tart(processRunner: f.host, logger: logger), logger: logger),
            control: RunnerControl(),
            delegate: f.reports,
            clock: f.manual.clock,
            retryInterval: .seconds(30),
            logger: logger
        )
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500 Server Error"))

        await tracker.tick()
        #expect(await tracker.phase == .vmGone)
        #expect(try f.recorded() != nil)

        f.manual.advance(by: .seconds(24 * 60 * 60))
        await tracker.tick()

        #expect(await tracker.phase == .gone)
        #expect(try f.recorded() == nil)
        #expect(f.log.count("DELETE") == 1)
    }

    @Test func aStopWhileBootingSendsNoRequestAndDestroysTheVMByName() async throws {
        let f = try await OnDemandFixture()
        f.host.onIP(wait: 90) { _ in
            while true {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        await f.start()
        try await f.waitForPhase("booting")

        await f.tracker.stop()

        #expect(await f.tracker.phase == .gone)
        #expect(f.registrations.registeredNames.isEmpty)
        #expect(f.log.count("DELETE") == 0 && f.log.count("find") == 0)
        #expect(f.log.count("tart delete \(Self.vm)") >= 1)
        #expect(!f.host.isListed(Self.vm))
        #expect(try f.recorded() == nil)
        #expect(!(await f.holdsSlot()))
        #expect(!f.reports.all.contains { if case .typeFailed = $0 { true } else { false } })
    }

    @Test func aStopWhileRegisteringWaitsForTheAnswerThenDeletesThenStops() async throws {
        let f = try await OnDemandFixture()
        let open = OpenGate()
        f.registrations.holdRegistration { await open.wait() }
        await f.start()
        try await f.waitFor("the registration request") { f.log.count("register") == 1 }

        await f.tracker.stop()
        #expect(await f.tracker.phase == .registering)
        #expect(f.log.count("DELETE") == 0)

        open.open()
        try await f.waitForPhase("gone")

        #expect(try f.index("register") < f.index("DELETE 42"))
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
        #expect(f.log.count("run.sh started") == 0)
        #expect(try f.recorded() == nil)
    }

    @Test func aRegistrationWithNoAnswerIsLookedUpByNameAndItsMatchDeletedBeforeTheStop() async throws {
        let f = try await OnDemandFixture()
        f.registrations.onRegister({ _ in .failed("the registration of macos-27-0a1b2 failed: timed out") })
        f.registrations.onFind(.found([42]), .none)

        await f.start()
        try await f.waitForPhase("gone")

        let name = try #require(f.registrations.registeredNames.first)
        let events = f.events.filter { !$0.hasPrefix("tart ") || $0.hasPrefix("tart stop") }
        #expect(events.suffix(4) == ["find \(name)", "DELETE 42", "find \(name)", "tart stop \(Self.vm)"])
        #expect(f.reports.all.contains(.registrationFailed("the registration of macos-27-0a1b2 failed: timed out")))
        #expect(f.log.count("run.sh started") == 0)
    }

    @Test func aHoldFoundBeforeTheRegistrationWasSentDestroysTheVMWithNoRequest() async throws {
        let f = try await OnDemandFixture()
        let hold = Hold(until: f.manual.at(.seconds(3_600)), untilDate: f.manual.startDate.addingTimeInterval(3_600), reason: .rateLimited)
        f.registrations.onRegister({ _ in .heldBeforeSending(hold) })

        await f.start()
        try await f.waitForPhase("gone")

        #expect(f.reports.all.contains(.scopeHeld(hold)))
        #expect(f.log.count("find") == 0 && f.log.count("DELETE") == 0)
        #expect(!f.host.isListed(Self.vm))
        #expect(!(await f.holdsSlot()))
        #expect(try f.recorded() == nil)
    }

    @Test func aHoldPlacedByTheRegistrationsAnswerKeepsTheVMUntilItsNameCanBeLookedUp() async throws {
        let f = try await OnDemandFixture()
        let hold = Hold(until: f.manual.at(.seconds(60)), untilDate: f.manual.startDate.addingTimeInterval(60), reason: .rateLimited)
        f.registrations.onRegister({ _ in .held(hold) })
        f.registrations.onFind(.held(hold), .none)

        await f.start()
        try await f.waitForPhase("kept")
        #expect(f.log.count("tart stop") == 0)
        #expect(await f.holdsSlot())

        f.manual.advance(by: .seconds(60))
        await f.tracker.tick()

        #expect(await f.tracker.phase == .gone)
        #expect(try #require(f.log.last("find")) < f.index("tart stop \(Self.vm)"))
        #expect(try f.recorded() == nil)
    }

    @Test func aFailedHealthCheckWhileListeningDeletesBeforeTheStopAndLeavesRunShAlone() async throws {
        let f = try await OnDemandFixture(healthCheckDelay: 0)
        try await f.startListening()

        try await f.failHealthCheck()
        try await f.waitFor("the delete") { await f.tracker.record.registrationGone }
        #expect(!f.listener.terminated)
        #expect(f.log.count("tart stop") == 0)

        f.manual.advance(by: .seconds(10))
        await f.tracker.tick()

        #expect(await f.tracker.phase == .gone)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
        #expect(try f.index("tart stop \(Self.vm)") < (f.log.first("run.sh terminated") ?? Int.max))
    }

    @Test func aFailedHealthCheckWhileBusyGetsA422AndRunShKeepsRunning() async throws {
        let f = try await OnDemandFixture(healthCheckDelay: 0)
        try await f.startListening()
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.registrations.onDelete(.busy(Self.busyMessage))

        try await f.failHealthCheck()
        try await f.waitFor("the 422") {
            f.log.count("DELETE") == 1 && f.reports.phases.suffix(2) == ["removing", "busy"]
        }

        #expect(await f.tracker.phase == .busy)
        #expect(!f.listener.terminated)
        #expect(f.log.count("tart stop") == 0)
        #expect(f.host.isRunning(Self.vm))
    }

    @Test func aSessionLostWhileBusyKeepsTheVMAndItsSlotUntilADeleteSucceeds() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.registrations.onDelete(.busy(Self.busyMessage), .deleted)

        f.listener.end(exitCode: 255)
        try await f.waitForPhase("kept")

        #expect(await f.holdsSlot())
        #expect(try f.recorded()?.phase == "kept")
        #expect(f.log.count("tart stop") == 0)
        #expect(!f.reports.all.contains { if case .typeFailed = $0 { true } else { false } })

        f.manual.advance(by: .seconds(4))
        await f.tracker.tick()
        #expect(f.log.count("DELETE") == 1)

        f.manual.advance(by: .seconds(1))
        await f.tracker.tick()

        #expect(await f.tracker.phase == .gone)
        #expect(f.log.count("DELETE") == 2)
        #expect(try #require(f.log.last("DELETE")) < f.index("tart stop \(Self.vm)"))
        #expect(!(await f.holdsSlot()))
    }

    @Test func aSessionThatEnds0AfterAJobDeletesAndClearsTheBootDelays() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")

        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")

        #expect(f.reports.all.contains(.finishedJob))
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
    }

    @Test func aSessionThatEnds0WithoutAJobIsATypeFailure() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()

        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")

        #expect(f.reports.all.contains(.typeFailed("run.sh ended (exit 0) without a job", counts: .uncounted)))
        #expect(!f.reports.all.contains(.finishedJob))
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
    }

    @Test func aTeardownWhoseDeleteFailsKeepsTheVMDestroyingWithItsSlotUntilTheNextTick() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.host.failTart("delete", times: 1)
        await f.tracker.stop()
        f.manual.advance(by: .seconds(10))

        await f.tracker.tick()

        #expect(await f.tracker.phase == .destroying)
        #expect(f.host.isListed(Self.vm))
        #expect(await f.holdsSlot())
        #expect(try f.recorded()?.phase == "destroying")

        await f.tracker.tick()

        #expect(await f.tracker.phase == .gone)
        #expect(!(await f.holdsSlot()))
        #expect(try f.recorded() == nil)
        #expect(f.log.count("DELETE") == 1)
    }

    @Test func aFailedDeleteKeepsTheVMUntilTheNextRetry() async throws {
        let f = try await OnDemandFixture()
        try await f.startListening()
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500 Server Error"), .deleted)

        await f.tracker.stop()
        f.manual.advance(by: .seconds(29))
        await f.tracker.tick()

        #expect(f.log.count("DELETE") == 1)
        #expect(await f.tracker.phase == .removing)
        #expect(f.host.isRunning(Self.vm))

        f.manual.advance(by: .seconds(1))
        await f.tracker.tick()
        f.manual.advance(by: .seconds(10))
        await f.tracker.tick()

        #expect(f.log.count("DELETE") == 2)
        #expect(await f.tracker.phase == .gone)
        #expect(try #require(f.log.last("DELETE")) < f.index("tart stop \(Self.vm)"))
    }

    @Test func aRecheckThatIsNotQueuedReleasesTheSlotAndBootsNothing() async throws {
        let f = try await OnDemandFixture(recheck: .notQueued(status: "in_progress", conclusion: nil))

        await f.start().value

        #expect(await f.tracker.phase == .gone)
        #expect(!(await f.holdsSlot()))
        #expect(f.reports.all.contains(.rechecked(.notQueued(status: "in_progress", conclusion: nil))))
        #expect(f.events.isEmpty)
        #expect(try f.recorded() == nil)
    }

    @Test func anIDThatCannotBeRecordedIsDeletedBeforeTheStopAndRunShNeverStarts() async throws {
        let renames = RenameCount()
        var calls = StateFileCalls.syncing
        calls.rename = { from, to in renames.next() == 3 ? -1 : Darwin.rename(from, to) }
        let f = try await OnDemandFixture(stateCalls: calls)

        await f.start()
        try await f.waitForPhase("gone")

        #expect(f.log.count("run.sh started") == 0)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.vm)"))
        #expect(try f.recorded() == nil)
    }

    @Test func a409RetriesOnceUnderANewNameAndASecondIsARegistrationFailure() async throws {
        let f = try await OnDemandFixture()
        let names = RecordedPhases()
        f.registrations.onRegister({ _ in .nameTaken })
        f.registrations.holdRegistration { names.add(try? f.recorded()?.runnerName) }

        await f.start()
        try await f.waitForPhase("gone")

        let registered = f.registrations.registeredNames
        #expect(registered.count == 2 && registered[0] != registered[1])
        #expect(names.all == registered)
        #expect(f.reports.all.contains(.registrationFailed("generate-jitconfig answered 409 Conflict for two names")))
        #expect(f.log.count("find") == 0 && f.log.count("DELETE") == 0)
        #expect(!f.host.isListed(Self.vm))
    }

    @Test func aBootRecordsTheVMBeforeAnyTartCallAndTheNameBeforeTheRequest() async throws {
        let f = try await OnDemandFixture()
        let seen = RecordedPhases()
        f.host.onTart("clone") { _ in seen.add(try? f.recorded()?.phase) }
        f.registrations.holdRegistration { seen.add(try? f.recorded()?.phase) }

        try await f.startListening()

        #expect(seen.all == ["cloning", "registering"])
        let record = try #require(try f.recorded())
        #expect(record.phase == "registered" && record.runnerId == 42 && record.runnerName == f.registrations.registeredNames.first)
    }
}

@Suite(.removesTemporaryFolders)
struct StopRuleAnswerTests {
    private static let runners = "/orgs/ios/actions/runners"
    private static let name = "macos-27-0a1b2"

    private func setUp() throws -> (DemandFixture, GitHubRegistrations) {
        let fixture = try DemandFixture(demandConfig(), session: FakeGitHubSession(log: EventLog()))
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        let registrations = GitHubRegistrations(
            apps: [RegistrationApp(host: try GitHubHost(serverUrl: "https://example.ghe.com"), auth: MockAuth())],
            session: fixture.session,
            credentials: fixture.credentials,
            holds: fixture.holds
        )
        return (fixture, registrations)
    }

    private func recorded(_ id: Int?) -> RecordedRegistration {
        RecordedRegistration(apiURL: "https://api.example.ghe.com", app: .appId(1), scope: .organization("ios"), runnerName: Self.name, runnerId: id)
    }

    private func deletes(_ fixture: DemandFixture) -> Int {
        fixture.sent.filter { $0.hasPrefix("DELETE") }.count
    }

    @Test func a404ThenAGet404IsGone() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "\(Self.runners)/23", status: 404, body: #"{"message":"Not Found"}"#)

        #expect(await StopRule.apply(recorded(23), registrations: registrations) == .gone)
    }

    @Test func a404ThenAGet200KeepsTheRunner() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 404, body: #"{"message":"Not Found"}"#)
        fixture.session.answer("GET", "\(Self.runners)/23", status: 200, body: #"{"id":23,"name":"macos-27-0a1b2"}"#)

        guard case .retry = await StopRule.apply(recorded(23), registrations: registrations) else {
            Issue.record("expected a retry")
            return
        }
    }

    @Test func a422IsBusyWithItsMessage() async throws {
        let (fixture, registrations) = try setUp()
        let message = "Runner macos-27-0a1b2 is currently running a job and cannot be deleted."
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 422, body: #"{"message":"\#(message)"}"#)

        #expect(await StopRule.apply(recorded(23), registrations: registrations) == .busy(message))
    }

    @Test func a500OrNoAnswerIsARetry() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 500, body: #"{"message":"Server Error"}"#)
        fixture.session.answerWithoutHTTP("DELETE", "\(Self.runners)/24")

        for id in [23, 24] {
            guard case .retry(let message) = await StopRule.apply(recorded(id), registrations: registrations) else {
                Issue.record("expected a retry for runner \(id)")
                continue
            }
            #expect(!message.contains("ghs_secret"))
        }
    }

    @Test func aRateLimitHoldSendsNothingUntilItEnds() async throws {
        let (fixture, registrations) = try setUp()
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 429, headers: ["retry-after": "60"], body: #"{"message":"API rate limit exceeded"}"#)
        fixture.session.answer("DELETE", "\(Self.runners)/23", status: 204)

        guard case .retry = await StopRule.apply(recorded(23), registrations: registrations) else {
            Issue.record("expected a retry after the 429")
            return
        }
        guard case .retry(let held) = await StopRule.apply(recorded(23), registrations: registrations) else {
            Issue.record("expected a retry while held")
            return
        }
        #expect(held.contains("rate limited"))
        #expect(deletes(fixture) == 1)

        fixture.manual.advance(by: .seconds(61))

        #expect(await StopRule.apply(recorded(23), registrations: registrations) == .gone)
        #expect(deletes(fixture) == 2)
    }

    @Test func aRunnerWithoutAnIDIsDeletedOnlyByItsExactName() async throws {
        let (fixture, registrations) = try setUp()
        let lookup = "\(Self.runners)?name=\(Self.name)"
        fixture.session.answer("GET", lookup, status: 200, body: #"{"total_count":2,"runners":[{"id":41,"name":"macos-27-0a1b2x"},{"id":42,"name":"macos-27-0a1b2"}]}"#)
        fixture.session.answer("GET", lookup, status: 200, body: #"{"total_count":1,"runners":[{"id":41,"name":"macos-27-0a1b2x"}]}"#)
        fixture.session.answer("DELETE", "\(Self.runners)/42", status: 204)

        #expect(await StopRule.apply(recorded(nil), registrations: registrations) == .gone)
        #expect(fixture.sent.filter { $0.hasPrefix("DELETE") } == ["DELETE \(Self.runners)/42"])
    }

    @Test func aRunnerWithoutAnIDThatIsStillListedIsARetry() async throws {
        let (fixture, registrations) = try setUp()
        let lookup = "\(Self.runners)?name=\(Self.name)"
        fixture.session.answer("GET", lookup, status: 200, body: #"{"total_count":1,"runners":[{"id":42,"name":"macos-27-0a1b2"}]}"#)
        fixture.session.answer("DELETE", "\(Self.runners)/42", status: 204)

        guard case .retry = await StopRule.apply(recorded(nil), registrations: registrations) else {
            Issue.record("expected a retry")
            return
        }
    }
}

@Suite(.removesTemporaryFolders)
struct OnDemandRecordsTests {
    @Test func aChangeWhoseWriteFailedIsWrittenByTheNextFlush() async throws {
        let failing = Mutex(true)
        var calls = StateFileCalls.syncing
        calls.rename = { from, to in failing.withLock { $0 } ? -1 : Darwin.rename(from, to) }
        let directory = TemporaryFolders.path("records")
        let store = try OnDemandStateStore.open(directory: directory, calls: calls)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let record = OnDemandRecord(
            vm: "macos-27-od1", route: "macos-27 on work", type: "macos-27", guest: "macos", apiURL: "https://api.github.com", app: .appId(1),
            scope: .organization("ios"), runnerName: nil, runnerId: nil, phase: "cloning", registrationGone: false,
            createdAt: date, phaseSince: date
        )
        let records = OnDemandRecords(store: store, state: OnDemandState(pid: getpid()), logger: Logger(label: "test", minimumLevel: .critical))

        #expect(await records.put(record) == false)
        #expect(await records.canRecord == false)
        #expect(try store.read().runners.isEmpty)

        failing.withLock { $0 = false }

        #expect(await records.flush())
        #expect(await records.canRecord)
        #expect(try store.read().runners == [record])
    }
}

/// Blocks one call of the state file's sync, as a slow disk does, until the test opens it. The blocked thread must not
/// be one the test needs to open it, so the runner that writes runs on `executor`.
private final class SyncGate: @unchecked Sendable {
    let executor = BlockableExecutor()
    private let condition = NSCondition()
    private var closed = true
    private var waiting = false
    private var calls = 0

    var isWaiting: Bool {
        condition.withLock { waiting }
    }

    func calls(blocking call: Int) -> StateFileCalls {
        var calls = StateFileCalls.syncing
        calls.fullSync = { [self] descriptor, path in
            condition.withLock {
                self.calls += 1
                guard self.calls == call else {
                    return
                }
                waiting = true
                while closed {
                    condition.wait()
                }
                waiting = false
            }
            return StateFileCalls.syncing.fullSync(descriptor, path)
        }
        return calls
    }

    func open() {
        condition.withLock {
            closed = false
            condition.broadcast()
        }
    }
}

private final class OpenGate: Sendable {
    private let isOpen = Mutex(false)

    func open() {
        isOpen.withLock { $0 = true }
    }

    func wait() async {
        while !isOpen.withLock({ $0 }), !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

private final class RenameCount: Sendable {
    private let count = Mutex(0)

    func next() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}

private final class RecordedPhases: Sendable {
    private let phases = Mutex<[String?]>([])

    var all: [String?] {
        phases.withLock { $0 }
    }

    func add(_ phase: String?) {
        phases.withLock { $0.append(phase) }
    }
}
