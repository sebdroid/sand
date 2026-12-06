import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SSHVerifyConfigTests {
    private func load(_ ssh: String) throws -> Config {
        try Config.load(data: Data(ConfigYAML.script(vm: "{ source: { type: local, name: golden }, ssh: \(ssh) }", run: "run.sh").utf8))
    }

    private func ssh(_ text: String) throws -> Config.SSH {
        try #require(try load(text).resolvedRunnerTypes.first?.vm).ssh
    }

    private func issues(_ ssh: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(ssh)).filter { $0.message.contains("vm.ssh") }
    }

    @Test func verifyDefaultsToTheOneConstant() throws {
        #expect(Config.SSH.defaultVerify == .auto)
        let ssh = try ssh("{ user: admin }")
        #expect(ssh.verify == nil)
        #expect(ssh.resolvedVerify == Config.SSH.defaultVerify)
        #expect(ssh.resolvedAgentTimeout == 120)
        #expect(Config.SSH.standard.resolvedVerify == Config.SSH.defaultVerify)
    }

    @Test(arguments: [("auto", Config.SSH.Verify.auto), ("required", .required), ("off", .off)])
    func verifyReadsEachMode(text: String, mode: Config.SSH.Verify) throws {
        #expect(try ssh("{ verify: \(text) }").resolvedVerify == mode)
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
        #expect(try ssh("{ agentTimeout: \(text) }").resolvedAgentTimeout == seconds)
        #expect(try issues("{ agentTimeout: \(text) }").isEmpty)
    }

    @Test func aBadAgentTimeoutIsAnError() throws {
        let found = try issues("{ agentTimeout: soon }")
        #expect(found.count == 1)
        #expect(found.first?.severity == .error)
        #expect(found.first?.message.hasPrefix("runnerType box: vm.ssh.agentTimeout must be an interval, not 'soon'.") == true)
    }

    @Test func anAgentTimeoutWithVerifyOffWarns() throws {
        #expect(try issues("{ verify: off, agentTimeout: 2m }") == [
            .init(severity: .warning, message: "runnerType box: vm.ssh.agentTimeout has no effect with vm.ssh.verify: off, which never waits for the guest agent."),
        ])
    }

    @Test func bothKeysAreKnownInEverySection() throws {
        let yaml = """
        defaults:
          vm:
            ssh: { verify: required, agentTimeout: 2m, password: "" }
        runnerTypes:
          - name: mac
            vm:
              source: { type: local, name: golden }
              ssh: { verify: auto, agentTimeout: 3m }
          - name: slot
            vm:
              source: { type: local, name: golden }
              ssh: { verify: off, agentTimeout: 1m }
        """
        #expect(ConfigKeys.issues(yaml: yaml).isEmpty)
        let config = try Config.load(data: Data(yaml.utf8))
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedVerify == .auto)
        #expect(config.resolvedRunnerTypes[0].vm?.ssh.resolvedAgentTimeout == 180)
        #expect(config.resolvedRunnerTypes[1].vm?.ssh.resolvedVerify == .off)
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
