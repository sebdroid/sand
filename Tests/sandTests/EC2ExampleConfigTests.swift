import Foundation
import Testing
@testable import sand

struct EC2ExampleConfigTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let fixture = root.appendingPathComponent("fixtures/sample_runner_types_ec2_mac.yml")

    @Test func theEC2GuideShowsTheFixtureAsItIs() throws {
        let fixture = try String(contentsOf: Self.fixture, encoding: .utf8)
        let guide = try String(contentsOf: Self.root.appendingPathComponent("docs/ec2-mac.md"), encoding: .utf8)
        #expect(guide.contains("```yaml\n\(fixture)```\n"))
    }

    @Test func theExampleIsValidServesOnDemandAndKeepsEveryRunnerAwayFromTheMac() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ec2-example-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = directory.appendingPathComponent("github-app.pem")
        try Data("key".utf8).write(to: key)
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
        }
    }
}
