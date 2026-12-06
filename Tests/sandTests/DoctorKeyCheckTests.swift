import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct DoctorKeyCheckTests {
    private final class Lines: @unchecked Sendable {
        var all: [String] = []
    }

    private func check(_ runners: [Config.RunnerConfig], validationIssues: [ConfigValidationIssue] = []) async throws -> (issues: [ConfigValidationIssue], progress: [String]) {
        let lines = Lines()
        let checked = try await Doctor.parse([]).checkAppKeys(Config(runners: runners), validationIssues: validationIssues) { lines.all.append($0) }
        return (checked.issues, lines.all)
    }

    @Test func keyThatLoadsAddsNoIssueAndShowsTheResolvedProgram() async throws {
        let pem = try writeTempFile(contents: try generateRSAKey().pem, suffix: ".pem")
        let command = ["cat", pem.path]
        let result = try await check([githubRunner(name: "mac-1", privateKeyCommand: command), githubRunner(name: "mac-2", privateKeyCommand: command)])
        #expect(result.issues.isEmpty)
        #expect(result.progress == ["- GitHub App key for mac-1, mac-2 from privateKeyCommand (\(try PrivateKeyCommand.resolve("cat")))"])
    }

    @Test func keyFileIsCheckedToo() async throws {
        let pem = try writeTempFile(contents: try generateRSAKey().pem, suffix: ".pem")
        let result = try await check([githubRunner(name: "mac-1", privateKeyPath: pem.path)])
        #expect(result.issues.isEmpty)
        #expect(result.progress == ["- GitHub App key for mac-1 from privateKeyPath (\(pem.path))"])
    }

    @Test(arguments: [
        (["/bin/sh", "-c", "echo sentinel-err >&2; exit 44"], "/bin/sh exited with status 44 (it wrote 13 bytes to standard error, not shown)"),
        (["sand-no-such-program-4b1d"], "program not found: sand-no-such-program-4b1d (searched PATH \(ProcessInfo.processInfo.environment["PATH"] ?? ""))"),
        (["/usr/bin/true"], "/usr/bin/true printed nothing on standard output"),
        (["/bin/echo", "sentinel-out"], "the output of /bin/echo is not an RSA private key: no PEM BEGIN line found")
    ])
    func failureGivesTheSameLineAsRun(command: [String], detail: String) async throws {
        let result = try await check([githubRunner(name: "mac-1", privateKeyCommand: command), githubRunner(name: "mac-2", privateKeyCommand: command)])
        let line = "runner mac-1: provisioner.config.privateKeyCommand: \(detail) (also used by mac-2)"
        #expect(result.issues == [.init(severity: .error, message: line)])
        #expect(!line.contains("sentinel"))
    }

    @Test func runnerWithAValidationErrorIsNotChecked() async throws {
        let counter = try writeTempFile(contents: "", suffix: ".count")
        let command = ["/bin/sh", "-c", "echo run >> \"$1\"", "sh", counter.path]
        let issues = [ConfigValidationIssue(severity: .error, message: "runner mac-1: provisioner.config.appId must be greater than 0.")]
        let result = try await check([githubRunner(name: "mac-1", privateKeyCommand: command)], validationIssues: issues)
        #expect(result.issues.isEmpty)
        #expect(result.progress.isEmpty)
        #expect(try String(contentsOf: counter, encoding: .utf8).isEmpty)
    }

    @Test func theKeysThatLoadAreKeptForTheJobCheck() async throws {
        let pem = try writeTempFile(contents: testKeyPEM, suffix: ".pem")
        let good = githubRunner(name: "mac-1", privateKeyCommand: ["/bin/cat", pem.path])
        let bad = githubRunner(name: "mac-2", privateKeyCommand: ["/usr/bin/false"])
        let checked = try await Doctor.parse([]).checkAppKeys(Config(runners: [good, bad]), validationIssues: []) { _ in }
        let github = try #require(good.provisioner.github)
        #expect(checked.issues.map(\.message) == ["runner mac-2: provisioner.config.privateKeyCommand: /usr/bin/false exited with status 1 (it wrote nothing to standard error)"])
        #expect(checked.keys.holder(for: github) != nil)
        #expect(checked.keys.holder(for: try #require(bad.provisioner.github)) == nil)
        #expect(try DoctorJobs.appAuth(.runner(github), keys: checked.keys).app == .appId(1))
    }

    private func serverConfig(_ servers: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - { name: macos-27, vm: { source: { type: local, name: golden } } }
            github:

            """ + servers).path)
    }

    @Test func aServerKeyIsCheckedLikeARunnersEntrysKey() async throws {
        let pem = try writeTempFile(contents: testKeyPEM, suffix: ".pem")
        let config = try serverConfig("""
              - { name: work, appId: 1, privateKeyCommand: [cat, \(pem.path)], organizations: [acme] }
              - { name: other, serverUrl: https://example.ghe.com, appId: 2, privateKeyCommand: [/bin/sh, -c, "echo sentinel-err >&2; exit 5"], organizations: [acme] }
            """)
        let lines = Lines()
        let checked = try await Doctor.parse([]).checkAppKeys(config, validationIssues: []) { lines.all.append($0) }
        #expect(lines.all == [
            "- GitHub App key for github work from privateKeyCommand (\(try PrivateKeyCommand.resolve("cat")))",
            "- GitHub App key for github other from privateKeyCommand (/bin/sh)",
        ])
        #expect(checked.issues == [.init(severity: .error, message: "github other: privateKeyCommand: /bin/sh exited with status 5 (it wrote 13 bytes to standard error, not shown)")])
        #expect(try DoctorJobs.appAuth(.server(config.github[0]), keys: checked.keys).app == .appId(1))
    }

    @Test func aServerWithAValidationErrorIsNotChecked() async throws {
        let counter = try writeTempFile(contents: "", suffix: ".count")
        let config = try serverConfig("  - { name: work, appId: 1, privateKeyCommand: [/bin/sh, -c, 'echo run >> \"$1\"', sh, \(counter.path)], organizations: [acme] }\n")
        let issues = [ConfigValidationIssue(severity: .error, message: "github work: runnerGroup must not be empty when set.")]
        let lines = Lines()
        let checked = try await Doctor.parse([]).checkAppKeys(config, validationIssues: issues) { lines.all.append($0) }
        #expect(checked.issues.isEmpty)
        #expect(lines.all.isEmpty)
        #expect(try String(contentsOf: counter, encoding: .utf8).isEmpty)
    }

    @Test func checkConfigRunsTheKeyCheck() async throws {
        // The memory check reads this Mac's images and memory, which this test leaves alone.
        let yaml = """
        host: { memory: unlimited }
        runners:
          - name: mac-1
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
            provisioner:
              type: github
              config:
                appId: 1
                organization: acme
                runnerName: mac-1
                privateKeyCommand: [/usr/bin/true]
        """
        let path = try writeTempFile(contents: yaml, suffix: ".yml").path
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let issues = try await Doctor.parse(["--config", path]).checkConfig(.given(path))
        #expect(issues == [.runnersSection, .init(severity: .error, message: "runner mac-1: provisioner.config.privateKeyCommand: /usr/bin/true printed nothing on standard output")])
    }
}
