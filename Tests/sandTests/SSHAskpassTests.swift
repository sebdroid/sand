import Foundation
import Testing
@testable import sand

private final class RecordingProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.withLock { _calls } }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], wait: wait)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:])
    }

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        lock.withLock { _calls.append(Call(executable: executable, arguments: arguments, environment: environment)) }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle {
        lock.withLock { _calls.append(Call(executable: executable, arguments: arguments, environment: environment)) }
        return ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

private final class RejectedLoginRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _released = false

    func release() {
        lock.withLock { _released = true }
    }

    private var released: Bool { lock.withLock { _released } }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        if executable == "ssh" {
            throw ProcessRunnerError.failed(
                exitCode: 255,
                stdout: "",
                stderr: "admin@10.0.0.5: Permission denied (password).\n",
                command: [executable] + arguments
            )
        }
        switch arguments.first {
        case "list":
            return ProcessResult(stdout: #"[{"Name":"slot","Running":true}]"#, stderr: "", exitCode: 0)
        case "ip":
            return ProcessResult(stdout: "10.0.0.5\n", stderr: "", exitCode: 0)
        default:
            return ProcessResult(stdout: "", stderr: "", exitCode: 0)
        }
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(
            waitAsync: { [self] in
                while !released {
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                return ProcessResult(stdout: "", stderr: "", exitCode: 0)
            },
            terminate: { [self] in release() }
        )
    }
}

struct SSHAskpassTests {
    private let helperPath = "/opt/homebrew/bin/sand"
    private let expectedEnvironment = [
        "SSH_ASKPASS": "/opt/homebrew/bin/sand",
        "SSH_ASKPASS_REQUIRE": "force",
        "SAND_ASKPASS_PASSWORD": "pw"
    ]

    private func makeClient(_ runner: ProcessRunning, askpassPath: String?) -> SSHClient {
        SSHClient(
            processRunner: runner,
            host: "10.0.0.1",
            config: .init(user: "admin", password: "pw", port: 2222),
            askpassPath: askpassPath
        )
    }

    @Test func execRunsSSHWithPasswordOnlyInEnvironment() async throws {
        let runner = RecordingProcessRunner()
        _ = try await makeClient(runner, askpassPath: helperPath).exec(command: "echo hi")
        let call = try #require(runner.calls.first)
        #expect(call.executable == "ssh")
        #expect(call.environment == expectedEnvironment)
        #expect(!call.arguments.contains { $0.contains("pw") })
        #expect(call.arguments.suffix(4) == ["-p", "2222", "admin@10.0.0.1", "/bin/bash -lc 'echo hi'"])
    }

    @Test func startRunsSSHWithPasswordOnlyInEnvironment() async throws {
        let runner = RecordingProcessRunner()
        _ = try makeClient(runner, askpassPath: helperPath).start(command: "sleep 1")
        let call = try #require(runner.calls.first)
        #expect(call.executable == "ssh")
        #expect(call.environment == expectedEnvironment)
        #expect(!call.arguments.contains { $0.contains("pw") })
    }

    @Test func copyRunsSCPWithPasswordOnlyInEnvironment() async throws {
        let runner = RecordingProcessRunner()
        _ = try await makeClient(runner, askpassPath: helperPath).copy(localPath: "/tmp/runner.tgz", remotePath: "/tmp/r.tgz")
        let call = try #require(runner.calls.first)
        #expect(call.executable == "scp")
        #expect(call.environment == expectedEnvironment)
        #expect(call.arguments == SSHClient.connectionOptions + ["-P", "2222", "/tmp/runner.tgz", "admin@10.0.0.1:/tmp/r.tgz"])
    }

    @Test func connectionOptionsAllowOnePasswordPrompt() throws {
        let options = SSHClient.connectionOptions
        let index = try #require(options.firstIndex(of: "NumberOfPasswordPrompts=1"))
        #expect(options[index - 1] == "-o")
    }

    @Test func missingHelperPathFailsWithoutRunningSSH() async {
        let runner = RecordingProcessRunner()
        await #expect(throws: SSHClientError.askpassHelperUnavailable) {
            _ = try await makeClient(runner, askpassPath: nil).exec(command: "true")
        }
        #expect(runner.calls.isEmpty)
    }

    @Test func defaultHelperPathIsAbsolute() throws {
        let path = try #require(SSHAskpass.helperPath)
        #expect(path.hasPrefix("/"))
    }

    @Test func helperModeIsOffWithoutPasswordVariable() {
        #expect(SSHAskpass.reply(environment: [:], arguments: ["admin@10.0.0.1's password: "]) == nil)
        #expect(SSHAskpass.reply(environment: ["HOME": "/Users/x"], arguments: ["run"]) == nil)
    }

    @Test func helperAnswersPasswordPrompt() {
        let reply = SSHAskpass.reply(
            environment: ["SAND_ASKPASS_PASSWORD": "pw"],
            arguments: ["admin@10.0.0.1's password: "]
        )
        #expect(reply == .password("pw"))
    }

    @Test(arguments: [
        ["The authenticity of host '10.0.0.1' can't be established.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "],
        ["Confirm user presence for key ED25519-SK"],
        [],
        ["run", "--config", "password.yml"]
    ])
    func helperDeclinesOtherPrompts(arguments: [String]) {
        let reply = SSHAskpass.reply(environment: ["SAND_ASKPASS_PASSWORD": "pw"], arguments: arguments)
        #expect(reply == .decline)
    }

    @Test func helperPrintsPasswordAndSucceeds() throws {
        let pipe = Pipe()
        let status = SSHAskpass.respond(.password("p w'\"$x"), to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        #expect(status == 0)
        #expect(String(data: output, encoding: .utf8) == "p w'\"$x\n")
    }

    @Test func helperDeclinePrintsNothingAndFails() throws {
        let pipe = Pipe()
        let status = SSHAskpass.respond(.decline, to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        #expect(status != 0)
        #expect(pipe.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    @Test(arguments: ["ssh", "scp"])
    func retriesConnectionFailures(program: String) {
        let error = ProcessRunnerError.failed(
            exitCode: 255,
            stdout: "",
            stderr: "ssh: connect to host 10.0.0.1 port 22: Connection refused\n",
            command: [program, "admin@10.0.0.1"]
        )
        #expect(Runner.shouldRetrySSH(error))
        #expect(!Runner.isSSHLoginRejected(error))
    }

    @Test(arguments: ["ssh", "scp"])
    func doesNotRetryRejectedLogin(program: String) {
        let error = ProcessRunnerError.failed(
            exitCode: 255,
            stdout: "",
            stderr: "admin@10.0.0.1: Permission denied (password).\n",
            command: [program, "admin@10.0.0.1"]
        )
        #expect(!Runner.shouldRetrySSH(error))
        #expect(Runner.isSSHLoginRejected(error))
    }

    @Test func doesNotRetryOtherFailures() {
        let remoteFailure = ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "", command: ["ssh"])
        let tartFailure = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "boom", command: ["tart", "ip"])
        #expect(!Runner.shouldRetrySSH(remoteFailure))
        #expect(!Runner.shouldRetrySSH(tartFailure))
        #expect(!Runner.shouldRetrySSH(SSHClientError.askpassHelperUnavailable))
    }

    @Test func waitForSSHWarnsWhenLoginIsRejected() async throws {
        let logPath = FileManager.default.temporaryDirectory.appendingPathComponent("sand-askpass-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: logPath) }
        let sink = try LogFileSink(path: logPath)
        let fake = RejectedLoginRunner()
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: fake, logger: logger)
        let vm = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], cache: nil, run: .default, diskSizeGb: nil, ssh: .standard)
        let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil)
        let runner = Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(), config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .warning, logSink: sink
        )
        let task = Task { try await runner.run() }
        var log = ""
        for _ in 0..<200 where !log.contains("SSH login rejected") {
            try await Task.sleep(nanoseconds: 50_000_000)
            log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        }
        task.cancel()
        fake.release()
        _ = try? await task.value
        #expect(log.contains("SSH login rejected for admin@10.0.0.5, check vm.ssh.user and vm.ssh.password"))
    }
}
