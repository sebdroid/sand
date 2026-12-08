import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct EC2ExampleConfigTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let fixture = root.appendingPathComponent("fixtures/sample_runner_types_ec2_mac.yml")
    private static let keyCommandFixture = root.appendingPathComponent("fixtures/sample_runner_types_ec2_mac_key_command.yml")

    @Test(arguments: [fixture, keyCommandFixture])
    func theEC2GuideShowsTheFixtureAsItIs(_ path: URL) throws {
        let fixture = try String(contentsOf: path, encoding: .utf8)
        let guide = try String(contentsOf: Self.root.appendingPathComponent("docs/unattended-install.md"), encoding: .utf8)
        #expect(guide.contains("```yaml\n\(fixture)```\n"))
        #expect(!fixture.contains("serverUrl") && !fixture.contains("ghe.com"))
    }

    // The first config a reader of the unattended install copies serves github.com, and the page says where the other
    // servers are set.
    @Test func theEC2ExampleServesGitHubComAndPointsAtGitHubEnterprise() throws {
        let guide = try String(contentsOf: Self.root.appendingPathComponent("docs/unattended-install.md"), encoding: .utf8)
        #expect(guide.contains("for one organization on github.com"))
        #expect(guide.contains("add `serverUrl` as the README's [GitHub Enterprise](../README.md#github-enterprise) section shows"))
    }

    // The bootstrap's command route stops while any line names privateKeyPath, so the example names none.
    @Test func theCommandRouteExampleIsTheSameConfigWithTheKeyFromSecretsManager() throws {
        let plain = try String(contentsOf: Self.fixture, encoding: .utf8)
        let yaml = try String(contentsOf: Self.keyCommandFixture, encoding: .utf8)
        let command = ["/usr/local/bin/aws", "secretsmanager", "get-secret-value", "--region", "us-east-1", "--secret-id",
                       "sand/prod/github-app-private-key", "--query", "SecretString", "--output", "text"]
        #expect(!yaml.contains("privateKeyPath"))
        #expect(yaml.replacingOccurrences(of: "privateKeyCommand: [\(command.joined(separator: ", "))]", with: "privateKeyPath: ~/.config/sand/github-app.pem") == plain)

        let config = try Config.load(data: Data(yaml.utf8))
        #expect(ConfigValidator().validate(config).isEmpty)
        #expect(config.github.map(\.privateKeyCommand) == [command])
        #expect(config.github.allSatisfy { $0.privateKeyPath == nil })
        #expect(RunPlan(config: config, only: [], guest: { $0.guestOverride }).servesOnDemand)
    }

    @Test func theExampleIsValidServesOnDemandAndKeepsEveryRunnerAwayFromTheMac() throws {
        let directory = try TemporaryFolders.make("ec2-example")
        let key = directory.appendingPathComponent("github-app.pem")
        try Data("key".utf8).writeUnsynced(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let yaml = try String(contentsOf: Self.fixture, encoding: .utf8)
        #expect(yaml.contains("privateKeyPath: ~/.config/sand/github-app.pem\n"))
        let config = try Config.load(data: Data(yaml.replacingOccurrences(of: "~/.config/sand/github-app.pem", with: key.path).utf8))
        #expect(ConfigValidator().validate(config).isEmpty)

        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
        #expect(plan.servesOnDemand)
        #expect(plan.warm.isEmpty)

        let types = config.resolvedRunnerTypes
        #expect(types.map(\.name) == ["ubuntu", "macos-26"])
        for type in types {
            let run = try #require(type.vm?.run)
            #expect(run.softnet, "\(type.name)")
            #expect(SoftnetHostBlock.lists(for: run) == SoftnetHostBlock.Lists(allow: SoftnetHostBlock.allow, block: SoftnetHostBlock.block), "\(type.name)")
            #expect(type.park == .standard, "\(type.name)")
        }

        // The commented lines, uncommented, give every type a park of an hour.
        let uncommented = yaml.replacingOccurrences(of: "# defaults:\n#   parkFor: 1h\n", with: "defaults:\n  parkFor: 1h\n")
        #expect(uncommented != yaml)
        let timed = try Config.load(data: Data(uncommented.replacingOccurrences(of: "~/.config/sand/github-app.pem", with: key.path).utf8))
        #expect(ConfigValidator().validate(timed).isEmpty)
        #expect(timed.resolvedRunnerTypes.map(\.park) == [ParkRule(after: 3, duration: .seconds(3_600)), ParkRule(after: 3, duration: .seconds(3_600))])
    }
}
