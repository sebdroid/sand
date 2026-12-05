import Foundation
import Testing
@testable import sand

extension HostSetupFilesTests.Script {
    // The code lines outside here-documents, which the script prints and never runs.
    var codeOutsideHeredocs: [String] {
        var kept: [String] = []
        var terminator: String?
        for line in lines {
            if let end = terminator {
                if line.trimmingCharacters(in: .whitespaces) == end {
                    terminator = nil
                }
                continue
            }
            if Self.isComment(line) {
                continue
            }
            kept.append(line)
            if let match = line.firstMatch(of: /<<-?'?([A-Z]+)'?/) {
                terminator = String(match.1)
            }
        }
        return kept
    }
}

// The signed-in setup changes a real Mac's launchd state, so these checks only read its files, as HostSetupFilesTests
// does for the EC2 ones, and pin the statements each behaviour depends on.
@Suite(.removesTemporaryFolders)
struct AgentSetupFilesTests {
    typealias Script = HostSetupFilesTests.Script

    static let directory = HostSetupFilesTests.directory.deletingLastPathComponent().appendingPathComponent("signed-in-mac")
    static let scriptName = "sand-agent-setup.sh"
    static let plistName = "dev.sand.agent.plist"

    static func script() throws -> Script {
        try Script(scriptName, in: directory)
    }

    static func plist() throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent(plistName))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    static func inOrder(_ lines: [String], _ fragments: [String]) -> Bool {
        HostSetupFilesTests.inOrder(lines, fragments)
    }

    @Test func theScriptAndThePlistParse() throws {
        let zsh = try HostSetupFilesTests.run("/bin/zsh", ["-n", Self.scriptName], in: Self.directory)
        let plist = try HostSetupFilesTests.run("/usr/bin/plutil", ["-lint", Self.plistName], in: Self.directory)

        #expect(zsh.status == 0, "\(zsh.output)")
        #expect(plist.status == 0, "\(plist.output)")
    }

    // The guide runs the script by its path from a checkout.
    @Test func theScriptCanBeRunByItsPath() throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: Self.directory.appendingPathComponent(Self.scriptName).path)
        let mode = try #require(attributes[.posixPermissions] as? Int)

        #expect(mode & 0o111 == 0o111)
        #expect(try Self.script().lines.first == "#!/bin/zsh")
    }

    // MARK: The agent's definition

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

    // launchd waits ExitTimeOut between SIGTERM and SIGKILL, sand gives up on cleanup after 45 seconds, and the script's
    // stop waits for launchd.
    @Test func sandHasTimeToStopItsVMsBeforeLaunchdOrTheScriptGivesUp() throws {
        let exitTimeOut = try #require(try Self.plist()["ExitTimeOut"] as? Int)
        let line = try #require(try Self.script().code.first { $0.hasPrefix("readonly unload_timeout=") })
        let unloadTimeout = try #require(Int(line.dropFirst("readonly unload_timeout=".count)))

        #expect(exitTimeOut > 45)
        #expect(unloadTimeout > exitTimeOut)
    }

    @Test func thePlistRunsSandItselfAndLogsWhereTheREADMESays() throws {
        let plist = try Self.plist()
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])

        #expect(plist["ProgramArguments"] as? [String] == ["@SAND@", "run", "@WATCH_CONFIG@", "--config", "@CONFIG@"])
        #expect(environment["SAND_LOG_FILE"] == "@HOME@/Library/Logs/sand.log")
        #expect(environment["HOME"] == "@HOME@")
        #expect(environment["PATH"]?.hasPrefix("@HOME@/.local/bin:/opt/homebrew/bin:/usr/local/bin:") == true)
        #expect(plist["StandardOutPath"] as? String == "@HOME@/Library/Logs/sand-launchd.log")
        #expect(plist["StandardErrorPath"] as? String == "@HOME@/Library/Logs/sand-launchd.log")
    }

    @Test func theScriptFindsToolsOnTheSamePathAsTheAgent() throws {
        let path = try #require((try Self.plist()["EnvironmentVariables"] as? [String: String])?["PATH"])

        #expect(try Self.script().index(of: "export PATH=" + path.replacingOccurrences(of: "@HOME@", with: "$HOME")) != nil)
    }

    // render_plist as Swift, after checking that the script still does exactly this.
    static func rendered(watch: Bool, sand: String, config: String, home: String) throws -> String {
        let text = try String(contentsOf: directory.appendingPathComponent(plistName), encoding: .utf8)
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        if !watch {
            lines.removeAll { $0.contains("@WATCH_CONFIG@") }
        }
        return lines.joined(separator: "\n")
            .replacingOccurrences(of: "@WATCH_CONFIG@", with: "--watch-config")
            .replacingOccurrences(of: "@SAND@", with: sand)
            .replacingOccurrences(of: "@CONFIG@", with: config)
            .replacingOccurrences(of: "@HOME@", with: home) + "\n"
    }

    @Test func bothRenderedPlistsAreValidAndPassWatchConfigOnlyWhenAsked() throws {
        let render = try Self.script().body(of: "render_plist")
        #expect(Self.inOrder(render, [
            "(( watch_config )) || lines=(\"${(@)lines:#*@WATCH_CONFIG@*}\")",
            "content=${content//@WATCH_CONFIG@/--watch-config}",
            "content=${content//@SAND@/$sand_path}",
            "content=${content//@CONFIG@/$config}",
            "content=${content//@HOME@/$HOME}",
        ]))
        #expect(Self.inOrder(try Self.script().body(of: "install_plist"), [
            "render_plist >\"$work/agent.plist\"",
            "plutil -lint \"$work/agent.plist\"",
            "install -m 644 \"$work/agent.plist\" \"$agent_plist\"",
        ]))

        let folder = try TemporaryFolders.make("agent-plist")
        let home = "/Users/some one"
        for watch in [true, false] {
            let file = folder.appendingPathComponent("watch-\(watch).plist")
            try Self.rendered(watch: watch, sand: "\(home)/.local/bin/sand", config: "\(home)/.config/sand/config.yml", home: home)
                .write(to: file, atomically: true, encoding: .utf8)
            let lint = try HostSetupFilesTests.run("/usr/bin/plutil", ["-lint", file.path], in: folder)
            let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
            let expected = ["\(home)/.local/bin/sand", "run"] + (watch ? ["--watch-config"] : []) + ["--config", "\(home)/.config/sand/config.yml"]

            #expect(lint.status == 0, "\(lint.output)")
            #expect(plist["ProgramArguments"] as? [String] == expected)
            #expect((plist["EnvironmentVariables"] as? [String: String])?["SAND_LOG_FILE"] == "\(home)/Library/Logs/sand.log")
        }
    }

    @Test func pathsThatWouldChangeThePlistsXMLAreRefused() throws {
        let script = try Self.script()

        #expect(script.body(of: "require_plain_path").contains { $0.contains("[[ $2 != *[\\&\\<\\>]* ]] || die") })
        #expect(Self.inOrder(script.body(of: "check_settings"), [
            "require_plain_path HOME \"$HOME\"",
            "require_plain_path SAND_CONFIG \"$config\"",
            "require_plain_path SAND_BIN \"$sand_bin\"",
        ]))
    }

    // MARK: What the script does to the Mac

    @Test func theAgentLoadsIntoTheLoginSessionWithTodaysLaunchctlSubcommands() throws {
        let script = try Self.script()
        let launchctl = script.codeOutsideHeredocs.filter { $0.range(of: #"launchctl [a-z-]+ "#, options: .regularExpression) != nil }

        #expect(launchctl.count >= 9)
        #expect(launchctl.allSatisfy { $0.contains("\"gui/$uid") }, "\(launchctl)")
        #expect(!script.matches(#"launchctl +(load|unload|start|stop|remove|submit)\b"#))
        #expect(!script.matches(#"launchctl +[a-z]+ +"?system"#))
        #expect(Self.inOrder(script.body(of: "phase_start"), [
            "require_gui_session",
            "launchctl enable \"gui/$uid/$label\"",
            "launchctl bootstrap \"gui/$uid\" \"$agent_plist\"",
        ]))
    }

    // An agent whose sand exited 0 stays loaded and is not started again by KeepAlive, so start has to ask for a run.
    @Test func startRunsALoadedAgentWhoseSandHasExitedWithoutKillingARunningOne() throws {
        let start = try Self.script().body(of: "phase_start")

        #expect(Self.inOrder(start, ["if job_loaded; then", "launchctl kickstart \"gui/$uid/$label\"", "return 0"]))
        #expect(!start.contains { $0.contains("kickstart -k") })
    }

    @Test func stopWaitsForSandToStopItsVMsAndKeepsItStoppedAtTheNextLogin() throws {
        let script = try Self.script()

        #expect(Self.inOrder(script.body(of: "stop_job"), [
            "launchctl bootout \"gui/$uid/$label\" || true",
            "while job_loaded; do",
            "die \"$label is still loaded ${unload_timeout}s after launchctl bootout\"",
        ]))
        #expect(Self.inOrder(script.body(of: "phase_stop"), ["stop_job", "launchctl disable \"gui/$uid/$label\""]))
        #expect(script.body(of: "phase_reload").contains { $0.contains("launchctl kill SIGHUP \"gui/$uid/$label\"") })
    }

    @Test func theRequestFileIsWhereSandKeepsIt() throws {
        let home = URL(fileURLWithPath: "/home-of-the-user")
        let sand = OnDemandStateStore.defaultDirectory(home: home).appendingPathComponent(StopRequest.fileName).path

        #expect(try Self.script().index(of: "readonly stop_request=" + sand.replacingOccurrences(of: home.path, with: "$HOME")) != nil)
    }

    // A loaded agent's sand waits after a drain to stop, and kickstart leaves a running sand alone, so only a fresh load
    // serves again. The note is worded as the EC2 script's start words it.
    @Test func startDeletesTheRequestADrainToStopLeftBeforeItLoadsTheAgent() throws {
        let start = try Self.script().body(of: "phase_start")
        let removing = "note \"removing $stop_request, which kept sand from serving after a drain to stop\""

        #expect(Self.inOrder(start, [
            "if job_loaded; then",
            "[[ ! -e $stop_request ]] || die \"sand drains to a stop or has drained to one, and serves nothing; once",
            "run --phase stop and then --phase start\"",
            "launchctl kickstart \"gui/$uid/$label\"",
            "return 0",
            "if [[ -e $stop_request ]]; then",
            removing,
            "rm -f \"$stop_request\"",
            "fi",
            "launchctl enable \"gui/$uid/$label\"",
            "launchctl bootstrap \"gui/$uid\" \"$agent_plist\"",
        ]))
        #expect(try Script("sand-host-bootstrap.sh").contains(removing.replacingOccurrences(of: "$stop_request", with: "$(stop_request)")))
    }

    @Test func theLoginSessionPhasesStopWhenThereIsNoLoginSession() throws {
        let script = try Self.script()

        #expect(script.body(of: "require_gui_session").contains { $0.contains("launchctl print \"gui/$uid\" >/dev/null 2>&1 || die") })
        for phase in ["phase_start", "phase_stop", "phase_reload"] {
            #expect(script.body(of: phase).dropFirst().first?.trimmingCharacters(in: .whitespaces) == "require_gui_session", "\(phase)")
        }
    }

    @Test func theScriptRunsNoSudoAndTouchesNoKeychain() throws {
        let script = try Self.script()
        let code = script.codeOutsideHeredocs
        let softnetSteps = script.body(of: "print_softnet_steps")

        #expect(!code.contains { $0.range(of: #"(^|[;&|(]|\bthen|\bdo|\|\|)\s*sudo\b"#, options: .regularExpression) != nil })
        #expect(script.lines.filter { $0.contains("sudo install") }.allSatisfy(softnetSteps.contains))
        #expect(softnetSteps.contains { $0.contains("sudo install -m 4755 -o root -g wheel softnet /usr/local/bin/softnet") })
        #expect(!script.matches(#"(^|[\s;&|(!])security +[a-z]"#))
        #expect(!script.code.contains { $0.localizedCaseInsensitiveContains("keychain") })
        #expect(Self.inOrder(script.body(of: "check_settings"), ["(( EUID != 0 )) || die"]))
    }

    @Test func everythingTheScriptWritesIsInTheHomeFolder() throws {
        let script = try Self.script()
        let paths = script.code.filter { $0.range(of: #"^readonly [a-z_]+=(/|\$HOME|\$\{)"#, options: .regularExpression) != nil }
        let outside = paths.filter { !$0.contains("=$HOME/") && !$0.contains("=${0:A:h}") }

        #expect(paths.count >= 8)
        #expect(outside == [
            "readonly daemon_plist=/Library/LaunchDaemons/dev.sand.runner.plist",
            "readonly shared_agent_plist=/Library/LaunchAgents/dev.sand.runner.plist",
        ])
        #expect(script.codeOutsideHeredocs.filter { $0.contains("$daemon_plist") || $0.contains("$shared_agent_plist") } == [
            "  for other in \"$daemon_plist\" \"$shared_agent_plist\"; do",
        ])
        #expect(!script.codeOutsideHeredocs.contains { $0.range(of: #"(install|mkdir|ln|mv|cp|rm)\b.*(/usr/local|/opt|/Library)"#, options: .regularExpression) != nil })
        #expect(script.body(of: "prepare_work").contains { $0.contains("mktemp -d \"$state_dir/work.XXXXXX\"") })
    }

    // The old fallback in headless-mac.md put the daemon's plist in /Library/LaunchAgents, which every login session loads.
    @Test func theScriptRefusesToInstallNextToTheDaemonOrTheOldSharedAgent() throws {
        let install = try Self.script().body(of: "phase_install")

        #expect(Self.inOrder(install, [
            "for other in \"$daemon_plist\" \"$shared_agent_plist\"; do",
            "[[ ! -e $other ]] || die",
            "done",
            "prepare_work",
        ]))
    }

    // MARK: install

    @Test func installChecksEverythingBeforeItWritesThePlist() throws {
        let script = try Self.script()

        #expect(Self.inOrder(script.body(of: "phase_install"), [
            "[[ -f $config ]] || die",
            "prepare_work",
            "require_tart",
            "install_sand",
            "if (( watch_config )) && [[ $(\"$sand_path\" run --help 2>/dev/null) != *--watch-config* ]]; then",
            "watch_config=0",
            "fi",
            "(( softnet == 0 )) || check_softnet",
            "install_key",
            "\"$sand_path\" validate --config \"$config\" || die",
            "install_plist",
        ]))
    }

    @Test func installRefusesPathsAndFilesItCannotUse() throws {
        let script = try Self.script()

        #expect(Self.inOrder(script.body(of: "require_plain_path"), ["[[ $2 == /* ]] || die", "[[ $2 != *[\\&\\<\\>]* ]] || die"]))
        #expect(Self.inOrder(script.body(of: "install_sand"), [
            "[[ -x $sand_bin ]] || die",
            "\"$sand_bin\" --help >/dev/null || die",
            "sand_path=$sand_bin",
            "return 0",
        ]))
        #expect(Self.inOrder(script.body(of: "install_sand"), [
            "[[ ! -e $bin_dir/sand || -L $bin_dir/sand ]] || die",
            "ln -s \"$dir/sand\" \"$work/sand-link\"",
        ]))
        #expect(Self.inOrder(script.body(of: "install_key"), ["[[ -f $key_file ]] || die", "install -m 400 \"$key_file\" \"$key_dest\""]))
    }

    // The work folder holds downloads and the key's folder holds the key, so only the user may read either.
    @Test func whatInstallWritesIsPrivateUnlessItIsMeantToBeRead() throws {
        let script = try Self.script()
        let start = try #require(script.index(of: "set -euo pipefail"))

        #expect(script.lines[start + 1] == "umask 077")
        #expect(Self.inOrder(script.body(of: "install_key"), [
            "mkdir -p \"${key_dest:h}\"",
            "chmod 700 \"${key_dest:h}\"",
            "install -m 400 \"$key_file\" \"$key_dest\"",
        ]))
        #expect(script.body(of: "install_plist").contains { $0.contains("install -m 644 \"$work/agent.plist\" \"$agent_plist\"") })
    }

    // sand looks there itself without --config, and the folder also holds the key, so only the user may read it.
    @Test func theConfigDefaultsToSandsConfigFolderWhichInstallMakesPrivate() throws {
        let script = try Self.script()
        let guide = try String(contentsOf: Self.directory.deletingLastPathComponent().appendingPathComponent("signed-in-mac.md"), encoding: .utf8)

        #expect(try Self.settings().contains("SAND_CONFIG=$HOME/.config/sand/config.yml"))
        #expect(guide.contains("| `SAND_CONFIG` | the config sand runs with, `~/.config/sand/config.yml` unless you change it;"))
        #expect(!guide.contains("~/sand.yml"))
        #expect(Self.inOrder(script.body(of: "phase_install"), [
            "[[ -d ${config:h} ]] || mkdir -m 700 -p \"${config:h}\"",
            "[[ -f $config ]] || die",
        ]))
    }

    // MARK: uninstall

    @Test func uninstallRemovesExactlyWhatInstallMade() throws {
        let script = try Self.script()
        let uninstall = script.body(of: "phase_uninstall")
        let removals = uninstall.filter { $0.range(of: #"^\s*rm "#, options: .regularExpression) != nil }.map { $0.trimmingCharacters(in: .whitespaces) }

        #expect(removals == [
            "rm -f \"$agent_plist\"",
            "rm -f \"$bin_dir/sand\"",
            "rm -rf \"$tart_app\"",
            "rm -f \"$bin_dir/tart\"",
            "rm -rf \"$libexec_dir\" \"$state_dir\"",
        ])
        #expect(Self.inOrder(uninstall, [
            "if launchctl print \"gui/$uid\" >/dev/null 2>&1; then",
            "stop_job",
            "fi",
            "rm -f \"$agent_plist\"",
            "if [[ $(readlink \"$bin_dir/sand\") == \"$libexec_dir\"/* ]]; then\n    rm -f \"$bin_dir/sand\"\n  fi",
            "if [[ -f $libexec_dir/tart-version ]]; then\n    rm -rf \"$tart_app\"\n    rm -f \"$bin_dir/tart\"\n  fi",
            "rm -rf \"$libexec_dir\" \"$state_dir\"",
        ]))
        #expect(!uninstall.contains { $0.contains("launchctl enable") })
        #expect(script.body(of: "stop_job").dropFirst(2).first == "  job_loaded || return 0")

        let homePaths = Set(script.code.compactMap { line -> String? in
            guard let match = line.firstMatch(of: /^readonly ([a-z_]+)=\$HOME\/[^$]+$/) else {
                return nil
            }
            return String(match.1)
        })
        let removed = removals.flatMap { $0.matches(of: /\$\{?([a-z_]+)/).map { String($0.1) } }
        #expect(Set(removed).isSubset(of: homePaths), "\(Set(removed).subtracting(homePaths))")
    }

    // MARK: Settings and sources

    static func settings() throws -> [String] {
        let script = try script()
        let end = try #require(script.index(of: "# End of settings."))
        return Array(script.lines[1..<end])
    }

    @Test func eachSettingIsALineToCommentInOrOutWithASentenceAboveIt() throws {
        let settings = try Self.settings()
        let assignment = #"^(# )?[A-Z][A-Z0-9_]*="#
        let names = settings.compactMap { line -> String? in
            guard line.range(of: assignment, options: .regularExpression) != nil else {
                return nil
            }
            return String(line.drop { $0 == "#" || $0 == " " }.prefix { $0 != "=" })
        }

        #expect(Set(names) == ["SAND_CONFIG", "SAND_TAG", "SAND_SHA256", "SAND_BIN", "WATCH_CONFIG", "INSTALL_TART", "SOFTNET", "KEY_FILE", "KEY_COMMAND"])
        for (index, line) in settings.enumerated() where line.range(of: assignment, options: .regularExpression) != nil {
            var above = index - 1
            while above >= 0, settings[above].range(of: assignment, options: .regularExpression) != nil {
                above -= 1
            }
            let sentence = above >= 0 ? settings[above] : ""
            #expect(sentence.hasPrefix("# ") && sentence.hasSuffix("."), "\(line) has no sentence above it")
        }
        #expect(try Self.script().index(of: "set -euo pipefail")! > Self.settings().count)
    }

    @Test func aKeyFromPrivateKeyCommandMeansNoKeyFileIsWritten() throws {
        let script = try Self.script()

        let install = script.body(of: "install_key")
        let branch = try #require(install.firstIndex(of: "  if (( key_command )); then"))
        let end = try #require(install[branch...].firstIndex(of: "  fi"))
        let write = try #require(install.firstIndex { $0.contains("install -m 400 \"$key_file\" \"$key_dest\"") })

        #expect(install[end - 1] == "    return 0")
        #expect(end < write)
        #expect(script.body(of: "check_settings").contains { $0.contains("(( key_command == 0 )) || [[ -z $key_file ]] || die \"set either KEY_FILE or KEY_COMMAND") })
    }

    @Test func theDownloadedSandIsCheckedBeforeItRunsOrIsInstalled() throws {
        let script = try Self.script()

        #expect(Self.inOrder(script.body(of: "fetch"), ["curl -fsSL", "shasum -a 256 -c - >/dev/null || die"]))
        #expect(Self.inOrder(script.body(of: "install_sand"), [
            "fetch \"https://github.com/$repo/releases/download/$sand_tag/sand-macos-arm64.tar.gz\" \"$sand_sha256\"",
            "tar -xzf",
            "\"$work/sand/sand\" --help >/dev/null || die",
            "install -m 755 \"$work/sand/sand\" \"$dir/sand\"",
            "mv -fh \"$work/sand-link\" \"$bin_dir/sand\"",
        ]))
        #expect(script.body(of: "check_settings").contains { $0.contains("require_match SAND_SHA256 \"$sand_sha256\" '^[0-9a-f]{64}$'") })
    }

    @Test func withoutTartTheScriptSaysHowToInstallItAndInstallsItOnlyWhenAsked() throws {
        let script = try Self.script()

        #expect(Self.inOrder(script.body(of: "require_tart"), [
            "if found=$(command -v tart); then",
            "return 0",
            "(( install_tart )) || die \"tart is not installed",
            "install_tart_app",
        ]))
        #expect(Self.inOrder(script.body(of: "install_tart_app"), ["fetch \"https://github.com/openai/tart/releases/download/$tart_version/tart.tar.gz\" \"$tart_sha256\"", "mv \"$work/tart/tart.app\" \"$tart_app\""]))
    }

    // Replacing a tart.app means moving the old one into the work folder, which is deleted at the end.
    @Test func installReplacesOnlyATartItInstalledItself() throws {
        let install = try Self.script().body(of: "install_tart_app")

        #expect(Self.inOrder(install, [
            "local marker=$libexec_dir/tart-version",
            "[[ ! -e $tart_app || -f $marker ]] || die",
            "mv \"$tart_app\" \"$work/tart-old.app\"",
        ]))
    }

    @Test func theScriptReportsAndCleansUpWhenAStepFailsInsideAFunction() throws {
        let script = try Self.script()

        #expect(script.code.filter { $0.range(of: #"^\s*trap .*\b(EXIT|ZERR)\b"#, options: .regularExpression) != nil } == ["trap 'finish $?' EXIT ZERR"])
        #expect(Self.inOrder(script.body(of: "finish"), [
            "(( ZSH_SUBSHELL == 0 )) || return 0",
            "rm -rf \"$work\"",
            "stopped with status $1 during:",
            "explained=1",
        ]))
    }

    // MARK: status

    @Test func statusCountsOnlyWhatSandLoggedSinceItsLastStart() throws {
        let counts = try Self.script().body(of: "ssh_counts")

        #expect(Self.inOrder(counts, [
            "/ === sand run start ===$/ { started = 1; ready = 0; tries = 0; route = 0; next }",
            "/ SSH ready after [0-9]/ { ready++ }",
            "/ SSH not ready, retrying/ { tries++ }",
        ]))
    }

    // The lines status looks for, as sand writes them.
    @Test func theLogLinesStatusLooksForAreStillTheOnesSandWrites() throws {
        let sources = HostSetupFilesTests.directory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/sand")
        let lifecycle = try String(contentsOf: sources.appendingPathComponent("VMLifecycle.swift"), encoding: .utf8)
        let start = try String(contentsOf: sources.appendingPathComponent("Sand.swift"), encoding: .utf8)

        #expect(lifecycle.contains("logger.info(\"SSH ready after \\(attempt) attempt(s)\")"))
        #expect(lifecycle.contains("logger.info(\"SSH not ready, retrying in 1s"))
        #expect(start.contains("logger.info(\"=== sand run start ===\")"))
    }

    @Test func statusSaysInPlainWordsWhenSandCannotReachItsVMs() throws {
        let status = try Self.script().body(of: "phase_status")

        #expect(Self.inOrder(status, [
            "if (( seen[1] > 0 )); then",
            "elif (( seen[2] > 0 )); then",
            "problems=1",
            "has not reached one.",
            "choose Allow.",
            "open System Settings > Privacy & Security > Local Network and turn sand on.",
            "On macOS 15.5 or later",
        ]))
        #expect(Self.inOrder(status, ["explained=1", "return $problems"]))
    }

    // launchctl print gives "state = not running" for an agent whose sand has exited, so the value can have spaces.
    @Test func statusShowsTheWholeStateOfTheJob() throws {
        let status = try Self.script().body(of: "phase_status")

        #expect(Self.inOrder(status, [
            "state=$(print -r -- \"$job\" | awk '$1 == \"state\" && $2 == \"=\" { sub(/^[^=]*= /, \"\"); print; exit }')",
            "print -r -- \"agent: loaded in gui/$uid, ${state:-in an unknown state}",
            "if [[ $state != running ]]; then",
        ]))
    }

    @Test func statusDoesNotCallASandThatDrainedToAStopHealthy() throws {
        let status = try Self.script().body(of: "phase_status")

        #expect(Self.inOrder(status, [
            "if job=$(launchctl print \"gui/$uid/$label\" 2>/dev/null); then",
            "if [[ -e $stop_request ]]; then",
            "problems=1",
            "print -r -- \"agent: sand drains to a stop or has drained to one, so it takes no new jobs;",
            "fi",
            "else",
            "agent: not loaded",
        ]))
    }

    // MARK: Guides

    @Test func theGuideDescribesEveryPhaseTheScriptHas() throws {
        let script = try Self.script()
        let usage = script.body(of: "usage")
        let phases = usage.compactMap { line -> String? in
            guard let match = line.firstMatch(of: #/^  ([a-z]+)  /#) else {
                return nil
            }
            return String(match.1)
        }
        let guide = try String(contentsOf: Self.directory.deletingLastPathComponent().appendingPathComponent("signed-in-mac.md"), encoding: .utf8)

        #expect(phases == ["install", "start", "stop", "reload", "status", "uninstall", "all"])
        for phase in phases.dropLast() {
            #expect(guide.contains("| `\(phase)` |"), "\(phase)")
            #expect(script.index(of: "  \(phase)) phase_\(phase) ;;") != nil, "\(phase)")
        }
    }

    @Test func theGuideSaysHowToDrainTheAgentToAStop() throws {
        let docs = Self.directory.deletingLastPathComponent()
        let guide = try String(contentsOf: docs.appendingPathComponent("signed-in-mac.md"), encoding: .utf8)
        let section = try #require(guide.components(separatedBy: "## Stop, restart and upgrade").dropFirst().first?.components(separatedBy: "\n## ").first)
        let sources = docs.deletingLastPathComponent().appendingPathComponent("Sources/sand/Reload")
        let serve = try String(contentsOf: sources.appendingPathComponent("ServeLoop.swift"), encoding: .utf8)

        #expect(section.contains("\nlaunchctl kill SIGUSR1 gui/$(id -u)/dev.sand.agent\n"))
        #expect(section.contains("`drain to stop: done`") && serve.contains("logger.info(\"drain to stop: done; "))
        #expect(section.contains("waits, serving nothing, until you run `--phase stop`."))
        #expect(section.contains("After that, `--phase start` deletes the request sand kept and serves again."))
        #expect(section.contains("(../README.md#draining-to-a-stop)"))
    }

    @Test func theREADMEAndTheHeadlessGuidePointToTheAgentPage() throws {
        let docs = Self.directory.deletingLastPathComponent()
        let readme = try String(contentsOf: docs.deletingLastPathComponent().appendingPathComponent("README.md"), encoding: .utf8)
        let section = try #require(readme.components(separatedBy: "## Start up on boot").dropFirst().first?.components(separatedBy: "\n## ").first)
        let headless = try String(contentsOf: docs.appendingPathComponent("headless-mac.md"), encoding: .utf8)
        let closing = try #require(headless.components(separatedBy: "\n\n").last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })

        #expect(section.contains("(docs/headless-mac.md)") && section.contains("(docs/signed-in-mac.md)"))
        #expect(closing.contains("(signed-in-mac.md)"))
        #expect(closing.contains("(signed-in-mac.md#the-local-network-question)"))
        #expect(!headless.contains("/Library/LaunchAgents"))
    }
}
