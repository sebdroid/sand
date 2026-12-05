import Foundation
import Testing
@testable import sand

/// Answers `tart exec` from a list of results, one per call, the last one repeating, and records each call with its
/// standard input.
private final class ExecAnswers: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        let arguments: [String]
        let standardInput: StandardInput?
    }

    private let lock = NSLock()
    private var answers: [Result<ProcessResult, ProcessRunnerError>]
    private var recorded: [Call] = []

    init(_ answers: [Result<ProcessResult, ProcessRunnerError>]) {
        self.answers = answers
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        let answer = lock.withLock { () -> Result<ProcessResult, ProcessRunnerError> in
            recorded.append(Call(arguments: [executable] + arguments, standardInput: standardInput))
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
        return try answer.get()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { succeeded() }, terminate: {})
    }
}

private func tartFailure(_ code: Int32, _ stderr: String) -> Result<ProcessResult, ProcessRunnerError> {
    .failure(.failed(exitCode: code, stdout: "", stderr: stderr, command: ["tart"]))
}

private let noAgent = "Error: Failed to connect to the VM using its control socket: unavailable. Is the Tart Guest Agent running?"

@Suite(.removesTemporaryFolders)
struct TartExecTests {
    private func tart(_ runner: ProcessRunning) -> Tart {
        Tart(processRunner: runner, logger: Logger(label: "test", minimumLevel: .critical))
    }

    @Test func execWithoutInputPassesNoInteractiveFlag() async throws {
        let runner = ExecAnswers([.success(succeeded("out"))])
        let result = try await tart(runner).exec(name: "vm1", command: ["/bin/sh", "-c", "echo hi"])
        #expect(result.stdout == "out")
        #expect(runner.calls == [.init(arguments: ["tart", "exec", "vm1", "/bin/sh", "-c", "echo hi"], standardInput: nil)])
    }

    @Test func execWithInputPassesItOnStandardInputOnly() async throws {
        let runner = ExecAnswers([.success(succeeded())])
        let input = Data("secret-ish\n".utf8)
        _ = try await tart(runner).exec(name: "vm1", command: ["/bin/sh", "-c", "cat"], standardInput: .data(input))
        #expect(runner.calls == [.init(arguments: ["tart", "exec", "-i", "vm1", "/bin/sh", "-c", "cat"], standardInput: .data(input))])
    }

    @Test func agentThatAnswersAfterSomePollsIsAnswered() async throws {
        let runner = ExecAnswers([tartFailure(1, noAgent), tartFailure(1, noAgent), .success(succeeded())])
        let answer = try await tart(runner).waitForGuestAgent(name: "vm1", timeout: 600, interval: 0.001)
        #expect(answer == .answered)
        #expect(runner.calls.count == 3)
        #expect(runner.calls.allSatisfy { $0.arguments == ["tart", "exec", "vm1", "true"] && $0.standardInput == nil })
    }

    @Test func agentThatNeverAnswersIsSilentAfterTheTimeout() async throws {
        let runner = ExecAnswers([tartFailure(1, noAgent)])
        let started = ContinuousClock.now
        let answer = try await tart(runner).waitForGuestAgent(name: "vm1", timeout: 0.2, interval: 0.01)
        #expect(ContinuousClock.now - started >= .milliseconds(200))
        guard case .silent(let reason) = answer else {
            Issue.record("expected silent, got \(answer)")
            return
        }
        #expect(reason.contains("Failed to connect to the VM using its control socket"))
    }

    @Test func tartWithoutExecIsReportedAtOnce() async throws {
        let runner = ExecAnswers([tartFailure(64, "Error: Unexpected argument 'exec'\nUsage: tart <subcommand>")])
        let answer = try await tart(runner).waitForGuestAgent(name: "vm1", timeout: 0.3, interval: 0.001)
        #expect(answer == .noExecCommand("Error: Unexpected argument 'exec'"))
        #expect(runner.calls.count == 1)
    }

    @Test func cancellationEndsTheWait() async throws {
        let runner = ExecAnswers([tartFailure(1, noAgent)])
        let tart = tart(runner)
        let wait = Task { try await tart.waitForGuestAgent(name: "vm1", timeout: 600, interval: 0.01) }
        try await waitUntil("a few polls") { runner.calls.count >= 2 }
        wait.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await wait.value
        }
    }
}
