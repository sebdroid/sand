import Foundation
import Testing
@testable import sand

private final class ControllerFixture: Sendable {
    let file: FakeConfigFile
    let checker = FakeChecker()
    let drain = FakeDrain()
    let manual = ManualDemandClock()
    let lines: LogLines
    let controller: ReloadController

    init(running: String = ReloadSamples.first, watch: Bool = false, checker: ReloadChecking? = nil, rejected: ReloadRejection? = nil) async throws {
        file = FakeConfigFile(running)
        lines = try LogLines()
        controller = ReloadController(
            running: ReloadSamples.snapshot(running),
            watch: watch,
            read: file.read,
            checker: checker ?? self.checker,
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: manual.clock,
            sleep: { _ in },
            rejected: rejected,
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false)
    }

    // What the SIGUSR1 handler does, and the controller handling the event it sends.
    func drainToStop() async -> ReloadController.Outcome? {
        controller.drainToStop()
        return await controller.handle(.drainToStop(.sigusr1))
    }

    // What the SIGINT handler does when the drain takes it, and the controller handling the event it sends.
    func interrupt() async -> ReloadController.Outcome? {
        #expect(controller.takeInterrupt())
        controller.drainToStop(signal: .sigint)
        return await controller.handle(.drainToStop(.sigint))
    }

    func hangup() async -> ReloadController.Outcome? {
        await controller.handle(.hangup)
    }

    func tick() async -> ReloadController.Outcome? {
        await controller.handle(.tick)
    }

    var drainEvents: [String] {
        get async { await drain.events }
    }
}

private func isStop(_ outcome: ReloadController.Outcome?, workEnded: Bool = false) -> Bool {
    if case .stop(let ended) = outcome {
        return ended == workEnded
    }
    return false
}

/// Valid, but each check waits until the test lets it go.
private final class HeldChecker: ReloadChecking, Sendable {
    let entered = Latch()
    let release = Latch()

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
        entered.open()
        await release.wait()
        return .valid(ReloadSamples.config(String(decoding: snapshot.data, as: UTF8.self)))
    }
}

private func restartTarget(_ outcome: ReloadController.Outcome?) -> ReloadTarget? {
    if case .restart(let target) = outcome {
        return target
    }
    return nil
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ReloadControllerTests {
    @Test func aSIGHUPWithNoChangeDrainsAndLogsTheChangeLine() async throws {
        let f = try await ControllerFixture()
        _ = await f.hangup()

        #expect(await f.drainEvents == ["begin"])
        #expect(await f.controller.isDraining)
        #expect(f.lines.count("SIGHUP: reloading \(ReloadSamples.path) (sha256 \(ReloadSamples.snapshot(ReloadSamples.first).shortSHA))") == 1)
        #expect(f.lines.count("config change in \(ReloadSamples.path)") == 1)
        #expect(f.lines.count("(sha256 \(ReloadSamples.snapshot(ReloadSamples.first).shortSHA)): no change to what sand serves") == 1)
        #expect(f.lines.count("draining for reload: no new jobs; 0 running jobs finish first") == 1)
    }

    @Test func aSecondSIGHUPStartsNoSecondDrain() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1, onDemandJobs: 2))
        _ = await f.hangup()
        _ = await f.hangup()

        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("SIGHUP: already reloading; 3 running jobs left") == 1)
        #expect(f.lines.count("draining for reload") == 1)
    }

    @Test func aSIGHUPOnAnInvalidFileIsRefusedEachTimeAndDrainsNothing() async throws {
        let f = try await ControllerFixture()
        f.file.set(ReloadSamples.second)
        f.checker.answer(ReloadSamples.second, .invalid(.content, ["[error] script[0]: bad"]))
        _ = await f.hangup()
        _ = await f.hangup()

        #expect(await f.drainEvents.isEmpty)
        #expect(f.lines.count("not applied: [error] script[0]: bad") == 2)
        #expect(f.lines.count("reload refused: \(ReloadSamples.path)") == 2)
        #expect(f.lines.count("stays unapplied until it changes again or sand gets SIGHUP") == 2)
    }

    // A start accepts an unknown key with a warning, so the running config can have one, and then a forced
    // reload of the same file must still refuse it.
    @Test func aSIGHUPOnAnUnchangedFileWithAnUnknownKeyIsRefusedAndSandServesOn() async throws {
        let running = ReloadSamples.first + "\npollIntervall: 30s\n"
        let root = TemporaryFolders.path("reload-unknown-key")
        let file = FakeConfigFile(running)
        let drain = FakeDrain()
        let lines = try LogLines()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(running),
            watch: true,
            read: file.read,
            checker: FullReloadCheck(
                base: ReloadCheck(
                    only: [],
                    guestDetector: GuestOSDetector(tartHome: root.appendingPathComponent("tart")),
                    stateDirectory: root.appendingPathComponent("state/sand"),
                    logger: Logger(label: "test", minimumLevel: .critical),
                    missingCommands: { _ in [] }
                ),
                child: nil
            ),
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: ManualDemandClock().clock,
            sleep: { _ in },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false)

        #expect(await controller.handle(.hangup) == nil)
        #expect(await controller.handle(.tick) == nil)
        #expect(await controller.handle(.hangup) == nil)

        #expect(await drain.events.isEmpty)
        #expect(await !controller.isDraining)
        #expect(await controller.running == ReloadSamples.snapshot(running))
        let sha = ReloadSamples.snapshot(running).sha256
        #expect(lines.count("[error] sand.reload config \(ReloadSamples.path) (sha256 \(sha)) not applied: [warning] unknown key 'pollIntervall'; did you mean 'pollInterval'? (a reload refuses a config with a key sand does not know)") == 2)
        #expect(lines.count("reload refused: \(ReloadSamples.path) (sha256 \(ReloadSamples.snapshot(running).shortSHA)) is not valid: [warning] unknown key 'pollIntervall'") == 2)
        #expect(lines.count("config change in") == 0)
    }

    @Test func aSIGHUPOnAMissingFileIsRefused() async throws {
        let f = try await ControllerFixture()
        f.file.set(nil)
        _ = await f.hangup()

        #expect(await f.drainEvents.isEmpty)
        #expect(f.lines.count("reload refused: \(ReloadSamples.path) is missing") == 1)
        #expect(f.checker.checks.isEmpty)
    }

    @Test func aSIGHUPThatCannotReadTheFileDuringADrainLetsTheDrainGoOn() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.hangup()
        f.file.set(nil)
        _ = await f.hangup()

        #expect(f.lines.count("reload refused") == 0)
        #expect(f.lines.count("SIGHUP: \(ReloadSamples.path) is missing; the reload under way goes on") == 1)
        #expect(await f.controller.isDraining)

        f.file.set(ReloadSamples.second)
        await f.drain.set(DrainStatus())
        #expect(restartTarget(await f.tick())?.snapshot.sha256 == ReloadSamples.snapshot(ReloadSamples.second).sha256)
    }

    @Test func environmentProblemsAreCheckedAgainEveryMinuteWithoutANewLine() async throws {
        let f = try await ControllerFixture()
        f.file.set(ReloadSamples.second)
        f.checker.answer(ReloadSamples.second, .invalid(.environment, ["required commands not found in PATH: tart"]), .invalid(.environment, ["required commands not found in PATH: tart"]), .valid(ReloadSamples.config(ReloadSamples.second)))
        _ = await f.hangup()
        #expect(f.lines.count("sand checks \(ReloadSamples.path) again every minute") == 1)

        f.manual.advance(by: .seconds(59))
        _ = await f.tick()
        #expect(f.checker.checks.count == 1)

        f.manual.advance(by: .seconds(1))
        _ = await f.tick()
        #expect(f.checker.checks.count == 2)
        #expect(f.lines.count("not applied: required commands not found in PATH: tart") == 1)
        #expect(await f.drainEvents.isEmpty)

        f.manual.advance(by: .seconds(60))
        _ = await f.tick()
        #expect(await f.drainEvents == ["begin"])
    }

    @Test func aDrainIsCalledOffWhenTheFileTurnsInvalid() async throws {
        let f = try await ControllerFixture()
        f.file.set(ReloadSamples.second)
        _ = await f.hangup()
        f.file.set(ReloadSamples.third)
        f.checker.answer(ReloadSamples.third, .invalid(.content, ["[error] bad"]))
        _ = await f.hangup()

        #expect(await f.drainEvents == ["begin", "callOff"])
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) is no longer valid") == 1)
        #expect(!(await f.controller.isDraining))
    }

    @Test func aFurtherValidChangeRetargetsWithoutASecondDrainLine() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.hangup()
        f.file.set(ReloadSamples.third)
        _ = await f.hangup()

        #expect(await f.drainEvents == ["begin"])
        #expect(f.lines.count("config change in") == 2)
        #expect(f.lines.count("draining for reload") == 1)
        await f.drain.set(DrainStatus())
        let target = restartTarget(await f.tick())
        #expect(target?.snapshot == ReloadSamples.snapshot(ReloadSamples.third))
    }

    @Test func theWaitingLineComesAtMostOnceAMinuteWithTheCounts() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1, onDemandJobs: 1, waitingForGitHub: 1, stopping: 2))
        _ = await f.hangup()
        _ = await f.tick()
        #expect(f.lines.count("reload waiting") == 0)

        f.manual.advance(by: .seconds(60))
        _ = await f.tick()
        _ = await f.tick()
        #expect(f.lines.count("reload waiting for 2 running jobs (1 warm, 1 on-demand); 1 runners wait for GitHub to confirm their removal; 2 runners still stopping") == 1)
    }

    @Test func aQuietDrainPassesTheLastCheckAndRestarts() async throws {
        let f = try await ControllerFixture()
        f.file.set(ReloadSamples.second)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.hangup()
        #expect(restartTarget(await f.tick()) == nil)

        await f.drain.set(DrainStatus())
        let target = restartTarget(await f.tick())
        #expect(target?.snapshot == ReloadSamples.snapshot(ReloadSamples.second))
        #expect(target?.config.runnerTypes.first?.stopAfter == 3)
        #expect(f.checker.checks.count == 2)
        #expect(f.lines.count("reload: no job is running; restarting on \(ReloadSamples.path) (sha256 \(ReloadSamples.snapshot(ReloadSamples.second).shortSHA)) with /usr/local/bin/sand") == 1)
    }

    @Test func aFailingLastCheckCallsTheReloadOff() async throws {
        let f = try await ControllerFixture()
        f.file.set(ReloadSamples.second)
        f.checker.answer(ReloadSamples.second, .valid(ReloadSamples.config(ReloadSamples.second)), .invalid(.content, ["[error] \(ReloadSamples.path) validate found a problem"]))
        _ = await f.hangup()
        #expect(restartTarget(await f.tick()) == nil)

        #expect(await f.drainEvents == ["begin", "callOff"])
        #expect(f.lines.count("reload called off: the last check before the restart failed") == 1)
    }

    @Test func triggersWhileRestartingAreIgnored() async throws {
        let f = try await ControllerFixture()
        _ = await f.hangup()
        #expect(restartTarget(await f.tick()) != nil)
        _ = await f.hangup()

        #expect(f.lines.count("SIGHUP: the reload is already restarting") == 1)
        #expect(await f.drainEvents == ["begin"])
    }

    @Test func theWorkEndingDuringADrainEndsServing() async throws {
        let f = try await ControllerFixture()
        _ = await f.hangup()
        guard case .ended = await f.controller.handle(.workEnded) else {
            Issue.record("expected the end of the work to end serving")
            return
        }
        #expect(f.lines.count("reload dropped: the runners finished on their own") == 1)
    }

    @Test func aRestartInThisProcessServesTheTargetAsTheRunningConfig() async throws {
        let f = try await ControllerFixture()
        await f.controller.restarted(on: ReloadSamples.snapshot(ReloadSamples.second))
        #expect(await f.controller.running == ReloadSamples.snapshot(ReloadSamples.second))
        #expect(!(await f.controller.isDraining))
    }

    @Test func aSIGHUPBeforeServingIsHandledOnceServingStarts() async throws {
        let f = try await ControllerFixture()
        let ticks = TickGate()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            read: f.file.read,
            checker: f.checker,
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: f.manual.clock,
            sleep: { duration in
                if duration == ReloadController.tickInterval {
                    try await ticks.wait()
                }
            },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: f.lines.sink)
        )
        controller.hangup()
        let work = Task<Void, Error> { try await Task.sleep(for: .seconds(3_600)) }
        let serving = Task { await controller.serve(drain: f.drain, holdsStateLock: false, work: work) }
        try await waitUntil("the drain") { await !f.drain.events.isEmpty }
        #expect(await f.drain.events == ["begin"])

        ticks.fire()
        guard case .restart = await serving.value else {
            Issue.record("expected a restart")
            return
        }
        work.cancel()
    }

    // MARK: Draining to stop

    @Test func aSIGUSR1DrainsForAStopAndLogsItsStartLine() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1, onDemandJobs: 1))
        #expect(await f.drainToStop() == nil)
        #expect(await f.drainToStop() == nil)

        #expect(await f.drainEvents == ["begin stop"])
        #expect(await f.controller.isDrainingToStop)
        #expect(f.controller.stopRequested)
        #expect(f.lines.count("drain to stop: started by SIGUSR1; no new jobs, 2 running jobs finish first") == 1)
        #expect(f.lines.count("drain to stop: SIGUSR1 again; 2 running jobs left") == 1)
    }

    @Test func aDrainToStopWaitsForTheRunningJobThenEndsInAStopNotARestart() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.drainToStop()
        #expect(await f.tick() == nil)

        await f.drain.set(DrainStatus())
        #expect(isStop(await f.tick()))
        #expect(f.checker.checks.isEmpty)
        #expect(f.lines.count("drain to stop: no job is running; stopping the VMs") == 1)
        #expect(f.lines.count("restarting") == 0)
    }

    @Test func theDrainToStopWaitingLineComesAtMostOnceAMinuteWithTheCounts() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1, onDemandJobs: 1, waitingForGitHub: 1, stopping: 2, leftBehind: 1))
        _ = await f.drainToStop()
        _ = await f.tick()
        #expect(f.lines.count("drain to stop waiting") == 0)

        f.manual.advance(by: .seconds(60))
        _ = await f.tick()
        _ = await f.tick()
        #expect(f.lines.count("drain to stop waiting for 2 running jobs (1 warm, 1 on-demand); 1 runners wait for GitHub to confirm their removal; 2 runners still stopping; 1 recorded runners stay for the next start") == 1)
        #expect(f.lines.count("reload waiting") == 0)
    }

    @Test func theDrainToStopWaitingLineNamesTheJobsOfLeftoverVMs() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 2, leftoverJobs: 1))
        _ = await f.drainToStop()
        f.manual.advance(by: .seconds(60))

        #expect(await f.tick() == nil)
        #expect(f.lines.count("drain to stop waiting for 2 running jobs (2 warm, 0 on-demand); 1 of the warm jobs run in VMs an earlier sand left") == 1)
    }

    @Test func aSIGHUPDuringADrainToStopStartsNoReload() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.drainToStop()
        #expect(await f.hangup() == nil)

        #expect(f.checker.checks.isEmpty)
        #expect(await f.controller.isDrainingToStop)
        #expect(await f.drainEvents == ["begin stop"])
        #expect(f.lines.count("drain to stop: SIGHUP ignored; sand does not reload while it drains to stop or after it") == 1)
        #expect(f.lines.count("config change in") == 0)
    }

    @Test func aConfigChangeDuringADrainToStopIsNotAppliedButSaidOnce() async throws {
        let f = try await ControllerFixture(watch: true)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.drainToStop()
        f.file.set(ReloadSamples.second)
        _ = await f.tick()
        _ = await f.tick()

        #expect(f.checker.checks.isEmpty)
        #expect(await f.drainEvents == ["begin stop"])
        #expect(f.lines.count("drain to stop: config change in \(ReloadSamples.path) ignored; the next start reads it") == 1)
        #expect(f.lines.count("config change in \(ReloadSamples.path) (sha256") == 0)
    }

    @Test func aSIGUSR1DuringAReloadDrainTurnsItIntoADrainToStop() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.hangup()
        _ = await f.drainToStop()

        #expect(await f.drainEvents == ["begin", "begin stop"])
        #expect(f.lines.count("drain to stop: started by SIGUSR1 during a reload, which is dropped; no new jobs, 1 running jobs finish first") == 1)
        await f.drain.set(DrainStatus())
        #expect(isStop(await f.tick()))
        #expect(f.checker.checks.count == 1)
        #expect(f.lines.count("restarting on") == 0)
    }

    @Test func theWorkEndingDuringADrainToStopEndsInAStop() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.drainToStop()

        #expect(isStop(await f.controller.handle(.workEnded), workEnded: true))
        #expect(f.lines.count("drain to stop: the runners finished on their own") == 1)
    }

    // A check already running when SIGUSR1 comes must neither hold the drain to stop back nor start a reload's drain.
    @Test func aSIGUSR1DuringACheckBeginsTheDrainToStopAtOnceAndNoReloadDrain() async throws {
        let checker = HeldChecker()
        let f = try await ControllerFixture(checker: checker)
        f.file.set(ReloadSamples.second)
        let hangup = Task { await f.controller.handle(.hangup) }
        await checker.entered.wait()
        f.controller.drainToStop()
        try await waitUntil("the drain to stop, while the check still runs") { await f.drainEvents == ["begin stop"] }
        checker.release.open()
        _ = await hangup.value

        #expect(f.lines.count("draining for reload") == 0)
        _ = await f.controller.handle(.drainToStop(.sigusr1))
        #expect(await f.drainEvents == ["begin stop"])
        #expect(f.lines.count("drain to stop: started by SIGUSR1; no new jobs") == 1)
    }

    // The content a start found rejected was logged then, so a drain to stop right after the start does not call it a
    // change.
    @Test func aDrainToStopRightAfterAStartDoesNotCallTheRejectedFileAChange() async throws {
        let rejected = ReloadRejection(snapshot: ReloadSamples.snapshot(ReloadSamples.second), kind: .content, problems: ["runnerTypes[0].vm: bad"])
        let f = try await ControllerFixture(watch: true, rejected: rejected)
        f.file.set(ReloadSamples.second)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.drainToStop()
        _ = await f.tick()

        #expect(f.lines.count("config change in") == 0)
        f.file.set(ReloadSamples.third)
        _ = await f.tick()
        #expect(f.lines.count("drain to stop: config change in \(ReloadSamples.path) ignored") == 1)
    }

    @Test func theStoppedSandSaysOnceAnHourThatItWaitsToBeStopped() async throws {
        let f = try await ControllerFixture()
        let ticks = TickGate()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            read: f.file.read,
            checker: f.checker,
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: f.manual.clock,
            sleep: { duration in
                if duration == ReloadController.tickInterval {
                    try await ticks.wait()
                }
            },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: f.lines.sink)
        )
        let reminder = "drain to stop: done; sand serves nothing and waits to be stopped"
        let stopped = Task { await controller.stayStopped() }
        // A tick is handled once the ticker sleeps again; the hangup after it is answered after it.
        func tick(after seconds: Int64, answers: Int) async throws {
            try await waitUntil("the ticker") { ticks.waiting > 0 }
            f.manual.advance(by: .seconds(seconds))
            ticks.fire()
            try await waitUntil("the tick") { ticks.waiting > 0 }
            controller.hangup()
            try await waitUntil("the hangup's answer") { f.lines.count("SIGHUP ignored") == answers }
        }
        try await tick(after: 3_599, answers: 1)
        #expect(f.lines.count(reminder) == 0)
        try await tick(after: 1, answers: 2)
        #expect(f.lines.count(reminder) == 1)
        try await tick(after: 3_599, answers: 3)
        #expect(f.lines.count(reminder) == 1)
        try await tick(after: 1, answers: 4)
        #expect(f.lines.count(reminder) == 2)
        stopped.cancel()
        await stopped.value
    }

    @Test func aSIGUSR1BeforeServingIsHandledOnceServingStarts() async throws {
        let f = try await ControllerFixture()
        let ticks = TickGate()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            read: f.file.read,
            checker: f.checker,
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: f.manual.clock,
            sleep: { duration in
                if duration == ReloadController.tickInterval {
                    try await ticks.wait()
                }
            },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: f.lines.sink)
        )
        controller.drainToStop()
        controller.hangup()
        #expect(controller.stopRequested)
        let work = Task<Void, Error> { try await Task.sleep(for: .seconds(3_600)) }
        let serving = Task { await controller.serve(drain: f.drain, holdsStateLock: false, work: work) }
        try await waitUntil("the drain") { await !f.drain.events.isEmpty }
        #expect(await f.drain.events == ["begin stop"])

        ticks.fire()
        #expect(isStop(await serving.value))
        #expect(f.lines.count("drain to stop: SIGHUP ignored") == 1)
        #expect(f.checker.checks.isEmpty)
        work.cancel()
    }

    // MARK: SIGINT

    @Test func aFirstSIGINTDrainsForAStopAndSaysThatASecondStopsNow() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1, onDemandJobs: 1))
        #expect(await f.interrupt() == nil)

        #expect(await f.drainEvents == ["begin stop"])
        #expect(await f.controller.isDrainingToStop)
        #expect(f.controller.interrupted)
        #expect(f.controller.stopSignal == .sigint)
        #expect(f.lines.count("drain to stop: started by SIGINT; no new jobs, 2 running jobs finish first; a second Ctrl-C stops now and fails them") == 1)
        #expect(f.lines.count("drain to stop: ") == 1)
        #expect(!f.controller.takeInterrupt())
    }

    @Test func aSIGINTDuringADrainStartedBySIGUSR1SaysThatASecondStopsNow() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.drainToStop()
        #expect(!f.controller.interrupted)
        #expect(await f.interrupt() == nil)

        #expect(f.lines.count("drain to stop: started by SIGUSR1; no new jobs, 1 running jobs finish first") == 1)
        #expect(f.lines.count("drain to stop: SIGINT; 1 running jobs left; a second Ctrl-C stops now and fails them") == 1)
        #expect(f.lines.count("SIGINT again") == 0)
        #expect(f.controller.stopSignal == .sigusr1)
        #expect(f.controller.interrupted)
        // A SIGUSR1 after the SIGINT is answered as before.
        _ = await f.drainToStop()
        #expect(f.lines.count("drain to stop: SIGUSR1 again; 1 running jobs left") == 1)
    }

    @Test func aSIGINTDuringAReloadDrainTurnsItIntoADrainToStop() async throws {
        let f = try await ControllerFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.hangup()
        #expect(await f.interrupt() == nil)

        #expect(await f.drainEvents == ["begin", "begin stop"])
        #expect(f.lines.count("drain to stop: started by SIGINT during a reload, which is dropped; no new jobs, 1 running jobs finish first; a second Ctrl-C stops now and fails them") == 1)
    }

    @Test(arguments: [StopSignal.sigusr1, .sigint])
    func aDrainToStopWithNoJobRunningEndsWithoutWaitingForATick(_ signal: StopSignal) async throws {
        let f = try await ControllerFixture()
        let outcome = signal == .sigint ? await f.interrupt() : await f.drainToStop()

        #expect(isStop(outcome))
        #expect(f.lines.count("drain to stop: started by \(signal.rawValue); no new jobs, 0 running jobs finish first") == 1)
        #expect(f.lines.count("drain to stop: no job is running; stopping the VMs") == 1)
    }

    // Once the runners have ended or a drain is over, nothing is left to drain, and the handler stops now.
    @Test func aSIGINTOnceTheRunnersHaveEndedIsNotTheDrains() async throws {
        let quiet = try await ControllerFixture()
        _ = await quiet.drainToStop()
        #expect(!quiet.controller.takeInterrupt())

        let ended = try await ControllerFixture()
        #expect(await ended.controller.handle(.workEnded) != nil)
        #expect(!ended.controller.takeInterrupt())

        let restarting = try await ControllerFixture()
        restarting.controller.drainEnded()
        #expect(!restarting.controller.takeInterrupt())
        #expect(!restarting.controller.interrupted)
    }

    // No event answers a request before a setup is served, so the line comes with the signal and is not repeated.
    @Test func aSIGINTBeforeServingIsSaidAtOnceAndEndsTheServingWithoutATick() async throws {
        let lines = try LogLines()
        let ticks = TickGate()
        let drain = FakeDrain()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            read: FakeConfigFile(ReloadSamples.first).read,
            checker: FakeChecker(),
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: ManualDemandClock().clock,
            sleep: { duration in
                if duration == ReloadController.tickInterval {
                    try await ticks.wait()
                }
            },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        #expect(controller.takeInterrupt())
        controller.drainToStop(signal: .sigint)
        #expect(lines.count("drain to stop: started by SIGINT while no runner serves; no runner starts; a second Ctrl-C stops now") == 1)

        let work = Task<Void, Error> { try await Task.sleep(for: .seconds(3_600)) }
        #expect(isStop(await controller.serve(drain: drain, holdsStateLock: false, work: work)))
        #expect(await drain.events == ["begin stop"])
        #expect(lines.count("drain to stop: started by") == 1)
        #expect(lines.count("drain to stop: SIGINT;") == 0)
        work.cancel()
    }
}
