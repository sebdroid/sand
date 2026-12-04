import ArgumentParser
import Foundation
import Testing
@testable import sand

struct CLIExitCodeTests {
    private func writeConfig(_ yaml: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("sand.yml").path
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func runnerYAML(name: String = "slot") -> String {
        """
        runners:
          - name: "\(name)"
            vm:
              source:
                type: local
                name: golden
            provisioner:
              type: script
              config:
                run: "true"
        """
    }

    @Test func validateExitsOneWhenConfigHasValidationErrors() throws {
        let path = try writeConfig(runnerYAML(name: ""))
        var command = try Validate.parse(["--config", path])
        #expect(throws: ExitCode(1)) { try command.run() }
    }

    @Test func validateReportsKeyPathForLoadErrors() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source:
                type: local
                name: golden
              ssh:
                port: abc
            provisioner:
              type: script
              config:
                run: "true"
        """
        let path = try writeConfig(yaml)
        var command = try Validate.parse(["--config", path])
        let error = #expect(throws: ValidationError.self) { try command.run() }
        #expect(String(describing: error!).contains("runners[0].vm.ssh.port"))
    }

    @Test func runtimeErrorsPrintOneLineAndExitOne() {
        let cases: [(Error, String)] = [
            (Runner.RunnerError.iterationFailed(.ipNotReady), "Error: run did not complete: ip not ready"),
            (ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "boom\n", command: ["tart", "pull"]), "Error: tart exited with code 1: boom"),
            (ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "first\n  second\n\n", command: ["tart", "pull"]), "Error: tart exited with code 1: first; second"),
            (GitHubAuthError.invalidPrivateKeyFile(path: "/k.pem", reason: "no PEM BEGIN line found"), "Error: invalid GitHub App private key /k.pem: no PEM BEGIN line found"),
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

    @Test func describeLoadErrorNamesTheFailingKey() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source:
                type: oci
            provisioner:
              type: script
              config:
                run: "true"
        """
        let path = try writeConfig(yaml)
        do {
            _ = try Config.load(path: path)
            Issue.record("expected load to fail")
        } catch {
            #expect(Config.describeLoadError(error).contains("runners[0].vm.source.image: OCI source requires image"))
        }
    }

    @Test func describeLoadErrorForMalformedYAMLIsNotGeneric() throws {
        let path = try writeConfig("runners: [")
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

    @Test func doctorWarnsWhenDefaultConfigIsMissing() throws {
        let doctor = try Doctor.parse([])
        let issues = doctor.checkConfig(at: "/nonexistent/sand.yml", explicit: false)
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .warning)
    }

    @Test func doctorFailsWhenExplicitConfigIsMissing() throws {
        let doctor = try Doctor.parse(["--config", "/nonexistent/sand.yml"])
        #expect(doctor.config == "/nonexistent/sand.yml")
        let issues = doctor.checkConfig(at: "/nonexistent/sand.yml", explicit: true)
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
    }

    @Test func doctorAcceptsShortConfigFlag() throws {
        let doctor = try Doctor.parse(["-c", "other.yml"])
        #expect(doctor.config == "other.yml")
    }

    @Test func doctorDefaultsToNoExplicitConfig() throws {
        let doctor = try Doctor.parse([])
        #expect(doctor.config == nil)
    }

    @Test func doctorAcceptsValidConfig() throws {
        let path = try writeConfig(runnerYAML())
        let doctor = try Doctor.parse(["--config", path])
        #expect(doctor.checkConfig(at: path, explicit: true).isEmpty)
    }

    @Test func doctorReportsKeyPathForLoadErrors() throws {
        let path = try writeConfig("runners: [")
        let doctor = try Doctor.parse(["--config", path])
        let issues = doctor.checkConfig(at: path, explicit: true)
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
        #expect(issues.first?.message.contains("The operation couldn") == false)
    }
}
