import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ServerKeyCommandTests {
    private static let types = """
        runnerTypes:
          - { name: macos-27, vm: { source: { type: local, name: golden } } }

        """

    private func load(_ github: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: Self.types + "github:\n" + github).path)
    }

    private func serverIssues(_ github: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try load(github)).filter { $0.message.hasPrefix("github ") }
    }

    @Test func aServerTakesTheCommandAsAListAndExpandsATildeInTheProgramOnly() throws {
        let config = try load("""
              - appId: 1
                privateKeyCommand: [~/bin/fetch-key, ~/key.pem, "$HOME"]
                organizations: [acme]
            """)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(config.github[0].privateKeyCommand == ["\(home)/bin/fetch-key", "~/key.pem", "$HOME"])
        #expect(config.github[0].privateKeyPath == nil)
        #expect(config.github[0].privateKeySource == .command(["\(home)/bin/fetch-key", "~/key.pem", "$HOME"]))
        #expect(config.keyIssues.isEmpty)
    }

    @Test func aServerCommandAsOneStringFailsToLoadWithTheListForm() throws {
        let failure = #expect(throws: DecodingError.self) {
            try load("""
                  - appId: 1
                    privateKeyCommand: "/usr/bin/security find-generic-password -w"
                    organizations: [acme]
                """)
        }
        #expect(failure.map(Config.describeLoadError)?.hasPrefix("github[0].privateKeyCommand: must be a list (the program, then each argument)") == true)
    }

    @Test func aServerSetsExactlyOneSourceWithTheMessagesOfARunnersEntry() throws {
        let key = try writeTempFile(contents: testKeyPEM, suffix: ".pem").path
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)
        func messages(_ keyLines: String) throws -> [String] {
            try serverIssues("  - appId: 1\n    organizations: [acme]\n" + keyLines).map(\.message)
        }
        #expect(try messages("    privateKeyPath: \(key)\n    privateKeyCommand: [/bin/echo]\n") == ["github github.com: sets both privateKeyPath and privateKeyCommand; set exactly one."])
        #expect(try messages("") == ["github github.com: needs one of privateKeyPath or privateKeyCommand."])
        #expect(try messages("    privateKeyCommand: []\n") == ["github github.com: privateKeyCommand must not be empty."])
        #expect(try messages("    privateKeyCommand: [\" \", -w]\n") == ["github github.com: privateKeyCommand[0] (the program) must not be empty."])
        #expect(try messages("    privateKeyPath: \" \"\n") == ["github github.com: privateKeyPath must not be empty."])
        #expect(try messages("    privateKeyCommand: [sand-no-such-program-4b1d]\n").isEmpty)
    }

    @Test func theUnknownKeyCheckKnowsTheCommandInBothPlaces() throws {
        let yaml = Self.types + """
            github:
              - { appId: 1, privateKeyCommand: [/bin/echo], organizations: [acme] }
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                provisioner: { type: github, config: { appId: 2, organization: acme, privateKeyCommand: [/bin/echo], runnerName: mac } }
            """
        #expect(ConfigKeys.issues(yaml: yaml).isEmpty)
        #expect(try Config.load(path: writeTempFile(contents: yaml).path).keyIssues.isEmpty)
    }

    @Test func theFullFixtureNamesAServerKeyByCommand() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_runner_types_full_config.yml").path)
        #expect(config.github.contains { $0.privateKeyCommand?.first == "/usr/local/bin/aws" })
    }

    @Test func theRunnersOfAServerCarryItsCommand() throws {
        let config = try load("""
              - appId: 1
                privateKeyCommand: [/bin/echo, key]
                organizations: [acme]
                overrides: [{ runnerType: macos-27, warm: 1, maxRunners: 2 }]
            """)
        let warm = try #require(config.warmRouteRunners().first?.config.provisioner.github)
        #expect(warm.privateKeySource == .command(["/bin/echo", "key"]))
        let scheduled = try #require(try ScheduledRoute.routes(config: config).first)
        #expect(scheduled.runnerConfig.provisioner.github?.privateKeySource == .command(["/bin/echo", "key"]))
    }

    @Test func aServerCommandMakesTheConfigFileWorthGuarding() throws {
        let path = try writeTempFile(contents: "github: []\n", suffix: ".yml").path
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: path)
        let config = try load("  - { appId: 1, privateKeyCommand: [/bin/echo], organizations: [acme] }\n")
        let issues = ConfigFileSafety.issues(for: config, at: path)
        #expect(issues.count == 1)
        #expect(issues.first?.message.hasPrefix("\(path) can be changed by other users (mode 664) and sets privateKeyCommand") == true)
    }

    @Test func aRunnersEntryAndAServerWithOneCommandShareOneKeyAndOneLine() async throws {
        let command = ["/bin/sh", "-c", "echo nope >&2; exit 3"]
        let config = try load("""
              - name: work
                appId: 1
                privateKeyCommand: [/bin/sh, -c, "echo nope >&2; exit 3"]
                organizations: [acme]
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyCommand: [/bin/sh, -c, "echo nope >&2; exit 3"], runnerName: mac } }
            """)
        let uses = GitHubAppKeys.uses(in: config)
        #expect(uses == [.init(source: .command(command), owners: [.runner("mac"), .server("github work")])])
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await GitHubAppKeys.load(uses)
        }
        #expect(failure?.description == "runner mac: provisioner.config.privateKeyCommand: /bin/sh exited with status 3 (it wrote 5 bytes to standard error, not shown) (also used by github work)")

        let serverOnly = try #require(GitHubAppKeys.uses(in: try load("  - { name: work, appId: 1, privateKeyCommand: [/bin/sh, -c, \"exit 3\"], organizations: [acme] }\n")).first)
        let serverFailure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await GitHubAppKeys.load([serverOnly])
        }
        #expect(serverFailure?.description == "github work: privateKeyCommand: /bin/sh exited with status 3 (it wrote nothing to standard error)")
    }
}
