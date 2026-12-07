import Foundation
import Testing
@testable import sand

// The signed-in setup changes a real Mac's launchd state, so these checks only read the guide and the plist, run the
// guide's sed line on a copy, and pin the commands each behaviour depends on.
@Suite(.removesTemporaryFolders)
struct AgentSetupFilesTests {
    static let docs = HostSetupFilesTests.directory.deletingLastPathComponent()
    static let directory = docs.appendingPathComponent("signed-in-mac")
    static let plistName = "dev.sand.agent.plist"

    static func plist() throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent(plistName))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    static func guide() throws -> String {
        try HostSetupFilesTests.guide("signed-in-mac.md")
    }

    static func lines(ofBlocksIn text: String) -> [[String]] {
        HostSetupFilesTests.codeBlocks(text).map { Array($0.components(separatedBy: "\n").dropFirst()) }
    }

    static func block(containing text: String) throws -> [String] {
        try #require(lines(ofBlocksIn: try guide()).first { $0.contains { $0.contains(text) } }, "no block with \(text)")
    }

    // From the heading to the next heading of the same level.
    static func section(_ heading: String) throws -> String {
        try #require(try guide().components(separatedBy: "\n## \(heading)\n").dropFirst().first?.components(separatedBy: "\n## ").first, "no section \(heading)")
    }

    static func inOrder(_ lines: [String], _ fragments: [String]) -> Bool {
        HostSetupFilesTests.inOrder(lines, fragments)
    }

    static func chained(_ lines: [String], from first: String, to last: String) throws -> Bool {
        let start = try #require(lines.firstIndex { $0.contains(first) })
        let end = try #require(lines.firstIndex { $0.contains(last) })
        return start < end && lines[start..<end].allSatisfy { $0.hasSuffix(" &&") || $0.hasSuffix(" \\") }
    }

    // MARK: The agent's definition

    @Test func thePlistParses() async throws {
        let lint = try await HostSetupFilesTests.run("/usr/bin/plutil", ["-lint", Self.plistName], in: Self.directory)

        #expect(lint.status == 0, "\(lint.output)")
    }

    @Test func thePlistStartsSandAtLoginAndKeepsItRunningUnlessItFinished() throws {
        let plist = try Self.plist()
        let keepAlive = try #require(plist["KeepAlive"] as? [String: Any])

        #expect(plist["Label"] as? String == "dev.sand.agent")
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(keepAlive.count == 1 && keepAlive["SuccessfulExit"] as? Bool == false)
        #expect(plist["ThrottleInterval"] as? Int == 30)
    }

    @Test func thePlistIsAnAgentOfTheSignedInSessionThatLaunchdDoesNotThrottle() throws {
        let plist = try Self.plist()

        #expect(plist["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(plist["UserName"] == nil && plist["GroupName"] == nil)
    }

    // launchd waits ExitTimeOut between SIGTERM and SIGKILL, and sand gives up on its cleanup after 45 seconds.
    @Test func sandHasTimeToStopItsVMsBeforeLaunchdKillsIt() throws {
        let exitTimeOut = try #require(try Self.plist()["ExitTimeOut"] as? Int)

        #expect(exitTimeOut > 45)
    }

    // The PATH is how the agent finds a Tart from Homebrew, and Tart runs the first softnet on it, so the setuid one in
    // /usr/local/bin comes before Homebrew's, as the guide says.
    @Test func thePlistRunsSandItselfAndLogsWhereTheREADMESays() throws {
        let plist = try Self.plist()
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])

        #expect(plist["ProgramArguments"] as? [String] == ["@SAND@", "run", "@WATCH_CONFIG@", "--config", "@CONFIG@"])
        #expect(environment["SAND_LOG_FILE"] == "@HOME@/Library/Logs/sand.log")
        #expect(environment["HOME"] == "@HOME@")
        #expect(environment["PATH"]?.hasPrefix("@HOME@/.local/bin:/usr/local/bin:/opt/homebrew/bin:") == true)
        #expect(plist["StandardOutPath"] as? String == "@HOME@/Library/Logs/sand-launchd.log")
        #expect(plist["StandardErrorPath"] as? String == "@HOME@/Library/Logs/sand-launchd.log")
        #expect(try Self.guide().contains("The plist's `PATH` includes `/opt/homebrew/bin`, so sand finds the Tart that Homebrew installed. `/usr/local/bin` comes before it, so Tart runs the `softnet` from [Installing Softnet](guest-host-isolation.md#installing-softnet) and not Homebrew's"))
    }

    @Test func theGuideShowsThePlistAsItIs() throws {
        let plist = try String(contentsOf: Self.directory.appendingPathComponent(Self.plistName), encoding: .utf8)

        #expect(try Self.guide().contains("```xml\n\(plist)```\n"))
    }

    // A sand from before --watch-config would refuse the flag and exit, and launchd would start it again every 30 seconds.
    @Test func theGuidesSedLineFillsThePlistAndPassesWatchConfigOnlyWhenSandHasIt() async throws {
        let block = try Self.block(containing: "docs/signed-in-mac/dev.sand.agent.plist >")
        #expect(Self.inOrder(block, [
            "if \"$SAND\" run --help | grep -q -- --watch-config; then",
            "WATCH='s|@WATCH_CONFIG@|--watch-config|'",
            "else",
            "WATCH='/@WATCH_CONFIG@/d'",
            "fi",
            "sed -e \"$WATCH\" ",
        ]))
        let watches = block.compactMap { line in line.firstMatch(of: /^\s*WATCH='([^']+)'$/).map { String($0.1) } }
        let start = try #require(block.firstIndex { $0.contains("sed -e ") })
        let end = try #require(block.firstIndex { $0.contains(" > ~/Library/LaunchAgents/dev.sand.agent.plist") })
        let sed = block[start...end].map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").replacingOccurrences(of: "\\ ", with: "")
        let command = try #require(sed.components(separatedBy: " > ").first)

        #expect(watches.count == 2)
        let folder = try TemporaryFolders.make("agent-plist")
        let home = "/Users/some one"
        for (index, watch) in watches.enumerated() {
            let file = folder.appendingPathComponent("agent-\(index).plist")
            let script = "HOME='\(home)'\nCONFIG=\"$HOME/.config/sand/config.yml\"\nSAND=/opt/homebrew/bin/sand\nWATCH='\(watch)'\n\(command) > '\(file.path)'\n"
            let render = try await HostSetupFilesTests.run("/bin/zsh", ["-f", "-c", script], in: Self.docs.deletingLastPathComponent())
            #expect(render.status == 0, "\(render.output)")
            let lint = try await HostSetupFilesTests.run("/usr/bin/plutil", ["-lint", file.path], in: folder)
            let text = try String(contentsOf: file, encoding: .utf8)
            let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
            let flag = watch.hasPrefix("s|") ? ["--watch-config"] : []

            #expect(lint.status == 0, "\(lint.output)")
            #expect(plist["ProgramArguments"] as? [String] == ["/opt/homebrew/bin/sand", "run"] + flag + ["--config", "\(home)/.config/sand/config.yml"])
            #expect((plist["EnvironmentVariables"] as? [String: String])?["SAND_LOG_FILE"] == "\(home)/Library/Logs/sand.log")
            #expect(text.firstMatch(of: /@[A-Z_]+@/) == nil)
        }
    }

    // MARK: What the guide does to the Mac

    // A pasted block runs every line even after one fails, so each check has to stop the commands after it by itself.
    @Test func theGuideLoadsNothingAfterAFailedValidation() throws {
        let agent = try Self.block(containing: "launchctl bootstrap gui/$(id -u)")

        #expect(try Self.chained(agent, from: "\"$SAND\" validate --config \"$CONFIG\"", to: "launchctl bootstrap "), "\(agent)")
        #expect(Self.inOrder(agent, ["mkdir -p ~/Library/LaunchAgents\n", "\"$SAND\" validate --config \"$CONFIG\" &&", "sed -e ", "launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist"]))
    }

    // enable and disable leave a record in launchd's own list that no command removes, and it lasts across restarts.
    @Test func theGuideLoadsTheAgentIntoTheLoginSessionWithTodaysLaunchctlSubcommands() throws {
        let guide = try Self.guide()
        let launchctl = Self.lines(ofBlocksIn: guide).flatMap { $0 }.filter { $0.contains("launchctl ") }

        #expect(launchctl.count >= 8)
        #expect(launchctl.allSatisfy { $0.contains("gui/$(id -u)") }, "\(launchctl)")
        #expect(!launchctl.contains { $0.contains("sudo") || $0.contains("system") || $0.contains("kickstart -k") })
        #expect(guide.range(of: #"launchctl +(load|unload|start|stop|remove|submit|enable|disable)\b"#, options: .regularExpression) == nil)
    }

    @Test func theGuideHasAHeadingForEachThingYouDoWithTheAgent() throws {
        let guide = try Self.guide()
        for heading in ["Install and start the launch agent", "Status", "Logs", "Stop", "Drain to a stop", "Start", "Reload", "Upgrade", "Uninstall"] {
            #expect(guide.contains("\n## \(heading)\n"), "\(heading)")
        }

        let stop = try Self.section("Stop")
        #expect(Self.inOrder(stop.components(separatedBy: "\n"), [
            "launchctl bootout gui/$(id -u)/dev.sand.agent",
            "while launchctl print gui/$(id -u)/dev.sand.agent >/dev/null 2>&1; do sleep 2; done",
            "move the plist out of that folder",
        ]))

        // An agent whose sand exited 0 stays loaded and is not started again by KeepAlive, so start has to ask for a run.
        let start = try Self.section("Start")
        #expect(start.contains("launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist"))
        #expect(start.contains("launchctl kickstart gui/$(id -u)/dev.sand.agent\n"))

        let reload = try Self.section("Reload")
        #expect(Self.inOrder(reload.components(separatedBy: "\n"), [
            "> [!WARNING]",
            "check that sand was started with `--watch-config`",
            "SIGHUP stops it at once and the jobs it was running are lost",
            "launchctl kill SIGHUP gui/$(id -u)/dev.sand.agent",
            "a change to the plist needs a stop and then the block under Install and start the launch agent again",
        ]))

        let status = try Self.section("Status")
        #expect(status.contains("launchctl print gui/$(id -u)/dev.sand.agent\n"))
        #expect(status.contains("\"$SAND\" doctor --config \"$CONFIG\"\n"))

        let upgrade = try Self.section("Upgrade")
        #expect(Self.inOrder([upgrade], ["run the README's Install block with the other release", "Then reload", "If the warning under Reload applies", "install the agent again"]))

        let uninstall = try #require(Self.lines(ofBlocksIn: try Self.section("Uninstall")).first)
        #expect(uninstall.filter { !$0.isEmpty } == [
            "launchctl bootout gui/$(id -u)/dev.sand.agent",
            "rm ~/Library/LaunchAgents/dev.sand.agent.plist",
        ])
        #expect(try Self.section("Uninstall").contains("run the uninstall line at the end of the README's Install"))
    }

    // MARK: Draining to a stop

    static func stopRequest() -> String {
        let home = URL(fileURLWithPath: "/home-of-the-user")
        return OnDemandStateStore.defaultDirectory(home: home).appendingPathComponent(StopRequest.fileName).path
            .replacingOccurrences(of: home.path, with: "~")
    }

    // The guide deletes and checks the file where sand keeps the request, and the Files table names its folder.
    @Test func theRequestFileIsWhereSandKeepsIt() throws {
        let request = Self.stopRequest()

        #expect(try Self.section("Drain to a stop").contains("sand keeps the request in `\(request)`"))
        #expect(try Self.guide().contains("| Records of runners, and a request to drain to a stop | `\((request as NSString).deletingLastPathComponent)` |"))
    }

    // A loaded agent's sand waits after a drain to stop, and kickstart leaves a running sand alone, so only a fresh load
    // serves again. A sand that starts while the request is there drains at once, so the request goes first.
    @Test func startDeletesTheRequestADrainToStopLeftBeforeItLoadsTheAgent() throws {
        let start = try Self.section("Start")
        let blocks = Self.lines(ofBlocksIn: start)
        let load = try #require(blocks.first)
        let kickstart = try #require(blocks.dropFirst().first)

        #expect(load.filter { !$0.isEmpty } == ["rm -f \(Self.stopRequest())", "launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist"])
        #expect(kickstart.filter { !$0.isEmpty } == ["rm -f \(Self.stopRequest())", "launchctl kickstart gui/$(id -u)/dev.sand.agent"])
        #expect(start.contains("A sand that drained to a stop still runs, so `kickstart` leaves it serving nothing. Stop it and use the block above instead."))
    }

    @Test func statusDoesNotCallASandThatDrainedToAStopHealthy() throws {
        let status = try #require(Self.lines(ofBlocksIn: try Self.section("Status")).first)

        #expect(status.contains("test -e \(Self.stopRequest()) && echo \"sand drains to a stop or has drained to one, and serves nothing\""))
    }

    @Test func theGuideSaysHowToDrainTheAgentToAStop() throws {
        let section = try Self.section("Drain to a stop")
        let sources = Self.docs.deletingLastPathComponent().appendingPathComponent("Sources/sand")
        let serve = try String(contentsOf: sources.appendingPathComponent("Reload/ServeLoop.swift"), encoding: .utf8)
        let help = try String(contentsOf: sources.appendingPathComponent("Sand.swift"), encoding: .utf8)

        #expect(section.contains("\nlaunchctl kill SIGUSR1 gui/$(id -u)/dev.sand.agent\n"))
        #expect(section.contains("`drain to stop: done`") && serve.contains("logger.info(\"drain to stop: done; "))
        #expect(section.contains("waits, serving nothing, until you stop it as under Stop."))
        #expect(section.contains("After that, Start deletes the request sand kept and serves again."))
        #expect(section.contains("Only a sand whose `sand run --help` names SIGUSR1 can drain") && help.contains("SIGUSR1          drain to a stop"))
        #expect(section.contains("(../README.md#draining-to-a-stop)"))
    }

    // The agent itself needs no root; installing sand does, and that is the README's block.
    @Test func theGuideRunsSudoOnlyToRemoveAnOlderSetupAndTouchesNoKeychain() throws {
        let guide = try Self.guide()
        let blocks = Self.lines(ofBlocksIn: guide)
        let olderAgent = try Self.block(containing: "gui/$(id -u)/dev.sand.runner")
        let code = blocks.flatMap { $0 }
        let sudo = code.filter { $0.range(of: #"(^|[\s;&|(])sudo\b"#, options: .regularExpression) != nil }
        let writes = blocks.filter { $0 != olderAgent }.flatMap { $0 }
            .filter { $0.range(of: #"\b(install|mkdir|chmod|rm|mv|cp|ln|tee|sed)\b"#, options: .regularExpression) != nil }

        #expect(sudo == ["  sudo rm /Library/LaunchAgents/dev.sand.runner.plist"], "\(sudo)")
        #expect(!code.contains { $0.range(of: #"(^|[\s;&|(!])security +[a-z]"#, options: .regularExpression) != nil })
        #expect(writes.count >= 5)
        #expect(!writes.contains { $0.range(of: #"(^|[\s"'=>])/(usr|opt|Library|Applications)/"#, options: .regularExpression) != nil }, "\(writes)")
        #expect(guide.contains("as yourself, without `sudo` unless a command includes it"))
        #expect(guide.contains("so loading it needs no `sudo`. Installing sand by hand as the README does needs `sudo`, and so do shortening the DHCP lease for a busy host"))
        #expect(!guide.contains("DHCP lease line"))
        #expect(guide.contains("install Softnet with the steps under [Installing Softnet](guest-host-isolation.md#installing-softnet)"))
    }

    // Two copies of sand would each count on the Mac's two macOS VMs.
    @Test func theGuideChecksForAnotherSandBeforeItInstallsAnything() throws {
        let guide = try Self.guide()
        let check = try #require(guide.range(of: "  ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist\n"))
        let install = try #require(guide.range(of: "\n## Install and start the launch agent\n"))

        let olderAgent = try Self.block(containing: "gui/$(id -u)/dev.sand.runner")

        #expect(check.upperBound < install.lowerBound)
        #expect(guide.contains("If either file exists, remove that setup first."))
        #expect(guide.contains("so remove it with the commands under Uninstall there"))
        #expect(olderAgent.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } == [
            "launchctl bootout gui/$(id -u)/dev.sand.runner",
            "sudo rm /Library/LaunchAgents/dev.sand.runner.plist",
        ])
        #expect(try #require(guide.range(of: "sudo rm /Library/LaunchAgents/dev.sand.runner.plist")).upperBound < install.lowerBound)
    }

    // A sand still running from the Quick start holds the on-demand record, so the agent's sand would exit 78 and be
    // started again every 30 seconds.
    @Test func theGuideStopsTheQuickStartsSandBeforeItLoadsTheAgent() throws {
        let guide = try Self.guide()
        let stop = try #require(guide.range(of: "Stop any `sand run` that is still open in a Terminal window from the Quick start, with Control-C."))
        let install = try #require(guide.range(of: "\n## Install and start the launch agent\n"))

        #expect(stop.upperBound < install.lowerBound)
    }

    // sand and Tart come from the README's Install, whose three lines the guide repeats.
    @Test func theGuideReadsTheTemplateFromACloneAndInstallsWithTheREADMEsThreeLines() throws {
        let clone = try Self.block(containing: "git clone")

        #expect(try Self.block(containing: "brew trust").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } == HostSetupFilesTests.brewLines)
        #expect(clone.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } == ["git clone https://github.com/sebdroid/sand.git && cd sand"])
    }

    // sed reads & and | in a replacement as its own syntax, and < and > would break the plist's XML.
    @Test func theGuideNamesThePathCharactersTheSedLineCannotTake() throws {
        #expect(try Self.section("Install and start the launch agent")
            .contains("they write a broken plist if the path of your home folder or your config contains `&`, `|`, `<` or `>`"))
    }

    @Test func theGuideTailsTheLogsThePlistWrites() throws {
        let plist = try Self.plist()
        let log = try #require((plist["EnvironmentVariables"] as? [String: String])?["SAND_LOG_FILE"])
        let output = try #require(plist["StandardOutPath"] as? String)
        let tails = Self.lines(ofBlocksIn: try Self.section("Logs")).first?.filter { !$0.isEmpty }

        #expect(tails == [log, output].map { "tail -f " + $0.replacingOccurrences(of: "@HOME@", with: "~") })
    }

    // destroy refuses while sand runs, because the running sand holds the record of on-demand runners.
    @Test func theGuideStopsSandBeforeItDestroysWhatASignOutLeftBehind() throws {
        let signOut = try #require(try Self.section("Sign out and fast user switching").components(separatedBy: "\n").first { $0.hasPrefix("- **Sign out.**") })

        #expect(Self.inOrder([signOut], ["stop sand, run `\"$SAND\" destroy --config \"$CONFIG\"`", "start sand again", "sand has to be stopped first"]))
    }

    // sand looks there itself without --config; the README's Quick start puts the config and key there.
    @Test func theAgentReadsTheConfigTheQuickStartSavedAndSandFromTheREADMEsInstall() throws {
        let guide = try Self.guide()

        #expect(try Self.block(containing: "CONFIG=").filter { !$0.isEmpty } == ["CONFIG=~/.config/sand/config.yml", "SAND=/opt/homebrew/bin/sand"])
        #expect(guide.contains("After the README's install by hand, set `SAND=/usr/local/bin/sand` instead"))
        #expect(guide.contains("sand finds `~/.config/sand/config.yml` by itself"))
        #expect(!guide.contains("~/sand.yml"))
        #expect(guide.contains("by its full path, because the agent does not read your shell's profile"))
    }

    // The route without sudo writes only under the reader's home and installs nothing after a failed check.
    @Test func theRouteWithoutSudoInstallsNothingAfterAFailedChecksum() throws {
        let sand = try Self.block(containing: "install -m 755 sand-macos-arm64 ~/.local/bin/sand")

        #expect(try Self.chained(sand, from: "cd \"$(mktemp -d)\"", to: "install -m 755 sand-macos-arm64 ~/.local/bin/sand"), "\(sand)")
        #expect(Self.inOrder(sand, ["cd \"$(mktemp -d)\"", "/sand-macos-arm64\" &&", "shasum -a 256 -c -", "install -d ~/.local/bin", "install -m 755 sand-macos-arm64 "]))
        #expect(try Self.guide().contains("and set `SAND=~/.local/bin/sand` above"))
    }

    // MARK: Local network access

    // In testing, the agent's sand reached its VMs whatever the Local Network setting said, so the guide only says
    // what to look for, by the warning sand logs.
    @Test func theGuideNamesTheWarningSandLogsWhenItCannotReachAVM() throws {
        let sources = Self.docs.deletingLastPathComponent().appendingPathComponent("Sources/sand")
        let lifecycle = try String(contentsOf: sources.appendingPathComponent("VMLifecycle.swift"), encoding: .utf8)
        let section = try Self.section("The local network question")

        #expect(lifecycle.contains("logger.warning(\"SSH not ready after \\(maxRetries) attempts ("))
        #expect(lifecycle.contains("sshError=\\(sshErrorLabel)"))
        #expect(section.contains("`SSH not ready after`") && section.contains("`sshError`") && section.contains("`No route to host`"))
        #expect(section.contains("`vm.ssh.connectMaxRetries` tries (\(Config.SSH.defaultConnectMaxRetries) by default)"))
        #expect(section.contains("System Settings > Privacy & Security > Local Network"))
        #expect(!section.localizedCaseInsensitiveContains("allow"))
    }

    // MARK: Guides

    // In testing, the agent's sand reached its VMs whatever the local network alert said, so the headless page never says
    // that a launch agent needs that access.
    @Test func theREADMEAndTheHeadlessGuidePointToTheAgentPage() throws {
        let readme = try String(contentsOf: Self.docs.deletingLastPathComponent().appendingPathComponent("README.md"), encoding: .utf8)
        let section = try #require(readme.components(separatedBy: "\n## Setup guides\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        let headless = try String(contentsOf: Self.docs.appendingPathComponent("headless-mac.md"), encoding: .utf8)
        let fallback = try #require(headless.components(separatedBy: "\n## If the launchd job does not work\n").dropFirst().first?.components(separatedBy: "\n## ").first)

        #expect(section.contains("(docs/headless-mac.md)") && section.contains("(docs/signed-in-mac.md)"))
        #expect(fallback.contains("(signed-in-mac.md)"))
        #expect(fallback.contains("(signed-in-mac.md#the-local-network-question)"))
        #expect(fallback.contains("so treat it as a last resort") && fallback.contains("](https://github.com/openai/tart/blob/main/docs/faq.md#avoiding-the-local-network-permission-pop-up)"))
        #expect(try #require(headless.range(of: "\n## If the launchd job does not work\n")).upperBound < (try #require(headless.range(of: "\n## When nobody signs in\n"))).lowerBound)
        #expect(try Self.guide().contains("\n## The local network question\n"))
        #expect(!headless.contains("/Library/LaunchAgents"))
        #expect(headless.range(of: #"(launch agents?|the agent)[^.]*(need|approve)[^.]*local network"#, options: [.regularExpression, .caseInsensitive]) == nil)
        #expect(headless.range(of: #"local network[^.]*(unlike|than) a launch agent"#, options: [.regularExpression, .caseInsensitive]) == nil)
        #expect(headless.contains("macOS never asks a launchd daemon about local network access."))
    }
}
