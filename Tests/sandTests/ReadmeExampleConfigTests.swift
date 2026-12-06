import Foundation
import Testing
import Yams
@testable import sand

@Suite(.removesTemporaryFolders)
struct ReadmeExampleConfigTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let runnerTypes = root.appendingPathComponent("fixtures/sample_runner_types_config.yml")
    private static let minimal = root.appendingPathComponent("fixtures/sample_runner_types_minimal_config.yml")
    private static let script = root.appendingPathComponent("fixtures/sample_script_config.yml")

    private static func readme() throws -> String {
        try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
    }

    private static func page(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // Each key and secret path in the example points at a real file, so validation sees what a reader's Mac would.
    private static func loadWithKeys(_ path: URL) throws -> Config {
        try loadWithKeys(yaml: try String(contentsOf: path, encoding: .utf8))
    }

    private static func loadWithKeys(yaml text: String) throws -> Config {
        let directory = try TemporaryFolders.make("readme-example")
        var yaml = text
        for name in ["github-app.pem", "work-app.pem", "buildkite-token"] {
            let key = directory.appendingPathComponent(name)
            try Data("key".utf8).write(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            yaml = yaml.replacingOccurrences(of: "~/.config/sand/\(name)", with: key.path)
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    @Test(arguments: [runnerTypes, minimal, script])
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

    // The README describes only runner types, github entries and script entries; the older form lives on a page of its
    // own that only how-sand-works links, where it says how a config is read, and the README links only the page that
    // moves a config off it. stopAfter appears only where it is set on a runner type, so the older stopAfter of an entry
    // stays out.
    @Test func theREADMEShowsNoRunnersEntries() throws {
        let readme = try Self.readme()
        let agents = try Self.subsection("Agents of other CI systems")
        let outside = readme.replacingOccurrences(of: agents, with: "")

        for block in Self.yamlBlocks(readme) {
            #expect(!block.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("runners:") }, "\(block)")
        }
        #expect(!readme.contains("provisioner") && !readme.contains("`runners`"))
        #expect(outside.count < readme.count && !outside.contains("stopAfter"))
        #expect(agents.contains("Set `stopAfter: 50` on the runner type"))
        #expect(!Self.yamlBlocks(agents).joined().contains("stopAfter"))
        #expect(!readme.contains("runners-entries.md"))
        #expect(readme.components(separatedBy: "](docs/moving-from-runners.md)").count == 2)
        #expect(try Self.page("docs/runners-entries.md").contains("](moving-from-runners.md)"))
        let finding = try #require(try Self.page("docs/how-sand-works.md").components(separatedBy: "\n## Finding the config\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        #expect(try Self.page("docs/how-sand-works.md").components(separatedBy: "](runners-entries.md)").count == 2)
        #expect(finding.contains("](runners-entries.md)"))
    }

    // The provisioner block exists only in runners entries, so the page has to say that they are the older form, that a
    // new config keeps the VM and the registration apart, and, once, where a new config runs its own commands.
    @Test func theRunnersEntriesPageSaysItIsTheFormFromBeforeRunnerTypes() throws {
        let intro = try #require(try Self.page("docs/runners-entries.md").components(separatedBy: "\n## ").first)

        #expect(intro.hasPrefix("# Runners entries, the form from before runner types\n\nThis page is for a config that already has `runners` entries, the form from before runner types. Such a config keeps working unchanged. A new config uses `runnerTypes` and `github`"))
        #expect(intro.contains("which keep the VM and the GitHub registration apart"))
        #expect(intro.contains("A new config runs its own commands with a top-level `script` entry in place of the `script` provisioner, and sets `stopAfter` on a runner type, as _How sand works_ describes under Script entries."))
        #expect(try Self.page("docs/runners-entries.md").components(separatedBy: "Script entries").count == 2)
        #expect(try Self.page("docs/how-sand-works.md").contains("\n## Script entries\n"))
    }

    // The page states the drain command's timings and what a job can read, so they must match the code.
    @Test func theScriptEntriesPageGivesTheDrainTimingsTheCodeUsesAndWarnsAboutTheToken() throws {
        let page = try Self.page("docs/how-sand-works.md")
        let section = try #require(page.components(separatedBy: "\n## Script entries\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        #expect(WarmDrainHandle.scriptDrainInterval == .seconds(5) && VMLifecycle.drainCommandLimit == 30)
        #expect(section.contains("It runs it again every 5 seconds, each time for at most 30 seconds, until it exits 0"))
        #expect(section.components(separatedBy: "> [!WARNING]").count == 2)
        #expect(section.contains("a job that runs as the same user can read it"))
        #expect(section.contains("A restart does not keep it."))
        #expect(section.contains("exits 128 + N even when the agent was idle"))
        #expect(section.contains("the next start deletes a leftover script VM at once"))
    }

    private static func subsection(_ heading: String) throws -> String {
        try #require(try readme().components(separatedBy: "\n### \(heading)\n").dropFirst().first?.components(separatedBy: "\n### ").first, "no section \(heading)")
    }

    // The section says what the reader sets and its one consequence; the detail is on the page it links.
    @Test func theAgentsSectionIsShortAndItsExampleServesTwoVMsWithoutGitHub() throws {
        let section = try Self.subsection("Agents of other CI systems")
        let prose = section.components(separatedBy: "```yaml\n").enumerated().map { index, part in
            index == 0 ? part : part.components(separatedBy: "```\n").dropFirst().joined()
        }.joined()
        let words = prose.split(whereSeparator: \.isWhitespace).count
        #expect(words <= 220, "\(words) words")
        #expect(section.contains("](docs/how-sand-works.md#script-entries)"))
        for name in ["`warm`", "`drain`", "`command`", "`offers`", "not one job"] {
            #expect(section.contains(name), "\(name)")
        }

        let config = try Self.loadWithKeys(Self.script)
        #expect(ConfigValidator().validate(config).isEmpty)
        #expect(Run.nothingToServe(config) == nil)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
        #expect(plan.warm.map(\.config.name) == ["buildkite-1", "buildkite-2"])
        #expect(!plan.servesOnDemand)
        let script = try #require(plan.warm.first?.config.provisioner.script)
        #expect(script.run.hasPrefix("exec buildkite-agent start --disconnect-after-job "))
        #expect(script.run.contains("--build-path"))
        #expect(script.drain == "pkill -TERM -f '^buildkite-agent start'")
    }

    private static func yamlBlocks(_ text: String) -> [String] {
        text.components(separatedBy: "```yaml\n").dropFirst().map { $0.components(separatedBy: "```\n")[0] }
    }

    private static var exampleType: [String: Any] {
        ["name": "example", "vm": ["source": ["type": "local", "name": "golden"]]]
    }

    private static var exampleServer: [String: Any] {
        ["clientId": "Iv23liExampleClient0", "privateKeyPath": "~/.config/sand/github-app.pem", "organizations": ["my-org"]]
    }

    private static func merged(_ base: [String: Any], _ extra: [String: Any]) -> [String: Any] {
        base.merging(extra) { old, new in
            guard let old = old as? [String: Any], let new = new as? [String: Any] else {
                return new
            }
            return merged(old, new)
        }
    }

    // A block that shows a few keys is put where those keys go in the smallest config around them, and a config that
    // leaves out runner types or servers gets the example's, so every block is checked as sand would load it.
    private static func completed(_ block: String) throws -> String {
        let keys = try #require(try Yams.load(yaml: block) as? [String: Any], "\(block)")
        if keys.keys.allSatisfy({ ConfigKeys.topLevel.contains($0) || $0.hasPrefix("x-") }) {
            var text = block
            if keys["runnerTypes"] == nil && keys["runners"] == nil {
                text += try Yams.dump(object: ["runnerTypes": [exampleType]])
            }
            if keys["github"] == nil && keys["runners"] == nil && keys["script"] == nil {
                text += try Yams.dump(object: ["github": [exampleServer]])
            }
            return text
        }
        var type = exampleType
        var server = exampleServer
        for (key, value) in keys {
            switch key {
            case "vm":
                type = merged(type, ["vm": value])
            case "healthCheck", "preRun", "postRun":
                type[key] = value
            case "softnetAllow", "softnetBlock":
                type = merged(type, ["vm": ["run": ["softnet": true, key: value]]])
            case "privateKeyCommand":
                server["privateKeyPath"] = nil
                server[key] = value
            default:
                Issue.record("no place for the key \(key) of \(block)")
            }
        }
        return try Yams.dump(object: ["runnerTypes": [type], "github": [server]])
    }

    @Test(arguments: ["README.md", "docs/runners-entries.md"])
    func everyYAMLExampleLoadsAndValidates(_ path: String) throws {
        let blocks = Self.yamlBlocks(try Self.page(path))

        #expect(blocks.count >= 3)
        for block in blocks {
            let config = try Self.loadWithKeys(yaml: try Self.completed(block))
            #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty, "\(path): \(block)\n\(ConfigValidator().validate(config).map(\.message))")
        }
    }

    @Test func theRunnerTypesExampleIsValid() throws {
        let config = try Self.loadWithKeys(Self.runnerTypes)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
        #expect(config.github.allSatisfy { $0.clientId != nil && $0.appId == nil })
    }
}
