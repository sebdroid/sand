import Foundation
import Testing
@testable import sand

private final class OriginalMethodsRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _runCalls: [[String]] = []
    private var _startCalls: [[String]] = []
    var runCalls: [[String]] { lock.withLock { _runCalls } }
    var startCalls: [[String]] { lock.withLock { _startCalls } }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        lock.withLock { _runCalls.append([executable] + arguments) }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        lock.withLock { _startCalls.append([executable] + arguments) }
        return ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders)
struct ProcessRunnerEnvironmentTests {
    private let variable = "SAND_TEST_ENVIRONMENT_VALUE"

    private func printVariables(_ names: [String], environment: [String: String]) async throws -> String {
        let script = names.map { "printf '%s;' \"$\($0)\"" }.joined(separator: "; ")
        let runner: ProcessRunning = SystemProcessRunner()
        let result = try await runner.run(
            executable: "sh",
            arguments: ["-c", script],
            environment: environment,
            wait: true
        )
        return result?.stdout ?? ""
    }

    @Test func passesEnvironmentToChild() async throws {
        let output = try await printVariables([variable], environment: [variable: "secret"])
        #expect(output == "secret;")
    }

    @Test func keepsInheritedEnvironment() async throws {
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        let output = try await printVariables(["HOME", variable], environment: [variable: "secret"])
        #expect(output == "\(home);secret;")
    }

    @Test func environmentDoesNotReachLaterChildren() async throws {
        let runner = SystemProcessRunner()
        _ = try await runner.run(executable: "true", arguments: [], environment: [variable: "secret"], wait: true)
        let output = try await printVariables([variable], environment: [:])
        #expect(output == ";")
        #expect(ProcessInfo.processInfo.environment[variable] == nil)
    }

    @Test func emptyEnvironmentInheritsParent() async throws {
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        let output = try await printVariables(["HOME"], environment: [:])
        #expect(output == "\(home);")
    }

    @Test func failureCommandOmitsEnvironmentValues() async throws {
        let error = await #expect(throws: ProcessRunnerError.self) {
            _ = try await SystemProcessRunner().run(
                executable: "sh",
                arguments: ["-c", "exit 3"],
                environment: [variable: "secret"],
                wait: true
            )
        }
        guard case let .failed(exitCode, _, _, command)? = error else {
            Issue.record("expected a failed error")
            return
        }
        #expect(exitCode == 3)
        #expect(command == ["sh", "-c", "exit 3"])
    }

    @Test func runnerWithOnlyTheOriginalMethodsReceivesEnvironmentCalls() async throws {
        let fake = OriginalMethodsRunner()
        let runner: ProcessRunning = fake
        _ = try await runner.run(executable: "ssh", arguments: ["host"], environment: [variable: "secret"], wait: true)
        _ = try runner.start(executable: "scp", arguments: ["a", "b"], environment: [variable: "secret"])
        #expect(fake.runCalls == [["ssh", "host"]])
        #expect(fake.startCalls == [["scp", "a", "b"]])
    }
}
