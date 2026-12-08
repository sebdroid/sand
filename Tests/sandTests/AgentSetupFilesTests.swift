import Foundation
import Testing
@testable import sand

// The signed-in setup changes a real Mac's launchd state, so these checks only read the README's route, the guide and
// the plist, fill a copy of the plist and run the route's checks on it, and pin the commands each behaviour depends on.
@Suite(.removesTemporaryFolders)
struct AgentSetupFilesTests {
    static let docs = HostSetupFilesTests.directory.deletingLastPathComponent()
    static let directory = docs.appendingPathComponent("signed-in-mac")
    static let plistName = "dev.sand.agent.plist"
    static let download = "https://raw.githubusercontent.com/sebdroid/sand/main/docs/signed-in-mac/dev.sand.agent.plist"

    static func plist() throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent(plistName))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    static func template() throws -> String {
        try String(contentsOf: directory.appendingPathComponent(plistName), encoding: .utf8)
    }

    static func guide() throws -> String {
        try HostSetupFilesTests.guide("signed-in-mac.md")
    }

    static func route() throws -> String {
        try HostSetupFilesTests.readmeRoute("Start when you sign in")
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

    // The template filled in as its first comment says: the home in place of /Users/@USER@, then the name.
    static func filled(user: String, home: String) throws -> String {
        try template().replacingOccurrences(of: "/Users/@USER@", with: home).replacingOccurrences(of: "@USER@", with: user)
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
    // /usr/local/bin comes before Homebrew's, as the guide says. sand itself is Homebrew's link, which the only
    // release's --watch-config reloads.
    @Test func thePlistRunsSandItselfAndLogsWhereTheREADMESays() throws {
        let plist = try Self.plist()
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])

        #expect(plist["ProgramArguments"] as? [String] == ["/opt/homebrew/bin/sand", "run", "--watch-config"])
        #expect(environment["SAND_LOG_FILE"] == "/Users/@USER@/Library/Logs/sand.log")
        #expect(environment["HOME"] == "/Users/@USER@")
        #expect(environment["PATH"]?.hasPrefix("/Users/@USER@/.local/bin:/usr/local/bin:/opt/homebrew/bin:") == true)
        #expect(plist["StandardOutPath"] as? String == "/Users/@USER@/Library/Logs/sand-launchd.log")
        #expect(plist["StandardErrorPath"] as? String == "/Users/@USER@/Library/Logs/sand-launchd.log")
        #expect(try Self.guide().contains("The plist's `PATH` includes `/opt/homebrew/bin`, so sand finds the Tart that Homebrew installed. `/usr/local/bin` comes before it, so Tart runs the `softnet` installed as under [Softnet](../README.md#softnet) in the README, and not Homebrew's"))
    }

    @Test func theGuideShowsThePlistAsItIs() throws {
        #expect(try Self.guide().contains("```xml\n\(try Self.template())```\n"))
    }

    // A reader fills in one name, and only in home paths and the comment that says so, so the comment's rule for a
    // home outside /Users covers every other place. The comment stays a true instruction once the name is in it.
    @Test func theTemplateNamesOnlyTheUserWhoSignsIn() throws {
        let text = try Self.template()
        let comment = try #require(text.components(separatedBy: "<!--").dropFirst().first?.components(separatedBy: "-->").first)
        let prose = comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let body = text.components(separatedBy: "-->").dropFirst().joined(separator: "-->")

        #expect(text.matches(of: /@[A-Z_]+@/).map { String($0.0) }.allSatisfy { $0 == "@USER@" })
        #expect(text.components(separatedBy: "@USER@").count > 2)
        #expect(prose.contains("Replace @USER@ with the short name of the user who signs in and runs sand, everywhere in this file."))
        #expect(prose.contains("If that user's home folder is not in /Users, write the whole home folder wherever a path below starts with /Users/."))
        #expect(prose.contains("Their own sign-in unlocks their login keychain, which Tart needs."))
        #expect(body.components(separatedBy: "@USER@").count == body.components(separatedBy: "/Users/@USER@").count)
    }

    // Each comment sits above the key it is about, so a key's value is always on the line after it.
    @Test func theTemplateSaysWhatEachPartIsFor() throws {
        let lines = try Self.template().components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func comment(above key: String) throws -> String {
            let index = try #require(lines.firstIndex(of: "<key>\(key)</key>"), "\(key)")
            return lines[index - 1]
        }

        for (index, line) in lines.enumerated() where line.hasPrefix("<key>") {
            #expect(!lines[index + 1].hasPrefix("<!--"), "\(line)")
        }
        #expect(try comment(above: "ProgramArguments") == "<!-- sand where Homebrew links it. After the install by hand, write /usr/local/bin/sand in its place. -->")
        #expect(try comment(above: "WorkingDirectory").contains("sand runs sand.yml here if it is there, otherwise .config/sand/config.yml."))
        #expect(try comment(above: "PATH").contains("/usr/local/bin comes before /opt/homebrew/bin, so Tart runs the softnet there, which has the setuid bit"))
        #expect(try comment(above: "RunAtLoad").contains("launchd starts sand at every sign-in, and again when it exits with an error, at most once every 30 seconds."))
        #expect(try comment(above: "ExitTimeOut").contains("60 seconds"))
        #expect(try comment(above: "StandardOutPath").contains("What sand prints before its log is open"))
    }

    // The README's checks run on a copy filled in as the route says: once in /Users and once for a home elsewhere.
    @Test func aFilledInCopyIsAValidPlistWithItsPathsUnderTheUsersHome() async throws {
        let checks = HostSetupFilesTests.commands(try Self.route()).filter { $0.hasSuffix(" ~/dev.sand.agent.plist") }
        let folder = try TemporaryFolders.make("agent-plist")
        #expect(checks == [
            "grep -c @USER@ ~/dev.sand.agent.plist",
            "plutil -extract ProgramArguments.0 raw ~/dev.sand.agent.plist",
            "plutil -extract WorkingDirectory raw ~/dev.sand.agent.plist",
            "plutil -lint ~/dev.sand.agent.plist",
        ])
        func outputs(_ file: URL) async throws -> [String] {
            var outputs: [String] = []
            for check in checks {
                let command = check.replacingOccurrences(of: "~/dev.sand.agent.plist", with: "'\(file.path)'")
                outputs.append(try await HostSetupFilesTests.run("/bin/zsh", ["-f", "-c", command], in: folder).output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return outputs
        }

        for (index, home) in ["/Users/alex", "/Volumes/Home/alex"].enumerated() {
            let file = folder.appendingPathComponent("agent-\(index).plist")
            try Self.filled(user: "alex", home: home).write(to: file, atomically: true, encoding: .utf8)
            let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
            let environment = try #require(plist["EnvironmentVariables"] as? [String: String])
            let results = try await outputs(file)

            #expect(results.count == 4 && results[0] == "0" && results[1] == "/opt/homebrew/bin/sand" && results[2] == home && results[3].hasSuffix(": OK"), "\(results)")
            #expect(plist["WorkingDirectory"] as? String == home && environment["HOME"] == home)
            #expect(environment["SAND_LOG_FILE"] == "\(home)/Library/Logs/sand.log")
            #expect(environment["PATH"]?.hasPrefix("\(home)/.local/bin:/usr/local/bin:") == true)
            #expect(plist["StandardOutPath"] as? String == "\(home)/Library/Logs/sand-launchd.log")
            #expect(plist["StandardErrorPath"] as? String == "\(home)/Library/Logs/sand-launchd.log")
            #expect(try String(contentsOf: file, encoding: .utf8).firstMatch(of: /@[A-Z_]+@/) == nil)
        }

        let unfilled = folder.appendingPathComponent("unfilled.plist")
        try Self.template().write(to: unfilled, atomically: true, encoding: .utf8)
        #expect(try await outputs(unfilled).first != "0")
    }

    // MARK: The README's route

    // A reader types these commands by hand, so each is one short command, nothing depends on a variable that a new
    // shell would have lost, also in the commands the prose gives, the file comes from main without a clone, and how a
    // reader edits it is theirs. launchd's gui domain needs the user's number, which $(id -u) gives.
    @Test func theREADMEsSignInRouteHasNoShellVariableNoCloneAndNoEditor() throws {
        let route = try Self.route()
        let lines = HostSetupFilesTests.commands(route)
        let spans = route.components(separatedBy: "```").enumerated().filter { $0.offset % 2 == 0 }.flatMap { $0.element.matches(of: /`([^`\n]+)`/).map { String($0.1) } }

        #expect(lines.count > 10)
        #expect(spans.contains("launchctl bootout gui/$(id -u)/dev.sand.agent"), "\(spans)")
        for line in lines + spans {
            let rest = line.replacingOccurrences(of: "$(id -u)", with: "")
            #expect(!rest.contains("$") && !rest.contains("<<") && rest.firstMatch(of: /^[A-Za-z_][A-Za-z0-9_]*=/) == nil, "\(line)")
            #expect(line.firstMatch(of: /^(nano|pico|vim?|emacs|ed|open|code|git)( |$)/) == nil, "\(line)")
        }
        for line in lines {
            #expect(line.count <= 100 || line == "curl -fO \(Self.download)", "\(line)")
        }
        #expect(!route.contains("TextEdit") && !route.contains("git clone"))
    }

    // The route checks for another sand, stops the Quick start's, then checks the file before it loads it, and checks
    // the agent and the host once it has started.
    @Test func theREADMEChecksTheAgentsFileBeforeItLoadsItAndTheAgentOnceItStarted() throws {
        let route = try Self.route()

        #expect(HostSetupFilesTests.commands(route) == [
            "ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist",
            "cd ~",
            "curl -fO \(Self.download)",
            "grep -c @USER@ ~/dev.sand.agent.plist",
            "plutil -extract ProgramArguments.0 raw ~/dev.sand.agent.plist",
            "plutil -extract WorkingDirectory raw ~/dev.sand.agent.plist",
            "plutil -lint ~/dev.sand.agent.plist",
            "mkdir -p ~/Library/LaunchAgents",
            "mv ~/dev.sand.agent.plist ~/Library/LaunchAgents/",
            "launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.sand.agent.plist",
            "launchctl print gui/$(id -u)/dev.sand.agent | grep -E 'state =|last exit code'",
            "tail -n 20 ~/Library/Logs/sand-launchd.log",
            "grep 'running config /' ~/Library/Logs/sand.log | tail -n 1",
            "sand doctor --config ~/.config/sand/config.yml",
        ])
        #expect(route.contains("Open `~/dev.sand.agent.plist` in a text editor and put your short user name, which `id -un` prints, in place of every `@USER@`, the one in its first comment too. After the install by hand, also put `/usr/local/bin/sand` in place of `/opt/homebrew/bin/sand`."))
        #expect(route.contains("The first line must print `0`, the second the same as `command -v sand`, the third your home folder, such as `/Users/you`, and the fourth must end in `OK`:"))
        #expect(route.contains("Take it out with `launchctl bootout gui/$(id -u)/dev.sand.agent`, fix the file in `~/Library/LaunchAgents`, and run the `launchctl bootstrap` line again."))
        #expect(route.contains("If `sand.log` names `sand.yml` in your home folder, which an older setup may have left, sand runs that file, so put `~/sand.yml` in place of `~/.config/sand/config.yml`:\n"))

        // A loaded agent keeps its label, so bootstrap fails until the one set up before is stopped.
        let stopOld = try #require(route.range(of: "If you set up this agent before, stop it first, as under [Stop](docs/signed-in-mac.md#stop)."))
        let move = try #require(route.range(of: "\nmv ~/dev.sand.agent.plist ~/Library/LaunchAgents/\n"))
        #expect(stopOld.upperBound < move.lowerBound)
    }

    // The keychain is why a shared account takes this route, and signing out is what it cannot get past.
    @Test func theREADMEsSignInRouteSaysWhyToChooseItAndWhatItCannotDo() throws {
        let route = try Self.route()

        #expect(route.contains("Your own sign-in unlocks your login keychain, which Tart needs, so this route needs no launch script, and the account can be one that is also used for other things."))
        #expect(route.contains("sand runs only while you are signed in"))
        #expect(route.contains("after [Install](#install) and the [Quick start](#quick-start)"))
        #expect(route.contains("If a runner type sets `vm.run.softnet`, install Softnet first, as under [Softnet](#softnet)."))
    }

    // The guide's Status is the README's checks, word for word, so a reader who checks the agent later types the same
    // and reads the same healthy output.
    @Test func theREADMEsChecksAreTheGuidesStatusChecks() throws {
        let route = try Self.route()
        func checks(_ text: String) -> [String] {
            HostSetupFilesTests.commands(text).filter {
                $0.contains("launchctl print") || $0.contains("sand-launchd.log") || $0.contains("running config") || $0.contains("sand doctor")
            }
        }
        let status = try Self.section("Status")
        let healthy = "A healthy agent shows `state = running` and `last exit code = (never exited)`, its `sand-launchd.log` is empty or repeats no line, and `sand.log` names the config that sand runs."

        #expect(checks(route).count == 4, "\(checks(route))")
        #expect(checks(route) == checks(status), "\(checks(status))")
        #expect(route.contains(healthy) && status.contains(healthy))
        #expect(HostSetupFilesTests.commands(route).first == (try Self.block(containing: "ls /Library/LaunchDaemons/")).first)
    }

    // sand.log is never rotated and other lines mention the running config too, so the check prints only the last line
    // that names one, from a log of several starts.
    @Test func theRunningConfigCheckPrintsTheConfigSandRunsNow() async throws {
        let check = try #require(HostSetupFilesTests.commands(try Self.route()).first { $0.contains("running config") })
        let folder = try TemporaryFolders.make("agent-log")
        let log = folder.appendingPathComponent("sand.log")
        let program = "/opt/homebrew/bin/sand"
        let config = "/Users/alex/.config/sand/config.yml"
        let first = Run.runningConfigLine(ConfigSnapshot(path: "/Users/alex/sand.yml", data: Data("first".utf8)), program: program)
        let now = Run.runningConfigLine(ConfigSnapshot(path: config, data: Data("second".utf8)), program: program, inPlace: true)
        try [
            "[info] sand \(first)",
            "[warning] sand config file \(config) is missing; keeping the running config",
            "[info] sand \(now)",
            "[info] sand reload: waiting for the tool cache build of macos, which the new config still wants as it is; the running config serves until it ends (1m), then the drain begins; send SIGHUP to cancel the build and drain now",
            "[info] sand \(config) is back to the running config",
        ].map { "2026-02-01T00:00:00Z \($0)\n" }.joined().write(to: log, atomically: true, encoding: .utf8)

        let output = try await HostSetupFilesTests.run("/bin/zsh", ["-f", "-c", check.replacingOccurrences(of: "~/Library/Logs/sand.log", with: "'\(log.path)'")], in: folder)

        #expect(output.output == "2026-02-01T00:00:00Z [info] sand \(now)\n", "\(output.output)")
    }

    // MARK: What the guide does to the Mac

    // enable and disable leave a record in launchd's own list that no command removes, and it lasts across restarts.
    @Test func theGuideLoadsTheAgentIntoTheLoginSessionWithTodaysLaunchctlSubcommands() throws {
        let guide = try Self.guide()
        let route = try Self.route()
        let launchctl = (Self.lines(ofBlocksIn: guide).flatMap { $0 } + HostSetupFilesTests.commands(route)).filter { $0.contains("launchctl ") }

        #expect(launchctl.count >= 10)
        #expect(launchctl.allSatisfy { $0.contains("gui/$(id -u)") }, "\(launchctl)")
        #expect(!launchctl.contains { $0.contains("sudo") || $0.contains("system") || $0.contains("kickstart -k") })
        for text in [guide, route] {
            #expect(text.range(of: #"launchctl +(load|unload|start|stop|remove|submit|enable|disable)\b"#, options: .regularExpression) == nil)
        }
    }

    @Test func theGuideHasAHeadingForEachThingYouDoWithTheAgent() throws {
        let guide = try Self.guide()
        for heading in ["The launch agent's file", "An older setup on this Mac", "Status", "Logs", "Stop", "Drain to a stop", "Start", "Reload", "Upgrade", "Uninstall"] {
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
            "launchd does not read a loaded plist again, so after a change to the plist, stop sand and start it again, as under Stop and Start.",
        ]))

        let status = try Self.section("Status")
        #expect(status.contains("\nlaunchctl print gui/$(id -u)/dev.sand.agent | grep -E 'state =|last exit code'\n"))
        #expect(status.contains("\nsand doctor --config ~/.config/sand/config.yml\n"))

        let upgrade = try Self.section("Upgrade")
        #expect(Self.inOrder([upgrade], ["run the README's Install block with the other release", "Then reload", "If the warning under Reload applies", "stop sand while it is idle and start it again instead, as under Stop and Start", "if you took `--watch-config` out of the plist, put it back first"]))

        let uninstall = try #require(Self.lines(ofBlocksIn: try Self.section("Uninstall")).first)
        #expect(uninstall.filter { !$0.isEmpty } == [
            "launchctl bootout gui/$(id -u)/dev.sand.agent",
            "rm ~/Library/LaunchAgents/dev.sand.agent.plist",
        ])
        #expect(try Self.section("Uninstall").contains("run the uninstall line under [By hand](../README.md#by-hand) in the README"))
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

    // The agent itself needs no root; installing sand does, and that is the README's block. Nothing the route or the
    // guide writes is outside the home, except removing an older setup.
    @Test func theGuideRunsSudoOnlyToRemoveAnOlderSetupAndTouchesNoKeychain() throws {
        let guide = try Self.guide()
        let route = HostSetupFilesTests.commands(try Self.route())
        let olderAgent = try Self.block(containing: "gui/$(id -u)/dev.sand.runner")
        let code = HostSetupFilesTests.commands(guide) + route
        let sudo = code.filter { $0.range(of: #"(^|[\s;&|(])sudo\b"#, options: .regularExpression) != nil }
        let writes = code.filter { !olderAgent.contains($0) }
            .filter { $0.range(of: #"\b(install|mkdir|chmod|rm|mv|cp|ln|tee|sed)\b"#, options: .regularExpression) != nil }

        #expect(sudo == ["sudo rm /Library/LaunchAgents/dev.sand.runner.plist"], "\(sudo)")
        #expect(!code.contains { $0.range(of: #"(^|[\s;&|(!])security +[a-z]"#, options: .regularExpression) != nil })
        #expect(writes.count >= 5)
        #expect(!writes.contains { $0.range(of: #"(^|[\s"'=>])/(usr|opt|Library|Applications)/"#, options: .regularExpression) != nil }, "\(writes)")
        #expect(guide.contains("as yourself, in Terminal at the Mac's screen, without `sudo` unless a command includes it"))
        #expect(guide.contains("so loading it needs no `sudo`. Installing sand by hand as the README does needs `sudo`, and so do shortening the DHCP lease for a busy host"))
        #expect(!guide.contains("DHCP lease line"))
    }

    // Two copies of sand would each count on the Mac's two macOS VMs, so the route looks for another before it
    // downloads anything, and the guide says how to remove each.
    @Test func theRouteChecksForAnotherSandBeforeItInstallsAnything() throws {
        let route = try Self.route()
        let lines = HostSetupFilesTests.commands(route)
        let older = try Self.section("An older setup on this Mac")
        let olderAgent = try Self.block(containing: "gui/$(id -u)/dev.sand.runner")

        #expect(lines.first == "ls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist")
        #expect(route.contains("If either file exists, remove that setup first, as under [An older setup on this Mac](docs/signed-in-mac.md#an-older-setup-on-this-mac)."))
        #expect(older.contains("\nls /Library/LaunchDaemons/dev.sand.runner.plist /Library/LaunchAgents/dev.sand.runner.plist\n"))
        #expect(older.contains("so remove it with the commands under [Uninstall](headless-mac.md#uninstall) in the headless guide"))
        #expect(olderAgent.filter { !$0.isEmpty } == [
            "launchctl bootout gui/$(id -u)/dev.sand.runner",
            "sudo rm /Library/LaunchAgents/dev.sand.runner.plist",
        ])
        #expect(older.contains("launchctl bootout gui/$(id -u)/dev.sand.runner"))
        #expect(older.contains("If you set up `dev.sand.agent` before, from this page or an older form of it, stop it as under [Stop](#stop) before you load its new file."))
    }

    // A sand still running from the Quick start holds the on-demand record, so the agent's sand would exit 78 and be
    // started again every 30 seconds.
    @Test func theRouteStopsTheQuickStartsSandBeforeItLoadsTheAgent() throws {
        let route = try Self.route()
        let stop = try #require(route.range(of: "If the Quick start's `sand run` still runs in a Terminal window, stop it with Control-C"))
        let load = try #require(route.range(of: "\nlaunchctl bootstrap gui/$(id -u) "))

        #expect(stop.upperBound < load.lowerBound)
    }

    // sand and Tart come from the README's Install, which the route follows, and the agent's file comes from main, as
    // the job's files do, so neither page repeats the install or clones the repository.
    @Test func theRouteDownloadsTheTemplateFromMainAndInstallsAsTheREADMEDoes() throws {
        let guide = try Self.guide()
        let route = HostSetupFilesTests.commands(try Self.route())
        let downloads = route.filter { $0.contains("raw.githubusercontent.com") }

        #expect(downloads == ["curl -fO \(Self.download)"])
        #expect(Self.download.hasSuffix("/main/docs/signed-in-mac/\(Self.plistName)"))
        let commands = guide.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(!commands.contains { $0.hasPrefix("brew trust") || $0.hasPrefix("brew install") } && !guide.contains("sand-macos-arm64"))
        #expect(guide.range(of: "clone", options: .caseInsensitive) == nil && !guide.contains("repository's folder"))
        #expect(guide.contains("The route under [Start when you sign in](../README.md#start-when-you-sign-in) in the README downloads this file, `docs/signed-in-mac/dev.sand.agent.plist`, and has you put your user name in it:"))
    }

    @Test func theGuideTailsTheLogsThePlistWrites() throws {
        let plist = try Self.plist()
        let log = try #require((plist["EnvironmentVariables"] as? [String: String])?["SAND_LOG_FILE"])
        let output = try #require(plist["StandardOutPath"] as? String)
        let tails = Self.lines(ofBlocksIn: try Self.section("Logs")).first?.filter { !$0.isEmpty }

        #expect(tails == [log, output].map { "tail -f " + $0.replacingOccurrences(of: "/Users/@USER@", with: "~") })
    }

    // destroy refuses while sand runs, because the running sand holds the record of on-demand runners.
    @Test func theGuideStopsSandBeforeItDestroysWhatASignOutLeftBehind() throws {
        let signOut = try #require(try Self.section("Sign out and fast user switching").components(separatedBy: "\n").first { $0.hasPrefix("- **Sign out.**") })

        #expect(Self.inOrder([signOut], ["stop sand, run `sand destroy --config ~/.config/sand/config.yml`", "start sand again", "sand has to be stopped first"]))
    }

    // Without --config, sand looks in its working folder and then in ~/.config/sand, so an agent that runs in the home
    // finds the config the Quick start saved, as sand run in Terminal does.
    @Test func theAgentReadsTheConfigTheQuickStartSavedFromItsHome() throws {
        let guide = try Self.guide()
        let plist = try Self.filled(user: "alex", home: "/Users/alex")
        let filled = try #require(try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any])
        let home = try #require(filled["WorkingDirectory"] as? String)
        let lookup = ConfigLookup(currentDirectory: home, accountHome: home, environment: (filled["EnvironmentVariables"] as? [String: String]) ?? [:])

        #expect(!((filled["ProgramArguments"] as? [String]) ?? []).contains("--config"))
        #expect(home == "/Users/alex" && (filled["EnvironmentVariables"] as? [String: String])?["HOME"] == home)
        #expect(lookup.places == ["/Users/alex/sand.yml", "/Users/alex/.config/sand/config.yml"])
        #expect(guide.contains("sand finds `~/.config/sand/config.yml` by itself"))
        #expect(guide.contains("as `sand run` does in Terminal from your home folder: `sand.yml` in your home folder if it is there, otherwise `~/.config/sand/config.yml`. The commands on this page name `~/.config/sand/config.yml`, so while a `sand.yml` is in your home folder, name that file in them instead."))
        #expect(!guide.contains("~/sand.yml"))
        #expect(guide.contains("by its full path, because the agent does not read your shell's profile"))
    }

    // A sand from before --watch-config would refuse the flag and exit, and launchd would start it again every 30 seconds.
    @Test func theGuideSaysWhatToDoForASandWithoutWatchConfig() throws {
        let section = try Self.section("The launch agent's file")
        let help = try String(contentsOf: Self.docs.deletingLastPathComponent().appendingPathComponent("Sources/sand/Sand.swift"), encoding: .utf8)

        #expect(help.contains("var watchConfig"))
        #expect(section.contains("A sand whose `sand run --help` does not list that option exits at once when it gets it, so for such a sand, take that line out of the file."))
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
        #expect(try Self.route().contains("`SSH not ready after`"))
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
