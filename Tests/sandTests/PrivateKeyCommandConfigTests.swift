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

    private var me: String {
        String(cString: getpwuid(getuid()).pointee.pw_name)
    }

    private func scriptConfig(_ secrets: String, entry: String = "deploy") throws -> Config {
        try ConfigYAML.load(ConfigYAML.script(entry, entryKeys: ["secrets: \(secrets)"]))
    }

    // The guides keep the run user's config at mode 600, so chown root would leave that user unable to read it.
    @Test func asRootTheAdviceKeepsTheRunUsersConfigReadable() throws {
        let path = try configFile(mode: 0o600)
        let result = ConfigFileSafety.issues(for: try config(command: ["/bin/echo"]), at: path, euid: 0)
        #expect(result == [.init(
            severity: .warning,
            message: "\(path) is owned by \(me) and sets privateKeyCommand, which sand runs as root; run sand as \(me), for example with sudo -u \(me) -H, or give root's sand its own copy of the config, owned by root with mode 600."
        )])
        #expect(result.first?.message.contains("chown root") == false)
    }

    @Test func aScriptSecretCommandWarnsWhenOthersCanChangeTheConfig() throws {
        let path = try configFile(mode: 0o664)
        let result = ConfigFileSafety.issues(for: try scriptConfig("{ TOKEN: { command: [/bin/echo, x] } }"), at: path)
        #expect(result.count == 1)
        #expect(result.first?.message.hasPrefix("\(path) can be changed by other users (mode 664) and sets secrets.TOKEN.command of script deploy, which sand runs as ") == true)
        #expect(result.first?.message.hasSuffix("; run chmod 600 \(path).") == true)
    }

    @Test func aScriptSecretCommandWarnsWhenAnotherUserOwnsTheConfig() throws {
        let path = try configFile(mode: 0o600)
        let result = ConfigFileSafety.issues(for: try scriptConfig("{ TOKEN: { command: [/bin/echo, x] } }"), at: path, euid: getuid() + 1)
        #expect(result.count == 1)
        #expect(result.first?.message.hasPrefix("\(path) is owned by \(me) and sets secrets.TOKEN.command of script deploy, which sand runs as ") == true)
        #expect(result.first?.message.contains("; run chown ") == true)
    }

    @Test func theFirstEntryAndSecretWithACommandAreNamed() throws {
        let yaml = ConfigYAML.script("first", entryKeys: ["secrets: { KEY: { path: /dev/null } }"])
            + "  - { name: second, runnerType: box, run: \"true\", secrets: { ZED: { command: [/bin/echo] }, BETA: { command: [/bin/echo] }, ALPHA: { path: /dev/null } } }\n"
        let result = ConfigFileSafety.issues(for: try ConfigYAML.load(yaml), at: try configFile(mode: 0o666))
        #expect(result.first?.message.contains(" and sets secrets.BETA.command of script second, ") == true, "\(result)")
    }

    @Test func aScriptSecretFromAFileDoesNotWarn() throws {
        #expect(ConfigFileSafety.issues(for: try scriptConfig("{ TOKEN: { path: /dev/null } }"), at: try configFile(mode: 0o666)).isEmpty)
    }

    @Test func bothKindsOfCommandGiveOneLineNamingPrivateKeyCommand() throws {
        let yaml = ConfigYAML.githubWarm(key: "privateKeyCommand: [/bin/echo]")
            + "script:\n  - { name: deploy, runnerType: box, run: \"true\", secrets: { TOKEN: { command: [/bin/echo] } } }\n"
        let result = ConfigFileSafety.issues(for: try ConfigYAML.load(yaml), at: try configFile(mode: 0o664))
        #expect(result.count == 1)
        #expect(result.first?.message.contains(" and sets privateKeyCommand, which sand runs as ") == true)
    }
}
