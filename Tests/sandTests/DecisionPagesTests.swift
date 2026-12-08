import Foundation
import Testing
@testable import sand

struct DecisionPagesTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let isolation = "docs/guest-host-isolation.md"
    private static let pages = [isolation, "docs/notes/guest-host-isolation.md", "docs/sizing.md", "docs/notes/sizing-measurements.md"]

    private static func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func quoted(_ rules: [String]) -> String {
        "[" + rules.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }

    // GitHub's heading anchors: lowercase, punctuation other than hyphens and underscores dropped, spaces as hyphens.
    private static func anchors(_ markdown: String) -> Set<String> {
        Set(markdown.components(separatedBy: "\n").filter { $0.hasPrefix("#") }.map { line in
            let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
            return String(title.compactMap { $0 == " " ? "-" : ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : nil })
        })
    }

    private static func section(_ heading: String, of path: String) throws -> String {
        let text = try read(path)
        let level = String(heading.prefix { $0 == "#" })
        let body = try #require(text.components(separatedBy: "\n\(heading)\n").dropFirst().first, "no \(heading) in \(path)")
        return body.components(separatedBy: "\n\(level) ").first ?? body
    }

    // A guest that presents another host key keeps its job, and launchd starts a killed sand again, both of which a
    // reader would not predict, so each page says it where the reader acts.
    @Test func thePagesSayWhenAHostKeyMismatchRemovesAVMAndWhatALaunchctlKillDoes() throws {
        let removed = "A VM that presents another host key during a job gets no new connection from sand, and is removed once GitHub lets its runner go, not at once."
        #expect(try Self.section("### SSH host keys and logins", of: "README.md").contains(removed))
        #expect(try Self.section("### What it does not close", of: "docs/how-sand-works.md").contains("When that happens during a job, sand opens no new connection to the VM, but removes it only once GitHub lets its runner go."))
        #expect(try Self.section("## Stop and restart", of: "docs/headless-mac.md").contains("A SIGTERM sent with `launchctl kill` instead restarts sand, because under the job's `KeepAlive` launchd starts it again whatever its exit status."))
        let plist = try HostSetupFilesTests.Script("dev.sand.runner.plist").lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let keepAlive = try #require(plist.firstIndex(of: "<key>KeepAlive</key>"))
        #expect(plist[keepAlive + 1] == "<true/>")
    }

    @Test func whyRubyGoesToItsFixedPathHasItsSourcesInTheReferences() throws {
        let guest = try Self.section("### How a VM uses it", of: "docs/how-sand-works.md")
        #expect(guest.contains("GitHub's builds have that path compiled in and `ruby/setup-ruby` on macOS looks only there"))
        let references = try Self.section("## References", of: "docs/how-sand-works.md")
        for source in [
            "https://github.com/ruby/ruby-builder/blob/master/.github/workflows/build.yml",
            "https://github.com/ruby/setup-ruby/blob/master/common.js",
        ] {
            #expect(references.contains("](\(source))"), "\(source)")
        }
    }

    @Test func theIsolationGuideShowsTheBuiltInRulesAsSandPassesThem() throws {
        let guide = try Self.read(Self.isolation)
        let block = "```yaml\nsoftnetBlock: \(Self.quoted(SoftnetHostBlock.block))\nsoftnetAllow: \(Self.quoted(SoftnetHostBlock.allow))\n```\n"
        #expect(guide.contains(block))
    }

    @Test func theIsolationGuidesWayToOpenOnePortWorksAndItsPortlessAllowIsWarnedAbout() throws {
        let guide = try Self.read(Self.isolation)
        let port = "out proto tcp @host port 8080"
        #expect(guide.contains("softnetAllow: [\"\(port)\"]"))
        #expect(guide.contains("A TCP or UDP allow on `@host` without a port, or with every port, opens nothing, and `sand validate` warns about it."))

        func run(_ allow: [String]) -> Config.RunOptions {
            Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true, softnetAllow: allow)
        }
        #expect(SoftnetHostBlock.ineffectiveAllows(run([port])).isEmpty)
        #expect(SoftnetHostBlock.lists(for: run([port])).allow == SoftnetHostBlock.allow + [port])
        let portless = ["out proto tcp @host", "out proto udp @host", "out proto tcp @host port 1:65535"]
        #expect(SoftnetHostBlock.ineffectiveAllows(run(portless)) == portless)
    }

    // A pasted block runs every line even after one fails, so each check has to stop the commands after it by itself.
    // The release and checksum are the setup script's, so both routes install the same Softnet. The README holds the one
    // copy of the block, and the hardening page sends the reader there.
    @Test func theREADMEInstallsTheSetupScriptsSoftnetOnlyAfterItsChecksum() throws {
        let readme = try Self.read("README.md")
        let section = try #require(readme.components(separatedBy: "\n### Softnet\n").dropFirst().first?.components(separatedBy: "\n## ").first?.components(separatedBy: "\n### ").first)
        let block = try #require(HostSetupFilesTests.codeBlocks(section).first { $0.contains("softnet.tar.gz") }).components(separatedBy: "\n")
        let isolation = try Self.read(Self.isolation)
        #expect(!isolation.contains("softnet.tar.gz"))
        #expect(try Self.section("## Installing Softnet", of: Self.isolation).contains("with the block under [Softnet](../README.md#softnet) in the README"))
        let bootstrap = try HostSetupFilesTests.Script("sand-host-bootstrap.sh")
        let version = try #require(bootstrap.lines.first { $0.hasPrefix("softnet_version=") }?.dropFirst("softnet_version=".count))
        let sha = try #require(bootstrap.lines.first { $0.hasPrefix("softnet_sha256=") }?.dropFirst("softnet_sha256=".count))
        let start = try #require(block.firstIndex { $0.contains("cd \"$(mktemp -d)\"") })
        let end = try #require(block.firstIndex { $0.contains("sudo install -m 4755 ") })

        #expect(start < end && block[start..<end].allSatisfy { $0.hasSuffix(" &&") }, "\(block)")
        #expect(HostSetupFilesTests.inOrder(block, [
            "https://github.com/openai/softnet/releases/download/\(version)/softnet.tar.gz &&",
            "echo \"\(sha)  softnet.tar.gz\" | shasum -a 256 -c - &&", "tar -xzf ",
            "sudo install -m 4755 -o root -g wheel softnet /usr/local/bin/softnet",
        ]))
    }

    @Test func theSizingGuideShowsTartsRefusalsWithTheKeySandNamesForEach() throws {
        let guide = try Self.read("docs/sizing.md")
        let refusals = [
            ("Error: LessThanMinimalResourcesError: VM should have 4294967296 bytes of memory at minimum (requested 3221225472)", "vm.hardware.ramGb"),
            ("Error: LessThanMinimalResourcesError: VM should have 2 CPU cores at minimum (requested 1)", "vm.hardware.cpuCores"),
            ("new disk size of 10 GB should be larger than the current disk size of 20 GB", "vm.diskSizeGb"),
        ]
        #expect(guide.contains("```text\n" + refusals.map { $0.0 + "\n" }.joined() + "```\n"))
        for (message, key) in refusals {
            let error = ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: message + "\n", command: ["tart", "set", "vm"])
            #expect(TartSizeRefusal(error)?.key == key, "\(message)")
        }
        #expect(guide.contains("`tart refuses vm.hardware.ramGb: \"<Tart's message>\"`"))
    }

    @Test(arguments: pages + ["README.md", "docs/signed-in-mac.md", "docs/headless-mac.md", "docs/unattended-install.md", "docs/key-stores.md", "docs/how-sand-works.md", "docs/moving-from-runners.md"])
    func everyLinkToThisRepositoryLeadsToAFileAndHeadingThatExist(_ page: String) throws {
        let markdown = try Self.read(page)
        let directory = Self.root.appendingPathComponent(page).deletingLastPathComponent()
        let regex = try NSRegularExpression(pattern: #"\]\(([^)\s]+)\)"#)
        let targets = regex.matches(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)).compactMap {
            Range($0.range(at: 1), in: markdown).map { String(markdown[$0]) }
        }.filter { !$0.hasPrefix("http") }
        #expect(!targets.isEmpty)
        for target in targets {
            let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let file = parts[0].isEmpty ? Self.root.appendingPathComponent(page) : directory.appendingPathComponent(parts[0]).standardizedFileURL
            #expect(FileManager.default.fileExists(atPath: file.path), "\(page): \(target)")
            if parts.count == 2, let text = try? String(contentsOf: file, encoding: .utf8) {
                #expect(Self.anchors(text).contains(parts[1]), "\(page): \(target)")
            }
        }
    }

    @Test func eachDecisionPageLinksItsNotesOnceAndTheNotesLinkBack() throws {
        for (page, notes) in [(Self.isolation, "notes/guest-host-isolation.md"), ("docs/sizing.md", "notes/sizing-measurements.md")] {
            let text = try Self.read(page)
            #expect(text.components(separatedBy: "](\(notes))").count == 2, "\(page)")
            let back = "](../" + (page as NSString).lastPathComponent
            #expect(try Self.read("docs/" + notes).contains(back), "\(notes)")
        }
        #expect(try Self.read(Self.isolation).contains("](unattended-install.md#blocking-guests-from-the-metadata-address)"))
    }

    // No page is left at docs/ec2-mac.md, and GitHub does not redirect a renamed file, so a link or path that names it
    // leads nowhere.
    @Test func noPageNamesTheUnattendedInstallsOldPath() throws {
        #expect(!FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("docs/ec2-mac.md").path))
        #expect(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("docs/unattended-install.md").path))
        let files = try #require(FileManager.default.enumerator(at: Self.root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
        var pages: [String] = []
        for case let file as URL in files where file.pathExtension == "md" {
            let page = String(file.resolvingSymlinksInPath().path.dropFirst(Self.root.resolvingSymlinksInPath().path.count + 1))
            pages.append(page)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("ec2-mac.md"), "\(page)")
        }

        #expect(Set(["README.md", "AGENTS.md", "docs/headless-mac.md", "docs/notes/guest-host-isolation.md"]).isSubset(of: pages), "\(pages)")
    }
}
