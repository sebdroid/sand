import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ReadmeExampleConfigTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let runnerTypes = root.appendingPathComponent("fixtures/sample_runner_types_config.yml")
    private static let minimal = root.appendingPathComponent("fixtures/sample_runner_types_minimal_config.yml")

    private static func readme() throws -> String {
        try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
    }

    // Each key path in the example points at a real key file, so validation sees what a reader's Mac would.
    private static func loadWithKeys(_ path: URL) throws -> Config {
        let directory = try TemporaryFolders.make("readme-example")
        var yaml = try String(contentsOf: path, encoding: .utf8)
        for name in ["github-app.pem", "work-app.pem"] {
            let key = directory.appendingPathComponent(name)
            try Data("key".utf8).write(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            yaml = yaml.replacingOccurrences(of: "~/.config/sand/\(name)", with: key.path)
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    @Test(arguments: [runnerTypes, minimal])
    func theREADMEShowsTheFixtureAsItIs(_ path: URL) throws {
        let fixture = try String(contentsOf: path, encoding: .utf8)
        #expect(try Self.readme().contains("```yaml\n\(fixture)```\n"))
    }

    @Test func theQuickStartConfigIsValidAndServesOnDemand() throws {
        let yaml = try String(contentsOf: Self.minimal, encoding: .utf8)
        #expect(yaml.split(separator: "\n").count <= 10)
        let config = try Self.loadWithKeys(Self.minimal)
        #expect(ConfigValidator().validate(config).isEmpty)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
        #expect(plan.servesOnDemand)
        #expect(plan.warm.isEmpty)
    }

    // The GitHub App section shows the github entry of the quick start config, so the two never disagree.
    @Test func theGitHubAppExampleIsTheQuickStartEntry() throws {
        let readme = try Self.readme()
        let section = try #require(readme.components(separatedBy: "\n### GitHub App\n").dropFirst().first?.components(separatedBy: "\n#### ").first)
        let block = try #require(section.components(separatedBy: "```yaml\n").dropFirst().first?.components(separatedBy: "```\n").first)
        let fixture = try String(contentsOf: Self.minimal, encoding: .utf8)
        #expect(block.hasPrefix("github:\n"))
        #expect(fixture.hasSuffix("\n" + block))
    }

    @Test func aFailedChecksumStopsTheInstall() throws {
        let readme = try Self.readme()
        let block = try #require(readme.components(separatedBy: "```sh\n").dropFirst().map { $0.components(separatedBy: "```\n")[0] }.first { $0.contains("shasum") })
        let joined = block.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(joined.contains("shasum -a 256 -c sand-macos-arm64.tar.gz.sha256 && tar -xzf sand-macos-arm64.tar.gz && sudo install -m 755 sand /usr/local/bin/sand"))
        #expect(block.components(separatedBy: "\n").filter { $0.contains("shasum") || $0.contains("tar -x") || $0.contains("install -m") }.dropLast().allSatisfy { $0.hasSuffix(" &&") })
    }

    @Test func theRunnerTypesExampleIsValid() throws {
        let config = try Self.loadWithKeys(Self.runnerTypes)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
        #expect(config.github.allSatisfy { $0.clientId != nil && $0.appId == nil })
    }
}
