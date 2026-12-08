import ArgumentParser
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct CLIExitCodeTests {
    private func scriptYAML(name: String = "slot", typeKeys: [String] = []) -> String {
        ConfigYAML.script("\"\(name)\"", typeKeys: typeKeys)
    }

    @Test func validateExitsOneWhenConfigHasValidationErrors() throws {
        let path = try writeTempFile(contents: scriptYAML(name: "")).path
        var command = try Validate.parse(["--config", path])
        #expect(throws: ExitCode(1)) { try command.run() }
    }

    @Test func validateReportsKeyPathForLoadErrors() throws {
        let yaml = ConfigYAML.script(vm: "{ source: { type: local, name: golden }, ssh: { port: abc } }")
        let path = try writeTempFile(contents: yaml).path
        var command = try Validate.parse(["--config", path])
        #expect(throws: CommandFailure(problems: ["\(path): runnerTypes[0].vm.ssh.port: expected an integer"], exitCode: 1)) {
            try command.run()
        }
    }

    @Test func validateExitsOneWhenConfigIsMissing() throws {
        let command = try Validate.parse(["--config", "/nonexistent/sand.yml"])
        #expect(throws: CommandFailure(problems: ["config file not found: /nonexistent/sand.yml"], exitCode: 1)) {
            try command.run()
        }
    }

    @Test func runtimeErrorsPrintOneLineAndExitOne() {
        let cases: [(Error, String)] = [
            (ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "boom\n", command: ["tart", "pull"]), "Error: tart exited with code 1: boom"),
            (ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "first\n  second\n\n", command: ["tart", "pull"]), "Error: tart exited with code 1: first; second"),
            (GitHubAppKeyError.notAKey(subject: "/k.pem", reason: "no PEM BEGIN line found"), "Error: /k.pem is not an RSA private key: no PEM BEGIN line found"),
            (Runner.RunnerError.cannotCreateDirectory(path: "/a/b", reason: "read-only file system"), "Error: cannot create directory /a/b: read-only file system"),
            (GitHubServiceError.httpError(status: 401, url: "https://api.github.com/x", body: #"{"message":"Bad credentials"}"#), "Error: GitHub API returned 401 for https://api.github.com/x: Bad credentials"),
            (GitHubServiceError.httpError(status: 502, url: "https://api.github.com/x", body: "<html>\n</html>"), "Error: GitHub API returned 502 for https://api.github.com/x"),
            (GitHubServiceError.invalidResponse(url: "https://api.github.com/x"), "Error: GitHub API returned an unexpected response for https://api.github.com/x"),
            (RunnerCacheError.downloadFailed(url: "https://x/y.tar.gz", reason: "HTTP 404"), "Error: runner download from https://x/y.tar.gz failed: HTTP 404"),
            (RunnerCacheError.storeFailed(path: "/c/r.tar.gz", reason: "input/output error"), "Error: cannot store the runner download at /c/r.tar.gz: input/output error"),
            (TartError.emptyIP, "Error: tart ip returned no IP address"),
            (GitHubRunnerVersionResolverError.httpStatus(403), "Error: looking up the latest runner release failed: HTTP 403"),
        ]
        for (error, message) in cases {
            #expect(Sand.fullMessage(for: error) == message)
            #expect(Sand.exitCode(for: error) == .failure)
        }
    }

    private func loadFailure(_ path: String) -> CommandFailure? {
        #expect(throws: CommandFailure.self) { try Config.loadForCommand(path: path) }
    }

    @Test func loadForCommandReportsAMissingFile() {
        #expect(loadFailure("/nonexistent/sand.yml") == CommandFailure(problems: ["config file not found: /nonexistent/sand.yml"]))
    }

    @Test func loadForCommandNamesTheFileThenTheKey() throws {
        let wrongType = try writeTempFile(contents: ConfigYAML.script(vm: "{ source: { type: local, name: golden }, ssh: { port: abc } }")).path
        #expect(loadFailure(wrongType)?.problems == ["\(wrongType): runnerTypes[0].vm.ssh.port: expected an integer"])
        let missingKey = try writeTempFile(contents: ConfigYAML.script(vm: "{ source: { name: golden } }")).path
        #expect(loadFailure(missingKey)?.problems == ["\(missingKey): runnerTypes[0].vm.source.type: required key is missing"])
        let notYAML = try writeTempFile(contents: "script: [\n").path
        #expect(loadFailure(notYAML)?.problems.first?.hasPrefix("\(notYAML): line 2, column 1: not valid YAML (") == true)
        let badValue = try writeTempFile(contents: ConfigYAML.script(vm: "{ source: { type: banana, name: golden } }")).path
        #expect(loadFailure(badValue)?.problems == ["\(badValue): runnerTypes[0].vm.source.type: expected oci or local, found banana"])
        let empty = try writeTempFile(contents: "").path
        #expect(loadFailure(empty)?.problems == ["\(empty): expected a mapping"])
    }

    @Test func loadForCommandNamesTheKeyInTheRunnerTypesAndGithubSections() throws {
        let types = try writeTempFile(contents: "runnerTypes:\n  name: mac\n").path
        #expect(loadFailure(types)?.problems == ["\(types): runnerTypes: expected a list"])
        let appId = try writeTempFile(contents: "github:\n  - { appId: abc, organizations: [acme] }\n").path
        #expect(loadFailure(appId)?.problems == ["\(appId): github[0].appId: expected an integer"])
        let registration = try writeTempFile(contents: "github:\n  - { appId: 1, organizations: [acme], registration: pat }\n").path
        #expect(loadFailure(registration)?.problems == ["\(registration): github[0].registration: expected jit or token, found pat"])
        let override = try writeTempFile(contents: "github:\n  - { appId: 1, organizations: [acme], overrides: [{ runnerType: mac, warm: many }] }\n").path
        #expect(loadFailure(override)?.problems == ["\(override): github[0].overrides[0].warm: expected an integer"])
        let entry = try writeTempFile(contents: ConfigYAML.githubWarm(lineKeys: ["registration: pat"])).path
        #expect(loadFailure(entry)?.problems == ["\(entry): github[0].overrides.box.registration: expected jit or token, found pat"])
        let listed = try writeTempFile(contents: "github:\n  - { appId: 1, organizations: [acme], overrides: { mac: [{ warm: 1 }, { warm: many }] } }\n").path
        #expect(loadFailure(listed)?.problems == ["\(listed): github[0].overrides.mac[1].warm: expected an integer"])
    }

    @Test func validateForCommandPutsThePathBeforeRunnerTypesErrors() throws {
        let path = try writeTempFile(contents: """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } } }
        github:
          - { appId: 1, privateKeyPath: /nonexistent/k.pem, organizations: [acme], offers: [mac, ubuntu] }
        """).path
        let failure = #expect(throws: CommandFailure.self) {
            try ConfigValidator().validateForCommand(try Config.loadForCommand(path: path), path: path)
        }
        #expect(failure?.exitCode == EX_CONFIG)
        #expect(failure?.problems.isEmpty == false)
        #expect(failure?.problems.allSatisfy { $0.hasPrefix("\(path): github ") } == true)
        #expect(failure?.problems.contains("\(path): github github.com: Private key not found at /nonexistent/k.pem.") == true)
    }

    @Test func aGithubEntryKeyThatIsADirectoryOrUnreadableIsAConfigError() throws {
        let directory = try TemporaryFolders.make("key")
        let unreadable = directory.appendingPathComponent("key.pem").path
        try Data("key".utf8).writeUnsynced(to: URL(fileURLWithPath: unreadable))
        #expect(chmod(unreadable, 0o200) == 0)
        for (key, problem) in [(directory.path, "Private key at \(directory.path) is a directory."), (unreadable, "Private key at \(unreadable) cannot be read.")] {
            let path = try writeTempFile(contents: """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden } } }
            github:
              - { appId: 1, privateKeyPath: \(key), organizations: [acme] }
            """).path
            let issues = ConfigValidator().validate(try Config.loadForCommand(path: path))
            #expect(issues.contains(ConfigValidationIssue(severity: .error, message: "github github.com: \(problem)")))
        }
    }

    @Test func loadForCommandReportsAFileItCannotRead() throws {
        let unreadable = try writeTempFile(contents: scriptYAML()).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable)
        #expect(loadFailure(unreadable)?.problems == ["cannot read \(unreadable): permission denied"])
        let directory = URL(fileURLWithPath: unreadable).deletingLastPathComponent().path
        #expect(loadFailure(directory)?.problems == ["cannot read \(directory): is a directory"])
        let notUTF8 = try writeTempFile(contents: "").path
        try Data([0x72, 0x3A, 0x20, 0xC3, 0x28, 0x0A]).writeUnsynced(to: URL(fileURLWithPath: notUTF8))
        #expect(loadFailure(notUTF8)?.problems == ["cannot read \(notUTF8): not UTF-8 text"])
    }

    @Test func validateForCommandReportsEachErrorWithThePath() throws {
        let path = try writeTempFile(contents: scriptYAML(name: "", typeKeys: ["preRun: \" \""])).path
        let config = try Config.loadForCommand(path: path)
        let failure = #expect(throws: CommandFailure.self) {
            try ConfigValidator().validateForCommand(config, path: path)
        }
        #expect(failure?.problems == [
            "\(path): runnerType box: preRun must not be empty when provided.",
            "\(path): script[0]: name must not be empty.",
        ])
        #expect(failure?.exitCode == EX_CONFIG)
    }

    @Test func validateForCommandAcceptsWarnings() throws {
        let path = try writeTempFile(contents: ConfigYAML.script(vm: "{ source: { type: local, name: golden }, mounts: [{ host: /tmp }] }")).path
        let warnings = try ConfigValidator().validateForCommand(try Config.loadForCommand(path: path), path: path)
        #expect(!warnings.isEmpty && warnings.allSatisfy { $0.severity == .warning })
    }

    @Test func logFileThatCannotBeOpenedNamesThePathAndReason() throws {
        let readOnly = try writeTempFile(contents: "").path
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: readOnly)
        let directory = URL(fileURLWithPath: readOnly).deletingLastPathComponent().path
        let cases = [
            (readOnly, "permission denied"),
            (directory, "is a directory"),
            (readOnly + "/sand.log", "\(readOnly) is not a directory"),
            (readOnly + "/deeper/sand.log", "\(readOnly) is not a directory"),
        ]
        for (path, reason) in cases {
            let error = #expect(throws: LogFileError.self) { try LogFileSink(path: path) }
            #expect(error?.localizedDescription == "cannot open log file \(path): \(reason)")
        }
    }

    @Test func logFileKeepsWhatIsAlreadyThere() throws {
        let path = try writeTempFile(contents: "earlier\n").path
        try LogFileSink(path: path).write(level: .info, label: "test", message: "later")
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.hasPrefix("earlier\n"))
        #expect(contents.hasSuffix("[info] test later\n"))
    }

    @Test func describeLoadErrorNamesTheFailingKey() throws {
        let yaml = ConfigYAML.script(vm: "{ source: { type: oci } }")
        let path = try writeTempFile(contents: yaml).path
        do {
            _ = try Config.load(path: path)
            Issue.record("expected load to fail")
        } catch {
            #expect(Config.describeLoadError(error).contains("runnerTypes[0].vm.source.image: OCI source requires image"))
        }
    }

    @Test func describeLoadErrorForMalformedYAMLIsNotGeneric() throws {
        let path = try writeTempFile(contents: "script: [").path
        do {
            _ = try Config.load(path: path)
            Issue.record("expected load to fail")
        } catch {
            let message = Config.describeLoadError(error)
            #expect(!message.isEmpty)
            #expect(!message.contains("The operation couldn"))
        }
    }

    private final class DestroyFake: ProcessRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var _lists = 0
        let deleteFails: Bool
        let listOutput: String
        var lists: Int { lock.withLock { _lists } }

        init(deleteFails: Bool, listOutput: String) {
            self.deleteFails = deleteFails
            self.listOutput = listOutput
        }

        func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
            switch arguments.first {
            case "list":
                lock.withLock { _lists += 1 }
                return ProcessResult(stdout: listOutput, stderr: "", exitCode: 0)
            case "delete" where deleteFails:
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "boom", command: ["tart"] + arguments)
            default:
                return ProcessResult(stdout: "", stderr: "", exitCode: 0)
            }
        }

        func start(executable: String, arguments: [String]) throws -> ProcessHandle {
            ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
        }
    }

    private func destroyer(_ fake: DestroyFake) -> VMDestroyer {
        let logger = Logger(label: "test", minimumLevel: .critical)
        return VMDestroyer(tart: Tart(processRunner: fake, logger: logger), logger: logger)
    }

    @Test func destroySucceedsWhenDeleteFailsButVMIsGone() async throws {
        let fake = DestroyFake(deleteFails: true, listOutput: "[]")
        try await destroyer(fake).destroy(name: "vm")
        #expect(fake.lists == 1)
    }

    @Test func destroyRethrowsWhenDeleteFailsAndVMRemains() async throws {
        let fake = DestroyFake(deleteFails: true, listOutput: #"[{"Name":"vm","Running":false}]"#)
        await #expect(throws: ProcessRunnerError.self) {
            try await destroyer(fake).destroy(name: "vm")
        }
    }

    @Test func destroyDoesNotListWhenDeleteSucceeds() async throws {
        let fake = DestroyFake(deleteFails: false, listOutput: #"[{"Name":"vm","Running":false}]"#)
        try await destroyer(fake).destroy(name: "vm")
        #expect(fake.lists == 0)
    }

    @Test func doctorFailsWhenExplicitConfigIsMissing() async throws {
        let doctor = try Doctor.parse(["--config", "/nonexistent/sand.yml"])
        #expect(doctor.config == "/nonexistent/sand.yml")
        let issues = await doctor.checkConfig(.given("/nonexistent/sand.yml"))
        #expect(issues == [ConfigValidationIssue(severity: .error, message: "config file not found: /nonexistent/sand.yml")])
    }

    @Test func doctorAcceptsShortConfigFlag() throws {
        let doctor = try Doctor.parse(["-c", "other.yml"])
        #expect(doctor.config == "other.yml")
    }

    @Test func doctorDefaultsToNoExplicitConfig() throws {
        let doctor = try Doctor.parse([])
        #expect(doctor.config == nil)
    }

    @Test func doctorAcceptsValidConfig() async throws {
        // The memory check reads this Mac's images and memory, which this test leaves alone.
        let path = try writeTempFile(contents: ConfigYAML.script() + "host: { memory: unlimited }\n").path
        let doctor = try Doctor.parse(["--config", path])
        #expect(await doctor.checkConfig(.given(path)) == [])
    }

    @Test func doctorGivesOnlyTheOneErrorForARunnersSection() async throws {
        let path = try writeTempFile(contents: SandExitCodeTests.runnersConfig).path
        let doctor = try Doctor.parse(["--config", path])
        #expect(await doctor.checkConfig(.given(path)) == [.init(severity: .error, message: "\(path): \(RunnersSectionRemoved.message)")])
    }

    @Test func doctorReportsKeyPathForLoadErrors() async throws {
        let path = try writeTempFile(contents: "script: [\n").path
        let doctor = try Doctor.parse(["--config", path])
        let issues = await doctor.checkConfig(.given(path))
        #expect(issues == [ConfigValidationIssue(severity: .error, message: loadFailure(path)?.problems.first ?? "")])
        #expect(issues.first?.message.hasPrefix("\(path): line 2, column 1: not valid YAML") == true)
    }
}

@Suite(.removesTemporaryFolders) struct SandExitCodeTests {
    // Runs in the exit test's child process, so it can change PATH and the environment freely.
    // The parent makes the folder's path, so its test removes it after the child has exited.
    static func prepareHost(in folder: String, config yaml: String?, tools: [String] = ["tart", "ssh", "scp"]) throws -> String {
        let dir = URL(fileURLWithPath: folder)
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in tools {
            let path = bin.appendingPathComponent(tool).path
            try Data("#!/bin/sh\nexit 1\n".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
            #expect(chmod(path, 0o755) == 0)
        }
        setenv("PATH", bin.path, 1)
        unsetenv("SAND_LOG_FILE")
        let path = dir.appendingPathComponent("sand.yml").path
        if let yaml {
            try yaml.replacingOccurrences(of: "@DIR@", with: dir.path).writeUnsynced(toFile: path, atomically: true)
        }
        return path
    }

    static let invalidConfig = ConfigYAML.script("\"\"")

    // A file with the section sand no longer reads, beside a valid newer part.
    static let runnersConfig = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """ + "\n" + ConfigYAML.script("other")

    static func stderr(_ result: ExitTest.Result?) -> String {
        result.map { String(decoding: $0.standardErrorContent, as: UTF8.self) } ?? ""
    }

    // destroy is left out: past validation it reads the real ~/.local/state/sand. DestroyTests covers its 78.
    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"]])
    func configThatFailsValidationExitsConfig(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: SandExitCodeTests.invalidConfig)
            await Sand.main(command + ["--config", path])
        }
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: /"))
        #expect(output.hasSuffix("/sand.yml: script[0]: name must not be empty.\n"))
        #expect(!output.contains("Usage:"))
    }

    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"], ["destroy"]])
    func aRunnersSectionExitsConfigWithTheOneLine(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: SandExitCodeTests.runnersConfig)
            await Sand.main(command + ["--config", path])
        }
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: /"))
        #expect(output.hasSuffix("/sand.yml: \(RunnersSectionRemoved.message)\n"))
        #expect(output.split(separator: "\n").count == 1)
    }

    @Test func validateExitsOneWithTheOneLineForARunnersSection() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardOutputContent, \.standardErrorContent]) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: SandExitCodeTests.runnersConfig, tools: [])
            await Sand.main(["validate", "--config", path])
        }
        #expect(result?.standardOutputContent.isEmpty == true)
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: /"))
        #expect(output.hasSuffix("/sand.yml: \(RunnersSectionRemoved.message)\n"))
        #expect(output.split(separator: "\n").count == 1)
    }

    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"], ["destroy"]])
    func missingConfigExitsConfig(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil)
            await Sand.main(command + ["--config", path])
        }
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: config file not found: /"))
        #expect(output.split(separator: "\n").count == 1)
    }

    @Test(arguments: [
        (["run"], ["tart"], "ssh, scp"),
        (["prepare"], [], "tart"),
        (["run", "--dry-run"], [], "tart"),
        (["destroy"], [], "tart"),
    ])
    func missingToolsExitConfig(_ command: [String], tools: [String], missing: String) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], tools = tools as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: SandExitCodeTests.invalidConfig, tools: tools)
            await Sand.main(command + ["--config", path])
        }
        #expect(Self.stderr(result) == "Error: required commands not found in PATH: \(missing)\n")
    }

    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"], ["destroy"]])
    func logFileThatCannotBeOpenedExitsConfig(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
            await Sand.main(command + ["--config", path, "--log-file", directory])
        }
        #expect(Self.stderr(result).hasSuffix(": is a directory\n"))
        #expect(Self.stderr(result).hasPrefix("Error: cannot open log file /"))
    }

    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"]])
    func anUnknownOnlyNameExitsUsage(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_USAGE), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: ConfigYAML.script())
            await Sand.main(command + ["--config", path, "--only", "nope"])
        }
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: --only: unknown runner type or script entry 'nope'; known: box, slot.\n"))
        #expect(output.contains("Usage:"))
    }

    @Test(arguments: [["run"], ["prepare"], ["run", "--dry-run"]])
    func aConfigThatServesNothingExitsConfig(_ command: [String]) async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [command = command as [String], host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: """
            runnerTypes:
              - { name: box, vm: { source: { type: local, name: golden } } }
            github:
              - { appId: 1, privateKeyPath: @DIR@/key.pem, organizations: [acme], offers: [] }
            """)
            let key = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("key.pem").path
            try Data("key".utf8).writeUnsynced(to: URL(fileURLWithPath: key))
            #expect(chmod(key, 0o600) == 0)
            await Sand.main(command + ["--config", path])
        }
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: /"))
        #expect(output.hasSuffix("/sand.yml: Nothing to serve: no github entry offers box. sand validate shows how the config resolves.\n"))
        #expect(!output.contains("Usage:"))
    }

    @Test func logFileFromTheEnvironmentThatCannotBeOpenedExitsConfig() async {
        let host = TemporaryFolders.path("host").path
        await #expect(processExitsWith: .exitCode(EX_CONFIG)) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            setenv("SAND_LOG_FILE", URL(fileURLWithPath: path).deletingLastPathComponent().path, 1)
            await Sand.main(["run", "--config", path])
        }
    }

    @Test func validateExitsOneWithOneErrorLineWhenConfigIsMissing() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardOutputContent, \.standardErrorContent]) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await Sand.main(["validate", "--config", path])
        }
        #expect(result?.standardOutputContent.isEmpty == true)
        let output = Self.stderr(result)
        #expect(output.hasPrefix("Error: config file not found: /"))
        #expect(output.split(separator: "\n").count == 1)
    }

    @Test func doctorExitsOneWithTheOneLineForARunnersSection() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: SandExitCodeTests.runnersConfig, tools: [])
            await Sand.main(["doctor", "--config", path])
        }
        let lines = Self.stderr(result).split(separator: "\n").filter { $0.contains(RunnersSectionRemoved.message) }
        #expect(lines.count == 1, "\(Self.stderr(result))")
        #expect(lines.first?.hasSuffix("/sand.yml: \(RunnersSectionRemoved.message)") == true)
        #expect(lines.first?.hasPrefix("- [error] /") == true)
    }

    @Test func doctorExitsOneWhenConfigIsMissing() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: nil, tools: [])
            await Sand.main(["doctor", "--config", path])
        }
        #expect(Self.stderr(result).contains("- [error] required commands not found in PATH: tart, ssh, scp\n"))
        #expect(Self.stderr(result).contains("- [error] config file not found: /"))
    }

    @Test func unreadableGitHubKeyExitsConfigBeforeItIsRead() async {
        let host = TemporaryFolders.path("host").path
        let result = await #expect(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardErrorContent]) { [host = host as String] in
            let path = try SandExitCodeTests.prepareHost(in: host, config: ConfigYAML.githubWarm(
                vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest } }",
                key: "privateKeyPath: @DIR@/key.pem"
            ))
            let key = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("key.pem").path
            try Data("key".utf8).writeUnsynced(to: URL(fileURLWithPath: key))
            #expect(chmod(key, 0o200) == 0)
            await Sand.main(["run", "--config", path])
        }
        #expect(Self.stderr(result).hasSuffix("/key.pem cannot be read.\n"))
    }
}
