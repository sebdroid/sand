import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SSHVerifyConfigTests {
    private func load(_ ssh: String) throws -> Config {
        try Config.load(data: Data("""
        runners:
          - name: slot
            vm:
              source: { type: local, name: golden }
              ssh: \(ssh)
            provisioner: { type: script, config: { run: run.sh } }
        """.utf8))
    }

    private func issues(_ ssh: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(ssh)).filter { $0.message.contains("vm.ssh") }
    }

    @Test func verifyDefaultsToTheOneConstant() throws {
        #expect(Config.SSH.defaultVerify == .auto)
        let ssh = try load("{ user: admin }").runners[0].vm.ssh
        #expect(ssh.verify == nil)
        #expect(ssh.resolvedVerify == Config.SSH.defaultVerify)
        #expect(ssh.resolvedAgentTimeout == 120)
        #expect(Config.SSH.standard.resolvedVerify == Config.SSH.defaultVerify)
    }

    @Test(arguments: [("auto", Config.SSH.Verify.auto), ("required", .required), ("off", .off)])
    func verifyReadsEachMode(text: String, mode: Config.SSH.Verify) throws {
        #expect(try load("{ verify: \(text) }").runners[0].vm.ssh.resolvedVerify == mode)
    }

    @Test func anUnknownModeFailsToLoadWithTheModesItTakes() {
        #expect {
            _ = try load("{ verify: strict }")
        } throws: { error in
            Config.describeLoadError(error).contains("expected auto, required or off, found strict")
        }
    }

    @Test(arguments: [("90s", 90.0), ("3m", 180.0), ("45", 45.0)])
    func agentTimeoutTakesAnIntervalOrSeconds(text: String, seconds: TimeInterval) throws {
        #expect(try load("{ agentTimeout: \(text) }").runners[0].vm.ssh.resolvedAgentTimeout == seconds)
        #expect(try issues("{ agentTimeout: \(text) }").isEmpty)
    }

    @Test func aBadAgentTimeoutIsAnError() throws {
        let found = try issues("{ agentTimeout: soon }")
        #expect(found.count == 1)
        #expect(found.first?.severity == .error)
        #expect(found.first?.message.hasPrefix("runner slot: vm.ssh.agentTimeout must be an interval, not 'soon'.") == true)
    }

    @Test func anAgentTimeoutWithVerifyOffWarns() throws {
        #expect(try issues("{ verify: off, agentTimeout: 2m }") == [
            .init(severity: .warning, message: "runner slot: vm.ssh.agentTimeout has no effect with vm.ssh.verify: off, which never waits for the guest agent."),
        ])
    }

    @Test func bothKeysAreKnownInEverySection() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source: { type: local, name: golden }
              ssh: { verify: off, agentTimeout: 1m }
            provisioner: { type: script, config: { run: run.sh } }
        defaults:
          vm:
            ssh: { verify: required, agentTimeout: 2m, password: "" }
        runnerTypes:
          - name: mac
            vm:
              source: { type: local, name: golden }
              ssh: { verify: auto, agentTimeout: 3m }
        """
        #expect(ConfigKeys.issues(yaml: yaml).isEmpty)
        let config = try Config.load(data: Data(yaml.utf8))
        #expect(config.runners[0].vm.ssh.resolvedVerify == .off)
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedVerify == .auto)
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedAgentTimeout == 180)
    }

    @Test func aTypeWithoutSSHTakesTheDefaultsMode() throws {
        let config = try Config.load(data: Data("""
        defaults:
          vm:
            ssh: { verify: required, agentTimeout: 5m }
        runnerTypes:
          - name: mac
            vm:
              source: { type: local, name: golden }
        """.utf8))
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedVerify == .required)
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedAgentTimeout == 300)
    }

    @Test func theFullFixturesSetBothKeys() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures")
        let full = try Config.load(path: fixtures.appendingPathComponent("sample_full_config.yml").path)
        #expect(full.runners.map(\.vm.ssh.verify) == [.auto, .required])
        #expect(full.runners.map(\.vm.ssh.resolvedAgentTimeout) == [120, 180])
        #expect(full.keyIssues.isEmpty)
        let types = try Config.load(path: fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)
        #expect(types.defaults?.vm?.ssh?.verify == .auto)
        #expect(types.defaults?.vm?.ssh?.agentTimeout == "2m")
        #expect(types.keyIssues.isEmpty)
    }
}
