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

    init(running: String = ReloadSamples.first) async throws {
        file = FakeConfigFile(running)
        lines = try LogLines()
        controller = ReloadController(
            running: ReloadSamples.snapshot(running),
            read: file.read,
            checker: checker,
            launchPath: "/usr/local/bin/sand",
            clock: manual.clock,
            sleep: { _ in },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false)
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

private func restartTarget(_ outcome: ReloadController.Outcome?) -> ReloadTarget? {
    if case .restart(let target) = outcome {
        return target
    }
    return nil
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct ReloadControllerTests {
    @Test func aSIGHUPWithNoChangeDrainsAndLogsTheChangeLine() async throws {
        let f = try await ControllerFixture()
        _ = await f.hangup()

        #expect(await f.drainEvents == ["begin"])
        #expect(await f.controller.isDraining)
        #expect(f.lines.count("SIGHUP: reloading \(ReloadSamples.path) (sha256 \(ReloadSamples.snapshot(ReloadSamples.first).shortSHA))") == 1)
        #expect(f.lines.count("config change in \(ReloadSamples.path)") == 1)
        #expect(f.lines.count("no change to runner types, runners entries, servers or defaults") == 1)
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
        f.checker.answer(ReloadSamples.second, .invalid(.content, ["[error] runners[0]: bad"]))
        _ = await f.hangup()
        _ = await f.hangup()

        #expect(await f.drainEvents.isEmpty)
        #expect(f.lines.count("not applied: [error] runners[0]: bad") == 2)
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
        #expect(target?.config.runners.first?.stopAfter == 3)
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
        for _ in 0..<2_000 where await f.drain.events.isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await f.drain.events == ["begin"])

        ticks.fire()
        guard case .restart = await serving.value else {
            Issue.record("expected a restart")
            return
        }
        work.cancel()
    }
}
