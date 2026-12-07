import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import sand

/// Reads that play in order, and the last one repeats.
private final class ScriptedReads: Sendable {
    private let reads = Mutex<[ConfigRead]>([])

    func play(_ yamls: String?...) {
        reads.withLock { $0 = yamls.map { $0.map { .present(ReloadSamples.snapshot($0)) } ?? .missing } }
    }

    var read: @Sendable (String) -> ConfigRead {
        { [self] _ in
            reads.withLock { all in
                all.count > 1 ? all.removeFirst() : all[0]
            }
        }
    }
}

private final class WatchFixture: Sendable {
    let reads = ScriptedReads()
    let checker = FakeChecker()
    let drain = FakeDrain()
    let lines: LogLines
    let controller: ReloadController

    init(watch: Bool = true, rejected: ReloadRejection? = nil) async throws {
        reads.play(ReloadSamples.first)
        lines = try LogLines()
        controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            watch: watch,
            read: reads.read,
            checker: checker,
            launchPath: "/usr/local/bin/sand",
            clock: ManualDemandClock().clock,
            sleep: { _ in },
            rejected: rejected,
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false)
        await drain.set(DrainStatus(warmJobs: 1))
    }

    func tick() async {
        _ = await controller.handle(.tick)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ConfigWatchTests {
    @Test func contentAStartAlreadyRejectedIsNotCheckedOrLoggedAgain() async throws {
        let rejected = ReloadRejection(snapshot: ReloadSamples.snapshot(ReloadSamples.second), kind: .content, problems: ["[error] bad"])
        let f = try await WatchFixture(rejected: rejected)
        f.reads.play(ReloadSamples.second)
        await f.tick()

        #expect(f.checker.checks.isEmpty)
        #expect(f.lines.count("not applied") == 0)
        #expect(await f.drain.events.isEmpty)
    }

    @Test func aValidChangeStartsOneDrainAndLogsTheChangeOnce() async throws {
        let f = try await WatchFixture()
        f.reads.play(ReloadSamples.second)
        await f.tick()
        await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.lines.count("config change in \(ReloadSamples.path)") == 1)
        #expect(f.lines.count("runners entries changed slot.") == 1)
        #expect(f.checker.checks.count == 1)
    }

    @Test func aChangeToOnlyACommentStillDrainsAndRestarts() async throws {
        let commented = "# reload\n" + ReloadSamples.first
        let f = try await WatchFixture()
        defer { f.lines.remove() }
        f.reads.play(commented)
        await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.lines.count("no change to runner types, runners entries, servers or defaults") == 1)
        await f.drain.set(DrainStatus())
        guard case .restart(let target) = await f.controller.handle(.tick) else {
            Issue.record("expected a restart")
            return
        }
        #expect(target.snapshot == ReloadSamples.snapshot(commented))
    }

    @Test func aChangeIsActedOnOnlyOnceTwoReadsAgree() async throws {
        let f = try await WatchFixture()
        f.reads.play(ReloadSamples.second, ReloadSamples.third)
        await f.tick()
        #expect(await f.drain.events.isEmpty)
        #expect(f.checker.checks.isEmpty)

        await f.tick()
        #expect(await f.drain.events == ["begin"])
        #expect(f.checker.checks == [ReloadSamples.snapshot(ReloadSamples.third).sha256])
    }

    @Test func anInvalidChangeIsLoggedOnceForItsContent() async throws {
        let f = try await WatchFixture()
        f.checker.answer(ReloadSamples.second, .invalid(.content, ["[error] runners[0]: bad"]))
        f.reads.play(ReloadSamples.second)
        await f.tick()
        await f.tick()
        f.reads.play(ReloadSamples.first)
        await f.tick()
        f.reads.play(ReloadSamples.second)
        await f.tick()

        #expect(await f.drain.events.isEmpty)
        #expect(f.checker.checks.count == 1)
        #expect(f.lines.count("not applied: [error] runners[0]: bad") == 1)
        #expect(f.lines.count("reload refused") == 0)
    }

    @Test func aChangeBackToTheRunningConfigCallsAFileDrainOff() async throws {
        let f = try await WatchFixture()
        f.reads.play(ReloadSamples.second)
        await f.tick()
        f.reads.play(ReloadSamples.first)
        await f.tick()

        #expect(await f.drain.events == ["begin", "callOff"])
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) is back to the running config") == 1)
    }

    @Test func afterASIGHUPAChangeBackNoLongerCallsTheDrainOff() async throws {
        let f = try await WatchFixture()
        f.reads.play(ReloadSamples.second)
        _ = await f.controller.handle(.hangup)
        f.reads.play(ReloadSamples.first)
        await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.lines.count("reload called off") == 0)
        await f.drain.set(DrainStatus())
        guard case .restart(let target) = await f.controller.handle(.tick) else {
            Issue.record("expected a restart")
            return
        }
        #expect(target.snapshot == ReloadSamples.snapshot(ReloadSamples.first))
    }

    @Test func aMissingFileIsNoChangeAndIsWarnedAboutOnceAfterTwoReads() async throws {
        let f = try await WatchFixture()
        f.reads.play(nil)
        await f.tick()
        #expect(f.lines.count("is missing") == 0)
        await f.tick()
        await f.tick()
        #expect(f.lines.count("config file \(ReloadSamples.path) is missing; keeping the running config") == 1)
        #expect(f.checker.checks.isEmpty)
        #expect(await f.drain.events.isEmpty)

        f.reads.play(ReloadSamples.first)
        await f.tick()
        #expect(f.checker.checks.isEmpty)
    }

    @Test func withoutTheWatchTheFileIsReadOnlyOnSIGHUP() async throws {
        let f = try await WatchFixture(watch: false)
        f.reads.play(ReloadSamples.second)
        await f.tick()
        #expect(await f.drain.events.isEmpty)
        #expect(f.checker.checks.isEmpty)
    }
}

@Suite(.removesTemporaryFolders) struct WatchConfigFlagTests {
    @Test func onlyRunTakesWatchConfigAndItIsOffByDefault() throws {
        #expect(try Run.parse([]).watchConfig == false)
        let run = try Run.parse(["--watch-config", "--dry-run"])
        #expect(run.watchConfig && run.dryRun)
        #expect(Run.helpMessage().contains("--watch-config"))
        for help in [Prepare.helpMessage(), Validate.helpMessage(), Doctor.helpMessage(), Destroy.helpMessage()] {
            #expect(!help.contains("--watch-config"))
        }
        #expect(throws: (any Error).self) { try Validate.parse(["--watch-config"]) }
    }
}
