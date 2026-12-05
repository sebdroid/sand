import Foundation
import Testing
@testable import sand

// Each privateKeyCommand line on the key store page replaces the Quick start config's privateKeyPath line, so each one
// has to load and validate in its place and name a program that works without PATH.
struct KeyStorePageTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func commandLines() throws -> [String] {
        try read("docs/key-stores.md").components(separatedBy: "\n").filter { $0.hasPrefix("privateKeyCommand: [") }
    }

    @Test func eachCommandLineReplacesTheQuickStartsKeyLineAndNamesItsProgramByAnAbsolutePath() throws {
        let lines = try Self.commandLines()
        let minimal = try Self.read("fixtures/sample_runner_types_minimal_config.yml")
        let keyLine = "    privateKeyPath: ~/.config/sand/github-app.pem\n"

        #expect(lines.count == 4, "\(lines)")
        #expect(minimal.contains(keyLine))
        for line in lines {
            let config = try Config.load(data: Data(minimal.replacingOccurrences(of: keyLine, with: "    \(line)\n").utf8))
            let command = try #require(config.github.first?.privateKeyCommand, "\(line)")

            #expect(ConfigValidator().validate(config).isEmpty, "\(line)")
            #expect(config.github.first?.privateKeyPath == nil, "\(line)")
            #expect(command[0].hasPrefix("/"), "\(line)")
        }
    }

    @Test func theSecretsManagerLineIsTheOneTheEC2ExampleUses() throws {
        let fixture = try Self.read("fixtures/sample_runner_types_ec2_mac_key_command.yml")
        let secretsManager = try #require(try Self.commandLines().first { $0.contains(" secretsmanager, ") })

        #expect(fixture.contains("    \(secretsManager)\n"))
    }

    // Under a launchd daemon the keychain route has not been tried, so the page names it in one sentence and gives no
    // commands for the run user.
    @Test func thePageGivesNoKeychainStepsForTheLaunchdJob() throws {
        let page = try Self.read("docs/key-stores.md")
        let code = HostSetupFilesTests.codeBlocks(page).joined(separator: "\n")

        #expect(code.components(separatedBy: "\n").filter { $0.contains("security") && $0.contains("SAND_") }.isEmpty)
        #expect(page.contains("the command probably needs the keychain file's path as its last argument"))
        #expect(page.contains("and this has not been tried"))
        #expect(!page.contains("use the run user's login keychain"))
    }

    // The AWS CLI is not part of Tart or sand's install, so the page sends the reader to AWS's own install page.
    @Test func thePageSaysToInstallTheAWSCLIWithOneLinkToAWS() throws {
        let page = try Self.read("docs/key-stores.md")

        #expect(page.components(separatedBy: "](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)").count == 2)
        #expect(page.contains("as the user sand runs as, which can be `/opt/homebrew/bin/aws` instead"))
    }
}
