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

    @Test func theREADMEShowsTheRunnerTypesFixtureAsItIs() throws {
        let fixture = try String(contentsOf: Self.runnerTypes, encoding: .utf8)
        #expect(try Self.readme().contains("```yaml\n\(fixture)```\n"))
    }

    @Test func theRunnerTypesExampleIsValid() throws {
        let config = try Self.loadWithKeys(Self.runnerTypes)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
        #expect(config.github.allSatisfy { $0.clientId != nil && $0.appId == nil })
    }
}
