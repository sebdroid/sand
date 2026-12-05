import Foundation
import Testing
@testable import sand

private final class VersionRunner: ProcessRunning, @unchecked Sendable {
    private let answer: Result<ProcessResult, ProcessRunnerError>
    private let lock = NSLock()
    private var seen: [[String]] = []

    init(_ answer: Result<ProcessResult, ProcessRunnerError>) {
        self.answer = answer
    }

    var calls: [[String]] {
        lock.withLock { seen }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        lock.withLock { seen.append([executable] + arguments) }
        return try answer.get()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { succeeded() }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders)
struct SSHVerifyDoctorTests {
    private func config(runners: [(String, String?)], types: [(String, String?)] = []) throws -> Config {
        var yaml = "runners:\n"
        for (name, verify) in runners {
            yaml += """
              - name: \(name)
                vm:
                  source: { type: local, name: golden }
                  ssh: { \(verify.map { "verify: \($0)" } ?? "user: admin") }
                provisioner: { type: script, config: { run: run.sh } }

            """
        }
        if !types.isEmpty {
            yaml += "runnerTypes:\n"
            for (name, verify) in types {
                yaml += """
                  - name: \(name)
                    vm:
                      source: { type: local, name: golden }
                      ssh: { \(verify.map { "verify: \($0)" } ?? "user: admin") }

                """
            }
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    @Test func aConfigWithVerifyOffEverywhereNeedsNoTartCheck() throws {
        let config = try config(runners: [("a", "off")], types: [("mac", "off")])
        #expect(!SSHVerifyCheck.needsTart(config))
        #expect(SSHVerifyCheck.issues(config: config, tartVersion: nil).isEmpty)
    }

    @Test(arguments: ["2.27.3", "2.42.0", "3.0", "2.28.0\n"])
    func aTartWithAWorkingExecPasses(version: String) throws {
        let config = try config(runners: [("a", "required"), ("b", nil)])
        #expect(SSHVerifyCheck.needsTart(config))
        #expect(SSHVerifyCheck.issues(config: config, tartVersion: version).isEmpty)
    }

    @Test func anOldTartIsAWarningWhenEveryEntryFallsBack() throws {
        let config = try config(runners: [("a", nil), ("b", "off")], types: [("mac", "auto")])
        #expect(SSHVerifyCheck.issues(config: config, tartVersion: "2.27.2") == [.init(
            severity: .warning,
            message: "vm.ssh.verify: auto (runner a, runnerType mac) runs its setup with tart exec, which needs Tart 2.27.3 or later, but Tart 2.27.2 is older; each of their VMs will fall back to password login without a host key check."
        )])
    }

    @Test func anOldTartIsAnErrorWhenAnEntryRequiresTheSetup() throws {
        let config = try config(runners: [("a", nil)], types: [("mac", "required")])
        #expect(SSHVerifyCheck.issues(config: config, tartVersion: "2.20.0") == [.init(
            severity: .error,
            message: "vm.ssh.verify: required (runnerType mac) runs its setup with tart exec, which needs Tart 2.27.3 or later, but Tart 2.20.0 is older; their VMs will not start."
        )])
    }

    @Test func aVersionSandCannotReadCountsAsTooOld() throws {
        let config = try config(runners: [("a", "required")])
        let unreadable = SSHVerifyCheck.issues(config: config, tartVersion: "dev-build")
        #expect(unreadable.map(\.severity) == [.error])
        #expect(unreadable.first?.message.contains("but tart --version printed 'dev-build', which sand cannot compare;") == true)
        let missing = SSHVerifyCheck.issues(config: config, tartVersion: nil)
        #expect(missing.first?.message.contains("but tart --version printed no version;") == true)
    }

    @Test func versionsCompareByEachNumber() {
        #expect(SSHVerifyCheck.isOlder([2, 27, 2], than: [2, 27, 3]))
        #expect(SSHVerifyCheck.isOlder([2, 9], than: [2, 27, 3]))
        #expect(!SSHVerifyCheck.isOlder([2, 27, 3], than: [2, 27, 3]))
        #expect(!SSHVerifyCheck.isOlder([2, 100], than: [2, 27, 3]))
        #expect(SSHVerifyCheck.parse("2.42.0") == [2, 42, 0])
        #expect(SSHVerifyCheck.parse("2") == nil)
        #expect(SSHVerifyCheck.parse("2.x") == nil)
    }

    @Test func theVersionComesFromTartVersion() async {
        let runner = VersionRunner(.success(succeeded("2.42.0\n")))
        #expect(await SSHVerifyCheck.tartVersion(runner) == "2.42.0")
        #expect(runner.calls == [["tart", "--version"]])
        let failing = VersionRunner(.failure(.failed(exitCode: 64, stdout: "", stderr: "Error: Unknown option '--version'", command: ["tart"])))
        #expect(await SSHVerifyCheck.tartVersion(failing) == nil)
    }

    @Test func doctorChecksTartOnlyForAConfigThatUsesTheGuestAgent() async throws {
        func doctor(_ verify: String, version: String) async throws -> (issues: [ConfigValidationIssue], lines: [String], calls: [[String]]) {
            let path = try writeTempFile(contents: """
                runners:
                  - name: a
                    vm: { source: { type: local, name: golden }, ssh: { verify: \(verify) } }
                    provisioner: { type: script, config: { run: run.sh } }
                """, suffix: ".yml").path
            let runner = VersionRunner(.success(succeeded(version + "\n")))
            var lines: [String] = []
            let issues = await SSHVerifyCheck.doctor(configPath: path, runner: runner) { lines.append($0) }
            return (issues, lines, runner.calls)
        }
        let old = try await doctor("required", version: "2.20.0")
        #expect(old.lines == ["- tart exec for vm.ssh.verify"])
        #expect(old.calls == [["tart", "--version"]])
        #expect(old.issues.map(\.severity) == [.error])
        #expect(old.issues.first?.message.contains("Tart 2.20.0 is older") == true)
        let current = try await doctor("auto", version: "2.42.0")
        #expect(current.lines == ["- tart exec for vm.ssh.verify"])
        #expect(current.issues.isEmpty)
        let off = try await doctor("off", version: "2.20.0")
        #expect(off.lines.isEmpty && off.calls.isEmpty && off.issues.isEmpty)
    }
}
