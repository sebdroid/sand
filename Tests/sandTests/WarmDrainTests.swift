import Foundation
import Synchronization
import Testing
@testable import sand

final class Latch: Sendable {
    private let opened = Mutex(false)

    var isOpen: Bool {
        opened.withLock { $0 }
    }

    func open() {
        opened.withLock { $0 = true }
    }

    // A cancelled sleep returns at once, so without the check a test stopped at its time limit would spin here and
    // never end.
    func wait() async {
        while !isOpen, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    // For a fake's answer that must not come before the test opens the latch, also once its caller was cancelled.
    func hold() async {
        while !isOpen {
            if Task.isCancelled {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }
}

// A warm runner with a drain handle over fakes: a Tart host, run.sh sessions the test drives, played stop rule
// answers and a manual clock. The handle's own sleeps never return, so the test moves its windows with the clock.
private final class WarmDrainFixture: Sendable {
    enum Registration {
        case jit
        case token
        case script
    }

    let log = EventLog()
    let lines: LogLines
    let host: FakeVMHost
    let sessions: Sessions
    let registrations: FakeRegistrations
    let manual = ManualDemandClock()
    let handle: WarmDrainHandle
    let runner: Runner
    let control = RunnerControl()

    init(stopAfter: Int?, registration: Registration = .jit, cloneGate: Latch? = nil, carriedRuns: Int = 0) throws {
        lines = try LogLines()
        host = FakeVMHost(vmName: "slot", log: log)
        sessions = Sessions(log: log)
        registrations = FakeRegistrations(log: log)
        let directory = TemporaryFolders.path("warm-drain")
        let cache = try verifiedRunnerCache(in: directory)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        host.onStart("echo \"Runner configured") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        host.onStart(registration == .script ? "run-job" : "run.sh", withLines: { [sessions] _, lines in sessions.handle(lines) })
        if let cloneGate {
            host.onTart("clone") { _ in await cloneGate.wait() }
        }
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        session.answer("POST", "/orgs/org/actions/runners/registration-token", status: 201, body: #"{"token":"runner-token"}"#)
        session.answer("GET", "/orgs/org/actions/runners", status: 200, body: #"{"total_count":0,"runners":[]}"#)
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: quiet)
        let provisioner: Config.Provisioner = registration == .script
            ? .init(type: .script, script: .init(run: "run-job"), github: nil)
            : .init(type: .github, script: nil, github: GitHubProvisionerConfig(
                appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil,
                registration: registration == .token ? .token : .jit
            ))
        let config = Config.RunnerConfig(
            name: "slot",
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [],
                cache: Config.Cache(hostPath: cache.path, name: nil),
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: provisioner,
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        let control = control
        handle = WarmDrainHandle(
            label: "slot",
            control: control,
            registrations: registrations,
            registrationScope: (apiURL: "https://api.github.com", app: .appId(1), scope: .organization("org")),
            completedRuns: carriedRuns,
            clock: manual.clock,
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
            logger: Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
        )
        runner = Runner(
            tart: tart,
            github: registration == .script ? nil : GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom),
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: control,
            vmName: "slot",
            logLabel: "slot",
            logLevel: .debug,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            drain: handle,
            carriedRuns: carriedRuns
        )
    }

    func start() -> Task<Void, Error> {
        let runner = runner
        return Task { try await runner.run() }
    }

    func waitFor(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @Sendable () async -> Bool) async throws {
        if try await eventually(condition) {
            return
        }
        Issue.record("timed out waiting for \(what); events: \(log.entries)", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    func waitForPhase(_ phase: WarmDrainHandle.Phase, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("phase \(phase)", sourceLocation: sourceLocation) { await self.handle.phase == phase }
    }

    func waitForSession(_ number: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> FakeListener {
        try await waitFor("run.sh session \(number)", sourceLocation: sourceLocation) { self.sessions.count >= number }
        return sessions.session(number)
    }

    func listen(_ number: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> FakeListener {
        let session = try await waitForSession(number, sourceLocation: sourceLocation)
        session.print("√ Listening for Jobs")
        try await waitForPhase(.listening, sourceLocation: sourceLocation)
        return session
    }

    // What a failed iteration logs: its error, a scheduled restart, or a cleanup for a failed stage.
    var failureLines: [String] {
        lines.lines.filter { line in
            ["[error]", "restart scheduled", "reason: provisioner failed", "runOnce failed", "did not complete"].contains { line.contains($0) }
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct WarmDrainTests {
    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainWhileBootingLetsTheBootFinishAndStopsAtTheGateWithoutFailing(_ purpose: DrainPurpose) async throws {
        let gate = Latch()
        let f = try WarmDrainFixture(stopAfter: 1, cloneGate: gate)
        let task = f.start()
        try await f.waitForPhase(.booting)

        await f.handle.drain(purpose: purpose)
        gate.open()
        try await f.waitForPhase(.parked)

        #expect(f.sessions.count == 0)
        #expect(f.log.last("tart delete slot")! > f.log.first("tart clone slot")!)
        #expect(f.failureLines.isEmpty, "\(f.failureLines)")
        #expect(await f.handle.state == .quiet)
        #expect(await f.handle.completedRuns == 0)

        await f.handle.callOff()
        let session = try await f.listen(1)
        session.print("Running job: build")
        session.end(exitCode: 0)
        try await task.value
        #expect(await f.handle.completedRuns == 1)
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aVMThatBootsDuringADrainIsStoppedBeforePreRunAndTheRunnerInstall(_ purpose: DrainPurpose) async throws {
        let gate = Latch()
        let f = try WarmDrainFixture(stopAfter: 1, cloneGate: gate)
        let task = f.start()
        try await f.waitForPhase(.booting)

        await f.handle.drain(purpose: purpose)
        gate.open()
        try await f.waitForPhase(.parked)

        #expect(f.host.callCount("uname -s") == 0)
        #expect(f.failureLines.isEmpty, "\(f.failureLines)")
        task.cancel()
        _ = await task.result
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aDrainBeforeTheGateParksTheLoopAndCallingOffBootsAFreshVM(_ purpose: DrainPurpose) async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        await f.handle.drain(purpose: purpose)
        let task = f.start()
        try await f.waitForPhase(.parked)
        #expect(f.host.callCount("tart clone") == 0)
        #expect(await f.handle.purpose == purpose)

        await f.handle.callOff()
        let session = try await f.listen(1)
        session.print("Running job: build")
        session.end(exitCode: 0)
        try await task.value
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func anIdleJITRunnerIsDeletedBeforeRunShIsStoppedAndTheLoopParksWithoutFailing(_ purpose: DrainPurpose) async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain(purpose: purpose)
        try await f.waitFor("the DELETE") { f.log.count("DELETE 42") == 1 }
        #expect(await f.handle.advance() == .waitingForGitHub)
        #expect(!first.terminated)
        f.manual.advance(by: .seconds(10))
        await f.handle.advance()
        try await f.waitFor("run.sh to be stopped") { first.terminated }
        try await f.waitForPhase(.parked)

        #expect(f.log.first("DELETE 42")! < f.log.first("run.sh terminated")!)
        #expect(f.lines.count("for \(purpose.goal)") == 2, "\(f.lines.lines)")
        #expect(f.failureLines.isEmpty, "\(f.failureLines)")
        #expect(await f.handle.completedRuns == 0)

        await f.handle.callOff()
        let second = try await f.listen(2)
        second.print("Running job: build")
        second.end(exitCode: 0)
        try await task.value
        #expect(await f.handle.completedRuns == 1)
    }

    @Test func aJITRunShThatExitsByItselfAfterTheDeleteIsADrainedIteration() async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain()
        try await f.waitFor("the DELETE") { f.log.count("DELETE 42") == 1 }
        try await f.waitFor("the veto window") { await f.handle.advance() == .waitingForGitHub && f.lines.count("deleted runner") == 1 }
        first.end(exitCode: 1)
        try await f.waitForPhase(.parked)

        #expect(f.failureLines.isEmpty, "\(f.failureLines)")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aRunnerGitHubCallsBusyIsKeptUntilItsJobEnds(_ purpose: DrainPurpose) async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        f.registrations.onDelete(.busy("runner is running a job"))
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain(purpose: purpose)
        try await f.waitForPhase(.busy)
        #expect(await f.handle.advance() == .busy)
        f.manual.advance(by: .seconds(60))
        await f.handle.advance()
        #expect(!first.terminated)
        // A stop now during that job tells the runner, though run.sh never printed Running job.
        try await f.waitFor("the busy answer at the control") { await f.control.sessionHoldsJob }

        first.end(exitCode: 0)
        try await task.value
        #expect(f.log.count("DELETE 42") == 1)
        #expect(await f.handle.completedRuns == 1)
    }

    @Test func aJobMarkerInTheVetoWindowKeepsTheRunner() async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain()
        try await f.waitFor("the delete to be answered") { f.lines.count("deleted runner") == 1 }
        f.manual.advance(by: .seconds(4))
        first.print("Running job: build")
        try await f.waitForPhase(.busy)
        f.manual.advance(by: .seconds(10))
        await f.handle.advance()
        #expect(!first.terminated)

        first.end(exitCode: 0)
        try await task.value
        #expect(await f.handle.completedRuns == 1)
    }

    @Test func aFailedDeleteIsTriedAgainOnceItIsDue() async throws {
        let f = try WarmDrainFixture(stopAfter: nil)
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500"), .deleted)
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain()
        try await f.waitFor("the first answer") { f.lines.count("is not deleted yet") == 1 }
        await f.handle.advance()
        #expect(f.log.count("DELETE 42") == 1)
        f.manual.advance(by: .seconds(30))
        await f.handle.advance()
        try await f.waitFor("the second DELETE") { f.lines.count("deleted runner") == 1 }
        #expect(f.log.count("DELETE 42") == 2)
        #expect(!first.terminated)

        task.cancel()
        _ = await task.result
    }

    @Test(arguments: [DrainPurpose.reload, .stop])
    func aRemovalGitHubNeverConfirmsCountsAsQuietAfterTheLimitUnlessAJobShows(_ purpose: DrainPurpose) async throws {
        let f = try WarmDrainFixture(stopAfter: nil)
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500"))
        let task = f.start()
        let first = try await f.listen(1)

        await f.handle.drain(purpose: purpose)
        try await f.waitFor("the first answer") { f.lines.count("is not deleted yet") == 1 }
        f.manual.advance(by: Drain.removalLimit - .seconds(1))
        #expect(await f.handle.advance() == .waitingForGitHub)
        f.manual.advance(by: .seconds(1))
        #expect(await f.handle.advance() == .quiet)
        await f.handle.advance()
        #expect(f.lines.count("\(purpose.name): GitHub has not confirmed the removal of runner") == 1)
        #expect(f.lines.count("; \(purpose.shutdown) stops it") == 1)
        #expect(!first.terminated)

        first.print("Running job: build")
        try await f.waitForPhase(.busy)
        #expect(await f.handle.advance() == .busy)

        task.cancel()
        _ = await task.result
    }

    @Test func theTokenPathWaitsForListeningAndKeepsARunnerThatTakesAJobAfterALookupFoundNothing() async throws {
        let f = try WarmDrainFixture(stopAfter: 1, registration: .token)
        let task = f.start()
        let first = try await f.waitForSession(1)
        try await f.waitForPhase(.registering)

        await f.handle.drain()
        #expect(await f.handle.advance() == .stopping)
        #expect(f.log.count("find ") == 0)

        f.manual.advance(by: .seconds(5))
        first.print("√ Listening for Jobs")
        try await f.waitFor("the lookup") { f.log.count("find slot-") == 1 }
        try await f.waitFor("the lookup to be answered") { f.lines.count("deleted runner") == 1 }
        f.manual.advance(by: .seconds(7))
        first.print("Running job: build")
        try await f.waitForPhase(.busy)
        f.manual.advance(by: .seconds(10))
        await f.handle.advance()
        #expect(!first.terminated)

        first.end(exitCode: 0)
        try await task.value
        #expect(await f.handle.completedRuns == 1)
    }

    @Test func aTokenRunnerThatNeverPrintsListeningIsRemovedAfterTheFallback() async throws {
        let f = try WarmDrainFixture(stopAfter: nil, registration: .token)
        let task = f.start()
        let first = try await f.waitForSession(1)
        try await f.waitForPhase(.registering)

        await f.handle.drain()
        f.manual.advance(by: .seconds(119))
        await f.handle.advance()
        #expect(f.log.count("find ") == 0)
        f.manual.advance(by: .seconds(1))
        await f.handle.advance()
        try await f.waitFor("the lookup to be answered") { f.lines.count("deleted runner") == 1 }
        f.manual.advance(by: .seconds(10))
        await f.handle.advance()
        try await f.waitFor("run.sh to be stopped") { first.terminated }
        try await f.waitForPhase(.parked)
        #expect(f.failureLines.isEmpty, "\(f.failureLines)")

        task.cancel()
        _ = await task.result
    }

    @Test func aRunningScriptCountsAsBusyAndIsLeftToFinish() async throws {
        let f = try WarmDrainFixture(stopAfter: nil, registration: .script)
        let task = f.start()
        let script = try await f.waitForSession(1)
        try await f.waitForPhase(.busy)

        await f.handle.drain()
        #expect(await f.handle.advance() == .busy)
        script.end(exitCode: 0)
        try await f.waitForPhase(.parked)
        #expect(await f.handle.completedRuns == 1)
        #expect(f.sessions.count == 1)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func aShutdownDuringADrainStillEndsAParkedLoop() async throws {
        let f = try WarmDrainFixture(stopAfter: nil)
        await f.handle.drain()
        let task = f.start()
        try await f.waitForPhase(.parked)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await f.handle.phase == .ended)
    }

    @Test func runsCarriedFromBeforeAReloadCountTowardStopAfter() async throws {
        let f = try WarmDrainFixture(stopAfter: 2, carriedRuns: 1)
        let task = f.start()
        let session = try await f.listen(1)
        session.print("Running job: build")
        session.end(exitCode: 0)
        try await task.value
        #expect(f.sessions.count == 1)
        #expect(await f.handle.completedRuns == 2)
    }

    @Test func theDrainAddsUpItsHandles() async throws {
        let f = try WarmDrainFixture(stopAfter: 1)
        let drain = Drain(handles: [f.handle])
        let task = f.start()
        let first = try await f.listen(1)
        first.print("Running job: build")
        try await f.waitForPhase(.busy)

        await drain.begin()
        #expect(await drain.status() == DrainStatus(warmJobs: 1))
        #expect(await drain.status().quiet == false)
        first.end(exitCode: 0)
        try await task.value
        #expect(await drain.status().quiet)
        #expect(await drain.completedRuns() == ["slot": 1])
    }

    // The real Drain ignored a second begin, so a drain to stop that took over a reload's drain kept its words.
    @Test func aDrainToStopThatTakesOverAReloadDrainPassesItsPurposeOn() async throws {
        let lines = try LogLines()
        let handle = WarmDrainHandle(label: "slot", control: RunnerControl(), registrations: nil, registrationScope: nil, logger: Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink))
        let drain = Drain(handles: [handle])

        await drain.begin(.reload)
        #expect(await handle.purpose == .reload)
        await drain.begin(.stop)
        #expect(await handle.purpose == .stop)
        #expect(await drain.purpose == .stop)
        #expect(await handle.draining)
    }

    // The SIGUSR1 handler begins the drain to stop at once, so a reload's call-off or begin can still come after it.
    @Test func aDrainToStopIsNeitherCalledOffNorTurnedBackIntoAReload() async throws {
        let lines = try LogLines()
        let handle = WarmDrainHandle(label: "slot", control: RunnerControl(), registrations: nil, registrationScope: nil, logger: Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink))
        let drain = Drain(handles: [handle])

        await drain.begin(.stop)
        await drain.callOff()
        await drain.begin(.reload)
        #expect(await drain.draining)
        #expect(await drain.purpose == .stop)
        #expect(await handle.draining)
        #expect(await handle.purpose == .stop)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct WarmLeftoverDrainTests {
    // The fix for a wait that cannot end, such as a new key or an App put back, comes through a reload.
    @Test func aReloadDoesNotWaitForALeftoverAndItsRestartLeavesTheVMToTheNewProcess() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.failed("the delete of runner 42 answered 500"))
        try await f.leftover()
        let url = try f.write(warmRecord())
        let drain = Drain(handles: [f.drain])
        let work = f.start()
        try await f.waitForWait()

        await drain.begin()
        #expect(await drain.status().quiet)
        await Run.stopRunners(work, slots: [WarmSlot(control: f.control, coordinator: f.coordinator)], sparingLeftovers: true)

        #expect(f.host.isRunning(WarmLeftoverFixture.vm))
        #expect(f.count("tart stop") == 0 && f.count("tart delete") == 0)
        #expect(f.exists(url))
        #expect(f.lines.count("leaving leftover VM slot to the restarted sand") == 1)
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aBusyLeftoverFoundDuringADrainCountsAsNoJobAndTheLoopParksOnceItGoes() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        try f.write(warmRecord())
        let drain = Drain(handles: [f.drain])
        await drain.begin()
        let work = f.start()
        try await f.waitForWait()
        #expect(await drain.status() == DrainStatus())

        f.sleeps.release()
        try await f.waitFor("the loop to park") { await f.drain.phase == .parked }

        #expect(!f.host.isListed(WarmLeftoverFixture.vm))
        #expect(f.count("tart clone") == 0)
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aDrainToStopWaitsForARunningLeftoverWhoseAppTheConfigNoLongerNamesUntilItsVMStops() async throws {
        let f = try WarmLeftoverFixture(apps: [])
        try await f.leftover()
        let url = try f.write(warmRecord())
        let drain = Drain(handles: [f.drain])
        let work = f.start()
        try await f.waitForWait()

        await drain.begin(.stop)
        #expect(await drain.status() == DrainStatus(warmJobs: 1, leftoverJobs: 1))

        f.stopLeftover()
        f.sleeps.release()
        try await f.waitFor("the loop to park") { await f.drain.phase == .parked }

        #expect(await drain.status().quiet)
        #expect(try WarmRecords.read(url).phase == "vmGone")
        #expect(f.count("DELETE") == 0 && f.count("tart clone") == 0)
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aDrainToStopWaitsForALeftoverWhoseRunnerIsBusyAndCountsItAsAWarmJob() async throws {
        let f = try WarmLeftoverFixture()
        f.registrations.onDelete(.busy("running a job"), .deleted)
        try await f.leftover()
        let url = try f.write(warmRecord())
        let drain = Drain(handles: [f.drain])
        let work = f.start()
        try await f.waitForWait()

        await drain.begin(.stop)
        #expect(await drain.status() == DrainStatus(warmJobs: 1, leftoverJobs: 1))

        f.sleeps.release()
        try await f.waitFor("the loop to park") { await f.drain.phase == .parked }

        #expect(await drain.status().quiet)
        #expect(!f.host.isListed(WarmLeftoverFixture.vm) && !f.exists(url))
        #expect(f.count("tart clone") == 0)
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }

    @Test func aDrainToStopCountsALeftoverWhoseRecordsAreHeldButNotReadYet() async throws {
        let f = try WarmLeftoverFixture()
        try await f.leftover()
        try f.write(warmRecord())
        #expect(f.lock.acquire() == .acquired)
        let drain = Drain(handles: [f.drain])

        await drain.begin(.stop)

        #expect(await drain.status() == DrainStatus(warmJobs: 1, leftoverJobs: 1))
    }

    @Test func anIdleLeftoverFoundDuringADrainIsRemovedAndTheLoopParks() async throws {
        let f = try WarmLeftoverFixture()
        try await f.leftover()
        let url = try f.write(warmRecord())
        await f.drain.drain()
        let work = f.start()
        try await f.waitFor("the loop to park") { await f.drain.phase == .parked }

        #expect(try f.index("DELETE 42") < f.index("tart stop slot"))
        #expect(!f.exists(url) && f.count("tart clone") == 0)
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}
