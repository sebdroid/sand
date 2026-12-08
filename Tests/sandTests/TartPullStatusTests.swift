import Foundation
import Synchronization
import Testing
@testable import sand

/// Answers `tart pull` with the lines given, then holds it until the test ends it.
private final class HeldPull: ProcessRunning {
    private let printed: [String]
    private let state = Mutex<(started: Bool, end: Result<Void, Error>?, waiter: CheckedContinuation<Void, Error>?)>((false, nil, nil))

    init(printing printed: [String]) {
        self.printed = printed
    }

    var started: Bool {
        state.withLock { $0.started }
    }

    func end(_ result: Result<Void, Error> = .success(())) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Error>? in
            state.end = result
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        waiter?.resume(with: result)
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func run(executable: String, arguments: [String], lines: OutputLines, wait: Bool) async throws -> ProcessResult? {
        for line in printed {
            lines.onLine(line)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let ended = state.withLock { state -> Result<Void, Error>? in
                state.started = true
                if state.end == nil {
                    state.waiter = continuation
                }
                return state.end
            }
            if let ended {
                continuation.resume(with: ended)
            }
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        throw ProcessRunnerError.invalidCommand
    }
}

private struct PullFailure: Error {}

private let image = "ghcr.io/acme/mac:latest"

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct TartPullStatusTests {
    private func heldTart(_ runner: HeldPull, log: CapturedLog, manual: ManualDemandClock, gate: SleepGate) -> Tart {
        var tart = Tart(processRunner: runner, logger: log.logger("tart.mac"))
        tart.clock = manual.clock
        tart.sleep = { try await gate.sleep($0) }
        return tart
    }

    private func messages(_ log: CapturedLog) -> [String] {
        log.lines(.info).map { String($0.drop { $0 != " " }) }
    }

    @Test func aLongPullSaysEvery30SecondsThatItIsStillGoingWithTartsLastLine() async throws {
        let log = try CapturedLog()
        let manual = ManualDemandClock()
        let gate = SleepGate(manual: manual)
        let runner = HeldPull(printing: ["Fetching manifest", "\r 12%\r 13% \r", "   "])
        let tart = heldTart(runner, log: log, manual: manual, gate: gate)
        let pull = Task { try await tart.pull(source: image) }

        try await waitUntil("the pull and the first wait") { runner.started && gate.waiting == 1 }
        #expect(gate.durations == [Tart.pullStatusEvery])
        #expect(messages(log) == [" [info] tart.mac pull \(image) started"])
        gate.release()
        try await waitUntil("the second wait") { gate.durations.count == 2 && gate.waiting == 1 }
        gate.release()
        try await waitUntil("the third wait") { gate.durations.count == 3 && gate.waiting == 1 }
        runner.end()
        try await pull.value
        try await waitUntil("the waits to end") { gate.waiting == 0 }

        #expect(messages(log) == [
            " [info] tart.mac pull \(image) started",
            " [info] tart.mac pull \(image): 30s so far; tart: 13%",
            " [info] tart.mac pull \(image): 1m so far; tart: 13%",
            " [info] tart.mac pull \(image) done in 1m",
        ])
    }

    @Test func aPullThatEndsWithin30SecondsSaysNothingWhileItRuns() async throws {
        let log = try CapturedLog()
        let manual = ManualDemandClock()
        let gate = SleepGate(manual: manual)
        let runner = HeldPull(printing: ["Fetching manifest"])
        let tart = heldTart(runner, log: log, manual: manual, gate: gate)
        let pull = Task { try await tart.pull(source: image) }

        try await waitUntil("the pull and the first wait") { runner.started && gate.waiting == 1 }
        manual.advance(by: .seconds(12))
        runner.end()
        try await pull.value
        try await waitUntil("the wait to end") { gate.waiting == 0 }

        #expect(gate.durations == [Tart.pullStatusEvery])
        #expect(messages(log) == [
            " [info] tart.mac pull \(image) started",
            " [info] tart.mac pull \(image) done in 12s",
        ])
    }

    @Test func aPullThatFailsStopsTheLinesAndStillThrows() async throws {
        let log = try CapturedLog()
        let manual = ManualDemandClock()
        let gate = SleepGate(manual: manual)
        let runner = HeldPull(printing: [])
        let tart = heldTart(runner, log: log, manual: manual, gate: gate)
        let pull = Task { try await tart.pull(source: image) }

        try await waitUntil("the pull and the first wait") { runner.started && gate.waiting == 1 }
        gate.release()
        try await waitUntil("the second wait") { gate.durations.count == 2 && gate.waiting == 1 }
        runner.end(.failure(PullFailure()))
        await #expect(throws: PullFailure.self) { try await pull.value }
        try await waitUntil("the wait to end") { gate.waiting == 0 }

        #expect(gate.durations.count == 2)
        #expect(messages(log) == [
            " [info] tart.mac pull \(image) started",
            " [info] tart.mac pull \(image): 30s so far",
            " [info] tart.mac pull \(image) stopped after 30s",
        ])
    }
}
