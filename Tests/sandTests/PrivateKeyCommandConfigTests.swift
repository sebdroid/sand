import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct PrivateKeyCommandConfigTests {
    private func load(keyLines: String) throws -> Config.GitHubServer {
        let yaml = """
        runnerTypes:
          - { name: box, vm: \(ConfigYAML.golden) }
        github:
          - appId: 42
            organizations: [acme]

        """ + keyLines.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n") + "\n"
        return try #require(try ConfigYAML.load(yaml).github.first)
    }

    private func issues(key: String) throws -> [ConfigValidationIssue] {
        ConfigValidator().validate(try ConfigYAML.load(ConfigYAML.githubWarm(key: key)))
    }

    private func issues(command: [String]) throws -> [ConfigValidationIssue] {
        try issues(key: "privateKeyCommand: \(ConfigYAML.list(command))")
    }

    @Test func blockListDecodes() throws {
        let github = try load(keyLines: """
            privateKeyCommand:
              - /usr/local/bin/aws
              - secretsmanager
              - get-secret-value
            """)
        #expect(github.privateKeyCommand == ["/usr/local/bin/aws", "secretsmanager", "get-secret-value"])
        #expect(github.privateKeyPath == nil)
    }

    @Test func flowListKeepsSpacesAndShellCharactersLiterally() throws {
        let github = try load(keyLines: #"privateKeyCommand: [/opt/homebrew/bin/op, read, "op://Infra/GitHub App/private key", "$HOME", "~/x", "a|b"]"#)
        #expect(github.privateKeyCommand == ["/opt/homebrew/bin/op", "read", "op://Infra/GitHub App/private key", "$HOME", "~/x", "a|b"])
    }

    @Test func tildeIsExpandedInTheProgramOnly() throws {
        let github = try load(keyLines: "privateKeyCommand: [~/bin/fetch-key, ~/key.pem]")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(github.privateKeyCommand == ["\(home)/bin/fetch-key", "~/key.pem"])
    }

    @Test func stringFormFailsToLoadWithTheListForm() throws {
        do {
            _ = try load(keyLines: #"privateKeyCommand: "/usr/bin/security find-generic-password -w""#)
            Issue.record("expected the string form to fail")
        } catch {
            #expect(Config.describeLoadError(error) == "github[0].privateKeyCommand: must be a list (the program, then each argument), for example [/usr/bin/security, find-generic-password, -s, sand-github-app, -w]. To use a shell, write [/bin/zsh, -c, \"...\"].")
        }
    }

    @Test func listWithAMapInsideIsNotReportedAsTheStringForm() throws {
        do {
            _ = try load(keyLines: "privateKeyCommand: [/bin/echo, {a: b}]")
            Issue.record("expected a nested map to fail")
        } catch {
            #expect(!Config.describeLoadError(error).contains("must be a list"))
        }
    }

    @Test func pathOnlyConfigKeepsItsSource() throws {
        let github = try load(keyLines: "privateKeyPath: ~/key.pem")
        #expect(github.privateKeyCommand == nil)
        #expect(github.privateKeySource == .file(("~/key.pem" as NSString).expandingTildeInPath))
    }

    @Test func bothSourcesAreAnError() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
        let result = try issues(key: "privateKeyPath: \(key.path), privateKeyCommand: [/bin/echo]")
        #expect(result == [.init(severity: .error, message: "github github.com: sets both privateKeyPath and privateKeyCommand; set exactly one.")])
    }

    @Test func neitherSourceIsAnError() throws {
        #expect(try issues(key: "privateKeyPath: null") == [.init(severity: .error, message: "github github.com: needs one of privateKeyPath or privateKeyCommand.")])
    }

    @Test func emptyCommandIsAnError() throws {
        #expect(try issues(command: []) == [.init(severity: .error, message: "github github.com: privateKeyCommand must not be empty.")])
    }

    @Test func blankProgramIsAnError() throws {
        #expect(try issues(command: [" ", "-w"]) == [.init(severity: .error, message: "github github.com: privateKeyCommand[0] (the program) must not be empty.")])
    }

    @Test func commandIsNotRunOrLookedUpByValidation() throws {
        #expect(try issues(command: ["definitely-not-a-real-program-4b1d", "arg"]).isEmpty)
    }

    @Test func fixtureWithCommandsValidates() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_runner_types_key_command_config.yml").path)
        #expect(config.github.map { $0.privateKeyCommand?.first } == ["/usr/local/bin/aws", "/usr/bin/security"])
        #expect(ConfigValidator().validate(config).isEmpty)
    }
}

@Suite(.removesTemporaryFolders)
struct ConfigFileSafetyTests {
    private func config(command: [String]?) throws -> Config {
        try ConfigYAML.load(ConfigYAML.githubWarm(key: command.map { "privateKeyCommand: \(ConfigYAML.list($0))" } ?? "privateKeyPath: /dev/null"))
    }

    private func configFile(mode: Int) throws -> String {
        let path = try writeTempFile(contents: "github: []\n", suffix: ".yml").path
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        return path
    }

    @Test func writableByOthersWarnsWhenACommandIsSet() throws {
        let path = try configFile(mode: 0o664)
        let result = ConfigFileSafety.issues(for: try config(command: ["/bin/echo"]), at: path)
        #expect(result.count == 1)
        #expect(result.first?.severity == .warning)
        #expect(result.first?.message.hasPrefix("\(path) can be changed by other users (mode 664) and sets privateKeyCommand, which sand runs as ") == true)
        #expect(result.first?.message.hasSuffix("; run chmod 600 \(path).") == true)
    }

    @Test func ownerOnlyConfigDoesNotWarn() throws {
        #expect(ConfigFileSafety.issues(for: try config(command: ["/bin/echo"]), at: try configFile(mode: 0o600)).isEmpty)
        #expect(ConfigFileSafety.issues(for: try config(command: ["/bin/echo"]), at: try configFile(mode: 0o644)).isEmpty)
    }

    @Test func pathOnlyConfigDoesNotWarn() throws {
        #expect(ConfigFileSafety.issues(for: try config(command: nil), at: try configFile(mode: 0o666)).isEmpty)
    }
}
