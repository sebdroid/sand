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
    private static let oneTarget = root.appendingPathComponent("fixtures/sample_runner_types_one_target.yml")
    private static let typeWarm = root.appendingPathComponent("fixtures/sample_runner_types_type_warm.yml")
    private static let script = root.appendingPathComponent("fixtures/sample_script_config.yml")
    private static let labels = root.appendingPathComponent("fixtures/sample_labels_config.yml")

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
            try Data("key".utf8).writeUnsynced(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
            yaml = yaml.replacingOccurrences(of: "~/.config/sand/\(name)", with: key.path)
        }
        return try Config.load(data: Data(yaml.utf8))
    }

    @Test(arguments: [runnerTypes, minimal, oneTarget, typeWarm, script, labels])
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

    @Test func theOneTargetConfigIsValidAndKeepsOneVMWarmBesideOnDemandOnes() throws {
        let config = try Self.loadWithKeys(Self.oneTarget)
        #expect(ConfigValidator().validate(config).isEmpty)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
        #expect(plan.servesOnDemand)
        #expect(plan.warm.map(\.config.name) == ["macos-xcode-warm1"])
        #expect(plan.warm.first?.config.provisioner.github?.runnerGroup == "macos")
    }

    @Test func theTypeWarmConfigKeepsOneVMWarmInEachOrganization() throws {
        let config = try Self.loadWithKeys(Self.typeWarm)
        #expect(ConfigValidator().validate(config).isEmpty)
        #expect(ConfigValidator().validateMacOSGuests(config).isEmpty)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })
        #expect(!plan.servesOnDemand)
        #expect(plan.warm.map(\.config.name) == ["macos-xcode-warm1", "macos-xcode-warm2"])
        #expect(plan.warm.map { $0.config.provisioner.github?.organization } == ["my-org", "other-org"])
        #expect(plan.warm.map { $0.config.provisioner.github?.runnerGroup } == ["macos", "macos"])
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

    // On macOS 15 sand comes from this block, and the launchd wrapper runs /usr/local/bin/sand, so the checked binary
    // replaces it in one rename from the same folder, also when it was a link. A pasted block runs every line even after
    // one fails, so each command has to stop the ones after it by itself. The launchd job's wrapper shares
    // /usr/local/libexec/sand with the tag folders of the block's earlier form, so nothing removes that whole folder.
    @Test func aFailedChecksumStopsTheInstall() throws {
        let section = try Self.section("Install")
        let install = try #require(Self.blocks(section).first { $0.contains { $0.contains("sand-macos-arm64") } })
        let download = try #require(install.firstIndex { $0.contains("curl ") })
        let rename = try #require(install.firstIndex { $0 == "  sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand" })

        #expect(download < rename && install[download..<rename].allSatisfy { $0.hasSuffix(" &&") }, "\(install)")
        #expect(HostSetupFilesTests.inOrder(install, [
            "SAND_TAG=", "SAND_SHA256=", "/sand-macos-arm64\" &&", "shasum -a 256 -c -", "sudo install -d -m 755 /usr/local/bin &&",
            "sudo install -m 755 sand-macos-arm64 /usr/local/bin/sand.new &&", "sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand",
        ]))
        #expect(Array(install[(rename + 1)...]) == [")", ""], "\(install)")
        #expect(install.filter { $0.contains(" mv ") }.count == 1, "\(install)")
        #expect(!install.contains { $0.contains("ln ") || $0.contains("libexec") }, "\(install)")
        #expect(section.contains("first remove your launch agent or launchd job, then run `sudo rm /usr/local/bin/sand`"))
        #expect(section.contains("left folders named after tags in `/usr/local/libexec/sand`, which you can remove, but not that folder itself"))
        #expect(!section.contains("rm -r /usr/local/libexec/sand"))
    }

    // On macOS 15 Tart's formula does not install, so Install points to Tart's own manual install, checked against the
    // digest on Tart's releases page, and runs it through the two-line script that the setup script recognises and
    // removes, in /usr/local/bin, which the launchd job's and the launch agent's PATH both search. A move onto an
    // existing tart.app would land inside it, so the old one goes first, and only when the new one is there. The quick
    // start's box goes on to clone and boot a VM, so the reader runs only its download and unpack, with the check between
    // them. install writes through a temporary file, so a /usr/local/bin/tart that links into tart.app is replaced, not
    // written through.
    @Test func onMacOS15TheInstallPointsToTartsOwnManualInstall() throws {
        let install = try Self.section("Install")
        let quoted = Self.blocks(install).map { $0.map { $0.hasPrefix("> ") ? String($0.dropFirst(2)) : $0 } }
        let tart = try #require(quoted.first { $0.contains { $0.contains("tart.app") } })
        let last = try #require(tart.firstIndex { $0 == "  sudo install -m 755 tart /usr/local/bin/tart" })

        #expect(install.contains("Without Homebrew, Tart comes from its release archive too. On macOS 15, Softnet's formula does not install, and Tart's formula depends on it"))
        #expect(install.contains("as [Tart's quick start](https://github.com/openai/tart/blob/main/docs/quick-start.md) describes under manual installation, but run only the first two lines of its box, the `curl` and the `tar`"))
        #expect(install.contains("download an earlier one from [Tart's releases page](https://github.com/openai/tart/releases) with `curl -LO https://github.com/openai/tart/releases/download/<version>/tart.tar.gz` instead."))
        #expect(install.contains("Before the `tar` line, check that `shasum -a 256 tart.tar.gz` prints the SHA-256 that the releases page shows next to `tart.tar.gz`."))
        #expect(tart[..<last].allSatisfy { $0.hasSuffix(" &&") }, "\(tart)")
        #expect(HostSetupFilesTests.inOrder(tart, [
            "test -d tart.app &&", "sudo rm -rf /Applications/tart.app &&", "sudo mv tart.app /Applications/ &&",
            "printf '#!/bin/sh\\nexec /Applications/tart.app/Contents/MacOS/tart \"$@\"\\n' > tart &&",
        ]), "\(tart)")
        #expect(!tart.contains { $0.contains("tee") })
        #expect(install.contains("Tart goes with `sudo rm -r /Applications/tart.app /usr/local/bin/tart`"))
        #expect(!install.contains("TART_SHA256") && !install.contains("TART_VERSION"))
    }

    // Homebrew loads a formula only from a trusted tap, so Install taps and trusts Tart's tap and sand's before it
    // installs sand, which brings Tart. It sets up nothing else; the DHCP lease is for a busy host only, and Caveats
    // points to it.
    @Test func theInstallTakesSandAndTartFromHomebrewAndLeavesTheDHCPLeaseToABusyHost() throws {
        let install = try Self.section("Install")
        let brew = try #require(Self.blocks(install).first)

        #expect(brew.filter { !$0.isEmpty } == HostSetupFilesTests.brewLines)
        #expect(install.contains("first remove your launch agent or launchd job, then run `brew uninstall sebdroid/tap/sand`"))
        #expect(install.contains("If you installed sand and Tart by hand before, remove them first with the uninstall lines under [By hand](#by-hand), because the launchd job runs `/usr/local/bin/sand` in place of Homebrew's"))
        #expect(install.contains("On macOS 26 or later, install sand with Homebrew") && install.contains("On macOS 15, "))
        #expect(!install.contains("DHCP") && !install.contains("defaults write"))
        #expect(try Self.section("Caveats").contains("](docs/sizing.md#a-host-that-boots-many-vms-a-day)"))
        #expect(try Self.readme().components(separatedBy: "brew trust").count == 3)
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

    // The README describes only runner types, github entries and script entries, and links the page that moves a config
    // off the older form once, as how-sand-works does where it says how a config is read. stopAfter appears only where
    // it is set on a runner type or listed as a runner type key, so the older stopAfter of an entry stays out.
    @Test func theREADMEShowsNoRunnersEntries() throws {
        let readme = try Self.readme()
        let agents = try Self.subsection("Agents of other CI systems")
        let keys = try #require(try Self.subsection("All config keys").components(separatedBy: "\n## ").first)
        let outside = readme.replacingOccurrences(of: agents, with: "").replacingOccurrences(of: keys, with: "")

        for block in Self.yamlBlocks(readme) {
            #expect(!block.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("runners:") }, "\(block)")
        }
        #expect(!readme.contains("provisioner") && !readme.contains("`runners`"))
        #expect(outside.count < readme.count && !outside.contains("stopAfter"))
        #expect(agents.contains("Set `stopAfter: 50` on the runner type"))
        #expect(!Self.yamlBlocks(agents).joined().contains("stopAfter"))
        #expect(readme.components(separatedBy: "](docs/moving-from-runners.md)").count == 2)
        let finding = try #require(try Self.page("docs/how-sand-works.md").components(separatedBy: "\n## Finding the config\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        #expect(finding.contains("](moving-from-runners.md)"))
        #expect(!FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("docs/runners-entries.md").path))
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
            if keys["runnerTypes"] == nil {
                text += try Yams.dump(object: ["runnerTypes": [exampleType]])
            }
            if keys["github"] == nil && keys["script"] == nil {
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

    @Test func everyYAMLExampleLoadsAndValidates() throws {
        let blocks = Self.yamlBlocks(try Self.readme())

        #expect(blocks.count >= 3)
        for block in blocks {
            let config = try Self.loadWithKeys(yaml: try Self.completed(block))
            #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty, "\(block)\n\(ConfigValidator().validate(config).map(\.message))")
        }
    }

    @Test func theRunnerTypesExampleIsValid() throws {
        let config = try Self.loadWithKeys(Self.runnerTypes)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
        #expect(config.github.allSatisfy { $0.clientId != nil && $0.appId == nil })
    }
}
