import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct BusyWaitTests {
    private static let busy = "Runner r-0a1b2 is currently running a job and cannot be deleted."
    private static let keeping = "keeping VM vm while GitHub says runner r-0a1b2 is busy: \(busy)"
    private static let still = "still waiting for runner r-0a1b2 in VM vm"

    private func lines(_ lines: LogLines, _ level: String, _ text: String) -> Int {
        lines.lines.filter { $0.contains("[\(level)]") && $0.contains(text) }.count
    }

    @Test func oneLineWhenTheWaitStartsAndTheSameAnswerAgainOnlyAtDebug() throws {
        let log = try LogLines()
        let logger = Logger(label: "host.vm", minimumLevel: .debug, sink: log.sink)
        let manual = ManualDemandClock()
        var wait = BusyWait(runner: "r-0a1b2", vm: "vm")

        for _ in 0..<5 {
            wait.answered(.busy(Self.busy), at: manual.clock.instant(), logger: logger)
            manual.advance(by: .seconds(30))
        }

        #expect(lines(log, "info", Self.keeping) == 1)
        #expect(lines(log, "debug", Self.keeping) == 4)
    }

    @Test func everyTenMinutesALineThenFromSixHoursAWarningEveryHour() throws {
        let log = try LogLines()
        let logger = Logger(label: "host.vm", minimumLevel: .debug, sink: log.sink)
        let manual = ManualDemandClock()
        var wait = BusyWait(runner: "r-0a1b2", vm: "vm")
        wait.answered(.busy(Self.busy), at: manual.clock.instant(), logger: logger)

        manual.advance(by: .seconds(599))
        wait.remind(at: manual.clock.instant(), logger: logger)
        #expect(lines(log, "info", Self.still) == 0)
        manual.advance(by: .seconds(1))
        wait.remind(at: manual.clock.instant(), logger: logger)
        #expect(lines(log, "info", "\(Self.still) (10m); GitHub last said it is busy: \(Self.busy)") == 1)

        while manual.clock.instant() - manual.base < .seconds(6 * 3_600 - 30) {
            manual.advance(by: .seconds(30))
            wait.answered(.busy(Self.busy), at: manual.clock.instant(), logger: logger)
            wait.remind(at: manual.clock.instant(), logger: logger)
        }
        #expect(lines(log, "info", Self.still) == 35)
        #expect(lines(log, "warning", Self.still) == 0)

        manual.advance(by: .seconds(30))
        wait.remind(at: manual.clock.instant(), logger: logger)
        let warning = "\(Self.still) (6h); GitHub last said it is busy: \(Self.busy); this is expected when the job's workflow sets timeout-minutes above 6 hours, and if the job is stuck, tart delete vm ends the wait"
        #expect(lines(log, "warning", warning) == 1)

        for _ in 0..<119 {
            manual.advance(by: .seconds(30))
            wait.remind(at: manual.clock.instant(), logger: logger)
        }
        #expect(lines(log, "warning", Self.still) == 1)
        #expect(lines(log, "info", Self.still) == 40)
        #expect(lines(log, "info", "\(Self.still) (6h 50m)") == 1)
        manual.advance(by: .seconds(30))
        wait.remind(at: manual.clock.instant(), logger: logger)
        #expect(lines(log, "warning", "\(Self.still) (7h)") == 1)
        #expect(lines(log, "info", Self.still) == 40)
        #expect(lines(log, "info", Self.keeping) == 1)
    }

    @Test func fromSixHoursGitHubThatCannotBeAskedWarnsWithoutTheTimeoutAdvice() throws {
        let log = try LogLines()
        let logger = Logger(label: "host.vm", minimumLevel: .debug, sink: log.sink)
        let manual = ManualDemandClock()
        var wait = BusyWait(runner: "r-0a1b2", vm: "vm")
        wait.answered(.retry("no answer from api.github.com"), at: manual.clock.instant(), logger: logger)

        manual.advance(by: .seconds(6 * 3_600))
        wait.remind(at: manual.clock.instant(), logger: logger)

        #expect(lines(log, "warning", "\(Self.still) (6h); GitHub could not be asked: no answer from api.github.com; if the job is done or stuck, tart delete vm ends the wait") == 1)
        #expect(lines(log, "warning", "timeout-minutes") == 0)
    }

    @Test func gitHubThatCannotBeAskedIsToldOnceAndNamedInTheTenMinuteLine() throws {
        let log = try LogLines()
        let logger = Logger(label: "host.vm", minimumLevel: .debug, sink: log.sink)
        let manual = ManualDemandClock()
        var wait = BusyWait(runner: "r-0a1b2", vm: "vm")
        let unreachable = "keeping VM vm while GitHub cannot be asked about runner r-0a1b2: no answer from api.github.com"

        wait.answered(.busy(Self.busy), at: manual.clock.instant(), logger: logger)
        manual.advance(by: .seconds(30))
        wait.answered(.retry("no answer from api.github.com"), at: manual.clock.instant(), logger: logger)
        manual.advance(by: .seconds(30))
        wait.answered(.retry("no answer from api.github.com"), at: manual.clock.instant(), logger: logger)
        manual.advance(by: .seconds(540))
        wait.remind(at: manual.clock.instant(), logger: logger)

        #expect(lines(log, "info", unreachable) == 1)
        #expect(lines(log, "debug", unreachable) == 1)
        #expect(lines(log, "info", "\(Self.still) (10m); GitHub could not be asked: no answer from api.github.com") == 1)
    }

    @Test func aWaitThatNeverStartedSaysNothing() throws {
        let log = try LogLines()
        let logger = Logger(label: "host.vm", minimumLevel: .debug, sink: log.sink)
        let manual = ManualDemandClock()
        var wait = BusyWait(runner: "r-0a1b2", vm: "vm")

        wait.answered(.gone, at: manual.clock.instant(), logger: logger)
        manual.advance(by: .seconds(7 * 3_600))
        wait.remind(at: manual.clock.instant(), logger: logger)

        #expect(log.lines.isEmpty)
    }

    @Test func anOnDemandRunnerKeptAfterItsSessionEndedUsesTheSameLines() async throws {
        let log = try LogLines()
        let f = try await OnDemandFixture(logSink: log.sink)
        try await f.startListening()
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.registrations.onDelete(.busy(Self.busy))

        f.listener.end(exitCode: 255)
        try await f.waitForPhase("kept")
        for _ in 0..<120 {
            f.manual.advance(by: .seconds(5))
            await f.tracker.tick()
        }

        let name = try #require(f.registrations.registeredNames.first)
        #expect(f.log.count("DELETE") > 10)
        #expect(log.count("keeping VM macos-27-od1 while GitHub says runner \(name) is busy: \(Self.busy)") == 1)
        #expect(log.count("of macos-27-od1 is busy") == 0)
        #expect(log.count("still waiting for runner \(name) in VM macos-27-od1 (10m); GitHub last said it is busy") == 1)
    }
}
