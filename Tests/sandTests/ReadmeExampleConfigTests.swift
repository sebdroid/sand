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

    private static func blocks(_ text: String) -> [[String]] {
        text.components(separatedBy: "```sh\n").dropFirst().map { $0.components(separatedBy: "```\n")[0].components(separatedBy: "\n") }
    }

    private static func section(_ heading: String) throws -> String {
        try #require(try readme().components(separatedBy: "\n## \(heading)\n").dropFirst().first?.components(separatedBy: "\n## ").first, "no section \(heading)")
    }

    // Every setup takes sand from this block, and the launchd wrapper and the setup script run /usr/local/bin/sand, so
    // the link moves in one rename once the checked binary is in its tag's folder. A pasted block runs every line even
    // after one fails, so each command has to stop the ones after it by itself.
    @Test func aFailedChecksumStopsTheInstall() throws {
        let install = try #require(Self.blocks(try Self.section("Install")).first { $0.contains { $0.contains("shasum") } })
        let download = try #require(install.firstIndex { $0.contains("curl ") })
        let link = try #require(install.firstIndex { $0.contains("sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand") })

        #expect(download < link && install[download..<link].allSatisfy { $0.hasSuffix(" &&") }, "\(install)")
        #expect(HostSetupFilesTests.inOrder(install, [
            "SAND_TAG=", "SAND_SHA256=", "/sand-macos-arm64\" &&", "shasum -a 256 -c -", "sudo install -d -m 755 /usr/local/bin \"/usr/local/libexec/sand/$SAND_TAG\"",
            "sudo install -m 755 sand-macos-arm64 \"/usr/local/libexec/sand/$SAND_TAG/sand\"",
            "sudo ln -s \"/usr/local/libexec/sand/$SAND_TAG/sand\" /usr/local/bin/sand.new &&", "sudo mv -fh ",
        ]))
        #expect(!install.contains { $0.range(of: "ln -s[a-z]*f", options: .regularExpression) != nil })
        #expect(try Self.section("Install").contains("first remove your launch agent or launchd job, then run `sudo rm -r /usr/local/libexec/sand /usr/local/bin/sand`"))
    }

    // A fully qualified install trusts only that formula, so the reader never has to trust the whole tap. Install sets
    // up Tart and sand and nothing else; the DHCP lease is for a busy host only, and Caveats points to it.
    @Test func theInstallTakesTartFromHomebrewAndLeavesTheDHCPLeaseToABusyHost() throws {
        let install = try Self.section("Install")
        let tart = try #require(Self.blocks(install).first)

        #expect(tart.filter { !$0.isEmpty } == ["brew install openai/tools/tart"])
        #expect(!install.contains("DHCP") && !install.contains("defaults write"))
        #expect(try Self.section("Caveats").contains("](docs/sizing.md#a-host-that-boots-many-vms-a-day)"))
        #expect(try !Self.readme().contains("brew trust"))
    }

    // sand looks there itself without --config, and the folder also holds the key, so only the user may read it.
    @Test func theQuickStartPutsTheKeyInSandsConfigFolderWhichOnlyYouCanRead() throws {
        let quickStart = try Self.section("Quick start")
        let key = try #require(Self.blocks(quickStart).first { $0.contains { $0.contains("github-app.pem") } })

        #expect(HostSetupFilesTests.inOrder(key, [
            "mkdir -p ~/.config/sand &&",
            "chmod 700 ~/.config/sand &&",
            "install -m 400 \"$KEY\" ~/.config/sand/github-app.pem &&",
            "rm -f \"$KEY\"",
        ]))
        #expect(quickStart.contains("save this config as `~/.config/sand/config.yml`"))
        #expect(quickStart.contains("sand finds `~/.config/sand/config.yml` by itself"))
        #expect(Self.blocks(quickStart).suffix(2).map { $0.filter { !$0.isEmpty } } == [["sand validate"], ["sand run"]])
    }

    // The provisioner block exists only in runners entries, so the section has to say that they are the older form and
    // that a new config keeps the VM and the registration apart.
    @Test func theRunnersEntriesSectionSaysItIsTheFormFromBeforeRunnerTypes() throws {
        let section = try #require(try Self.readme().components(separatedBy: "\n### Runners entries\n\n").dropFirst().first?.components(separatedBy: "\n```").first)

        #expect(section.hasPrefix("`runners` entries are the form from before runner types, and a config that uses them keeps working unchanged."))
        #expect(section.contains("A new config uses `runnerTypes` and `github` instead"))
        #expect(section.contains("it is the only place where the `script` provisioner and `stopAfter` can be set"))
    }

    @Test func theRunnerTypesExampleIsValid() throws {
        let config = try Self.loadWithKeys(Self.runnerTypes)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
        #expect(config.github.allSatisfy { $0.clientId != nil && $0.appId == nil })
    }
}
