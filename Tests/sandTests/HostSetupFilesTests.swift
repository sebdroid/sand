import Foundation
import Testing
@testable import sand

// The EC2 Mac setup files set up a real host, so these checks only read them. Each one pins the statements a fix added
// and their order, and some pin message text, so a comment can change freely but a renamed function, a reworded
// message or a reshaped statement means updating the check.
@Suite(.removesTemporaryFolders)
struct HostSetupFilesTests {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("docs/ec2-mac")

    struct Script {
        let lines: [String]

        init(_ name: String, in directory: URL = HostSetupFilesTests.directory) throws {
            let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            lines = text.components(separatedBy: "\n")
        }

        static func isComment(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).hasPrefix("#")
        }

        var code: [String] {
            lines.filter { !Self.isComment($0) }
        }

        func index(of line: String, after start: Int = -1) -> Int? {
            lines.indices.first { $0 > start && lines[$0] == line }
        }

        func count(of line: String) -> Int {
            lines.filter { $0 == line }.count
        }

        func firstCodeIndex(containing text: String) -> Int? {
            lines.indices.first { !Self.isComment(lines[$0]) && lines[$0].contains(text) }
        }

        func contains(_ text: String) -> Bool {
            code.contains { $0.contains(text) }
        }

        func matches(_ pattern: String) -> Bool {
            code.contains { $0.range(of: pattern, options: .regularExpression) != nil }
        }

        // From the line that opens `name() {` to the first line that is only `}`.
        func body(of name: String) -> [String] {
            guard let start = lines.firstIndex(where: { $0.hasPrefix("\(name)() {") }) else {
                return []
            }
            guard let end = lines.indices.first(where: { $0 > start && lines[$0] == "}" }) else {
                return [lines[start]]
            }
            return Array(lines[start...end])
        }
    }

    // Whether each fragment appears in the code after the one before it.
    static func inOrder(_ lines: [String], _ fragments: [String]) -> Bool {
        let code = lines.filter { !Script.isComment($0) }.joined(separator: "\n")
        var rest = code[...]
        for fragment in fragments {
            guard let found = rest.range(of: fragment) else {
                return false
            }
            rest = rest[found.upperBound...]
        }
        return true
    }

    static func run(_ executable: String, _ arguments: [String], in folder: URL = directory) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    // MARK: Every file

    @Test func everyHostFileMatchesSHA256SUMSSinceUserDataRefusesTheFilesOtherwise() throws {
        let sums = try String(contentsOf: Self.directory.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let listed = sums.split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
        let names = listed.compactMap(\.last)
        let present = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path)
            .filter { !$0.hasPrefix(".") && $0 != "SHA256SUMS" && $0 != "user-data.sh" }
        let computed = try Self.run("/usr/bin/shasum", ["-a", "256"] + names)

        #expect(computed.status == 0, "\(computed.output)")
        #expect(computed.output.split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) } == listed)
        #expect(Set(names) == Set(present))
    }

    @Test func aHostScriptOrPlistThatDoesNotParseWouldStopTheHostSetup() throws {
        for script in ["sand-host-bootstrap.sh", "sand-launch.sh", "sand-pf-load.sh", "user-data.sh"] {
            let result = try Self.run("/bin/zsh", ["-n", script])
            #expect(result.status == 0, "\(script): \(result.output)")
        }
        for plist in ["dev.sand.runner.plist", "dev.sand.pf-guest-imds.plist"] {
            let result = try Self.run("/usr/bin/plutil", ["-lint", plist])
            #expect(result.status == 0, "\(plist): \(result.output)")
        }
    }

    // MARK: sand-launch.sh

    @Test func theWrapperNamesTheLoginKeychainByPathSinceALaunchDaemonFindsNoKeychainByName() throws {
        let launch = try Script("sand-launch.sh")
        let assignment = "keychain=$HOME/Library/Keychains/login.keychain-db"
        let security = launch.code.filter { $0.range(of: #"(^|[\s;&|(!])security +[a-z]"#, options: .regularExpression) != nil }

        #expect(launch.index(of: assignment) != nil)
        #expect(security.count >= 2)
        #expect(security.allSatisfy { $0.contains("\"$keychain\"") }, "\(security)")
        #expect(launch.code.filter { $0.contains("login.keychain") } == [assignment])
    }

    @Test func theWrapperTurnsOffTheLockTimeoutOnEveryStartAndGoesOnWhenThatFails() throws {
        let launch = try Script("sand-launch.sh")
        let create = try #require(launch.index(of: "if [[ ! -e $keychain ]]; then"))
        let close = try #require(launch.index(of: "fi", after: create))
        let settings = try #require(launch.lines.firstIndex { $0.hasPrefix("security set-keychain-settings \"$keychain\" || ") })
        let trapOff = try #require(launch.index(of: "trap - EXIT"))

        #expect(close < settings && settings < trapOff)
        #expect(launch.contains("stopped with status $st while $step"))
    }

    @Test func theWrapperNoLongerSetsTheLoginKeychainWhichExitsSilentlyForAUserWithNoSession() throws {
        let launch = try Script("sand-launch.sh")

        #expect(!launch.lines.contains { $0.contains("login-keychain") })
    }

    // MARK: sand-host-bootstrap.sh

    @Test func theBootstrapSaysWhichStepItStoppedInWhenACommandFailsWithoutAMessage() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let finish = bootstrap.body(of: "finish")

        #expect(bootstrap.code.filter { $0.range(of: #"^\s*trap .*\b(EXIT|ZERR)\b"#, options: .regularExpression) != nil } == ["trap 'finish $?' EXIT ZERR"])
        #expect(finish.contains { $0.contains("$1 == 0 || explained") && $0.contains("stopped with status $1 during: ${last_note") })
        #expect(bootstrap.body(of: "note").first?.contains("last_note=\"$*\"") == true)
        #expect(bootstrap.body(of: "die").first?.contains("explained=1") == true)
    }

    // zsh runs the EXIT trap for a `set -e` failure only at the top level, and every phase is a function, so the ZERR
    // trap has to do the same work. A subshell's failure may be one the script handles, so it must not remove the work
    // directory, and the line must not come twice when both traps run.
    @Test func theBootstrapReportsAndCleansUpWhenAStepFailsInsideAFunction() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(bootstrap.contains("trap 'finish $?' EXIT ZERR"))
        #expect(Self.inOrder(bootstrap.body(of: "finish"), [
            "(( ZSH_SUBSHELL == 0 )) || return 0",
            "rm -rf \"$work\"",
            "stopped with status $1 during:",
            "explained=1",
        ]))
    }

    @Test func aRootFileThatAlreadyMatchesIsLeftAloneSinceInstallWouldMoveItsCtime() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let guarded = bootstrap.body(of: "install_root_file")
        let installs = bootstrap.code.filter {
            $0.range(of: #"\binstall +-"#, options: .regularExpression) != nil
                && $0.range(of: #"\binstall +-d "#, options: .regularExpression) == nil
        }

        #expect(Self.inOrder(guarded, [
            "$(stat -f '%u %g %Mp%Lp' \"$3\") == \"0 0 ${(l:4::0:)1}\"",
            "cmp -s \"$2\" \"$3\"",
            "return 0",
            "install -C -S -m \"$1\" -o root -g wheel \"$2\" \"$3\"",
        ]))
        #expect(installs.count == 1 && installs.allSatisfy(guarded.contains), "\(installs)")
    }

    @Test func theBootstrapSetsUmask022BeforeAnyFolderSoAFirstBootUnder077LeavesLibexecUsable() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let umask = try #require(bootstrap.index(of: "umask 022"))
        let firstFolder = try #require(bootstrap.firstCodeIndex(containing: "install -d"))
        let trap = try #require(bootstrap.index(of: "trap 'finish $?' EXIT ZERR"))

        #expect(bootstrap.code.filter { $0.hasPrefix("umask") } == ["umask 022"])
        #expect(umask < firstFolder && umask < trap)
        #expect(Self.inOrder(bootstrap.body(of: "install_sand"), ["as_user \"$dir/sand\" --help", "|| die"]))
    }

    @Test func theBootstrapRunsFromTheRootFolderSoTheRunUserNeverInheritsARootOnlyOne() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let option = try #require(bootstrap.firstCodeIndex(containing: "--files-dir) files_dir=$2"))
        let absolute = try #require(bootstrap.index(of: "files_dir=${files_dir:A}"))
        let prepare = try #require(bootstrap.index(of: "prepare"))

        #expect(option < absolute)
        #expect(bootstrap.lines[absolute + 1] == "cd /")
        #expect(bootstrap.code.filter { $0.range(of: #"(^|[;&|(])\s*cd "#, options: .regularExpression) != nil } == ["cd /"])
        #expect(absolute + 1 < prepare)
    }

    @Test func theDHCPLeaseTimeIsAddedToBootpdSinceDictWouldReplaceItsOtherKeys() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(bootstrap.contains("bootpd -dict-add DHCPLeaseTimeSecs -int 600"))
        #expect(!bootstrap.matches("bootpd -dict( |$)"))
    }

    @Test func theGuidesAddTheDHCPLeaseTimeToBootpdAsTheBootstrapDoes() throws {
        let root = Self.directory.deletingLastPathComponent().deletingLastPathComponent()
        for guide in ["README.md", "docs/headless-mac.md"] {
            let text = try String(contentsOf: root.appendingPathComponent(guide), encoding: .utf8)

            #expect(text.contains("bootpd -dict-add DHCPLeaseTimeSecs -int 600"), "\(guide)")
            #expect(text.range(of: "bootpd -dict( |$)", options: .regularExpression) == nil, "\(guide)")
        }
    }

    @Test func aRerunLeavesMatchingFilesAloneAndMovesTheSandLinkInOneRename() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "install_tart"), ["$(<\"$marker\") == \"$tart_version\"", "already installed", "else"]))
        #expect(Self.inOrder(bootstrap.body(of: "install_sand"), [
            "if [[ $(readlink /usr/local/bin/sand) != \"$dir/sand\" ]]; then",
            "ln -s \"$dir/sand\" \"$work/sand-link\"",
            "mv -fh \"$work/sand-link\" /usr/local/bin/sand",
        ]))
        #expect(!bootstrap.matches("ln -s[a-z]*f.*/usr/local/bin/sand"))
        #expect(bootstrap.contains("[[ -f $state_dir/tart-version ]] || check_disk"))
        #expect(Self.inOrder(bootstrap.body(of: "place_file"), ["cmp -s \"$tmp\" \"$1\"", "print -r -- unchanged", "else", "mv -f \"$tmp\" \"$1\""]))
    }

    @Test func startRefusesToIgnoreChangedFilesAndPhaseAllRefusesBeforeInstall() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let all = try #require(bootstrap.index(of: "  all)"))
        let start = bootstrap.body(of: "phase_start")

        #expect(Self.inOrder(Array(bootstrap.lines[all...]), ["refuse_unasked_restart", "phase_install"]))
        #expect(Self.inOrder(start, ["changed_parts \"$(running_state \"$was\")\" \"$(runner_state)\"", "die \"$(restart_refusal"]))
        #expect(Self.inOrder(start, ["if [[ $pf_changes == *rules* ]]; then", "pfctl -q -a \"$pf_anchor\" -f \"$pf_rules\""]))
        #expect(Self.inOrder(start, ["if [[ $pf_changes == *plist* ]]; then", "unload_job \"$pf_label\""]))
        #expect(Self.inOrder(start, ["launchctl bootstrap system \"$runner_plist\"", "record_loaded \"$runner_label\""]))
    }

    // has_warm_runner's glob '  '*'  warm '<1->'  max '* as a regular expression.
    private static func warmRow(_ line: String) -> Bool {
        line.range(of: "^  .*  warm 0*[1-9][0-9]*  max ", options: .regularExpression) != nil
    }

    @Test func verifyWaitsForPollsInsteadOfAnSSHReadyLineWhenNoRunnerIsWarm() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "phase_verify"), ["if has_warm_runner \"$routes\"; then", "wait_for_ssh", "else", "wait_for_polls"]))
        #expect(Self.inOrder(bootstrap.body(of: "has_warm_runner"), ["*$'\\n'Routes:*", "[[ $line != '  '*'  warm '<1->'  max '* ]] || return 0"]))
    }

    @Test func theRoutesTableStillTellsVerifyWhetherARunnerIsWarm() throws {
        let types = """
            runnerTypes:
              - { name: macos-27, vm: { source: { type: local, name: golden } } }
            github:
              - name: work
                appId: 1
                privateKeyPath: /dev/null
                organizations: [ios]
            """
        let onDemand = try Config.load(path: writeTempFile(contents: types).path)
        let warm = try Config.load(path: writeTempFile(contents: types + "\n    overrides: [{ runnerType: macos-27, warm: 1 }]").path)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let onDemandTable = RouteTable.lines(onDemand, routes: onDemand.routes(guest: detector.guest(for:)))
        let warmTable = RouteTable.lines(warm, routes: warm.routes(guest: detector.guest(for:)))

        #expect(RouteTable.shown(for: onDemand) && RouteTable.shown(for: warm))
        #expect(onDemandTable.first == "Routes:" && warmTable.first == "Routes:")
        #expect(onDemandTable.filter(Self.warmRow).isEmpty)
        #expect(warmTable.filter(Self.warmRow).count == 1)
    }

    @Test func aSignalStillRemovesTheWorkDirectoryThatCanHoldTheKey() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(bootstrap.index(of: "trap 'exit 129' HUP") != nil)
        #expect(bootstrap.index(of: "trap 'exit 130' INT") != nil)
        #expect(bootstrap.index(of: "trap 'exit 143' TERM") != nil)
        #expect(Self.inOrder(bootstrap.body(of: "prepare"), ["remove_stale_work_dirs", "mktemp -d \"$state_dir/work.$$.XXXXXX\""]))
    }

    @Test func aNewTartReplacesTheOldOneByRenamesSoARunningSandIsNeverWithoutTart() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(!bootstrap.matches(#"rm +-[a-zA-Z]*r[a-zA-Z]* +"?/Applications/tart\.app"#))
        #expect(Self.inOrder(bootstrap.body(of: "install_tart"), [
            "chown -R root:wheel \"$work/tart/tart.app\"",
            "mv /Applications/tart.app \"$work/tart-old.app\"",
            "mv \"$work/tart/tart.app\" /Applications/tart.app",
        ]))
    }

    @Test func installOrConfigureAloneSaysTheRunningSandStillUsesTheOldFiles() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(bootstrap.index(of: "  install) phase_install; note_pending_restart ;;") != nil)
        #expect(bootstrap.index(of: "  configure) phase_configure; note_pending_restart ;;") != nil)
        #expect(bootstrap.body(of: "note_pending_restart").contains { $0.contains("still runs from the old") })
    }

    @Test func whatTheRunUserHashesOrWritesSkipsItsZshenvSoItsOutputCannotLookLikeAChange() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(!bootstrap.matches(#"\bzsh +-c"#))
        for function in ["user_file_sha", "place_file", "phase_configure"] {
            #expect(bootstrap.body(of: function).contains { $0.contains("zsh -f -c") }, "\(function)")
        }
    }

    @Test func verifyTimesItsQuietWindowFromSandsOwnStartNotFromTheWrapperWaitingBeforeIt() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let polls = bootstrap.body(of: "wait_for_polls")

        #expect(Self.inOrder(polls, ["ran=$(run_started_since \"$since\" \"$log_file\")", "\"$ran\" +%s) < quiet"]))
        #expect(!polls.contains { $0.contains("- started < quiet") })
        #expect(bootstrap.body(of: "run_started_since").contains { $0.contains("/ === sand run start ===$/") })
    }

    @Test func configureWithOnlyTheConfigSecretStopsBeforeAnyChangeWhenTheKeyFileIsMissingOnTheFileRoute() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "read_store"), [
            "[[ $key_route == file && -n $config_source && -z $key_source ]] && ! as_user test -f \"$run_home/.config/sand/github-app.pem\"; then",
            "die",
            "find_aws_cli",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "phase_configure"), ["read_store", "place_file"]))
    }

    // MARK: The key's route

    @Test func theKeyRouteIsFileUnlessChosenAndAnythingElseStopsBeforeAnyChange() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let check = try #require(bootstrap.index(of: "[[ $key_route == (file|command) ]] || die \"--key-route must be file or command, not $key_route\""))
        let phases = try #require(bootstrap.index(of: "case $phase in", after: check))

        #expect(bootstrap.index(of: "key_route=file") != nil)
        #expect(bootstrap.contains("        --key-route) key_route=$2 ;;"))
        #expect(bootstrap.matches(#"^    --phase\|.*\|--key-route\|.*\)$"#))
        #expect(check < phases)
        #expect(bootstrap.lines.contains { $0.hasPrefix("  --key-route ROUTE ") })
    }

    @Test func theCommandRouteRefusesTheKeySecretSinceItWouldFetchAKeyNothingWrites() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let refusal = try #require(bootstrap.lines.firstIndex { $0.hasPrefix("[[ $key_route == file || -z $key_secret ]] || die ") })
        let phases = try #require(bootstrap.index(of: "case $phase in", after: refusal))

        #expect(bootstrap.lines[refusal].contains("--key-route command never writes"))
        #expect(refusal < phases)
    }

    @Test func theCommandRouteReadsNoKeyFromAPrefixStore() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "select_store"), [
            "key_source=$store_prefix/github-app-private-key",
            "key_source=$key_secret",
            "[[ $key_route == file ]] || key_source=",
            "--runner-prefix",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "phase_configure"), ["[[ -z $key_source ]] || place_file \"$work/github-app.pem\""]))
    }

    @Test func theConfigIsCheckedAgainstTheRouteAfterItIsReadAndAlsoWithoutAStore() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let read = bootstrap.body(of: "read_store")

        #expect(Self.inOrder(read, ["if [[ -n $store_kind ]]; then", "fill_runner_prefix \"$work/sand.yml\"", "  fi", "  check_key_route", "}"]))
        #expect(!read.contains("  [[ -n $store_kind ]] || return 0"))
        #expect(Self.inOrder(bootstrap.lines, ["  all)", "read_store", "refuse_unasked_restart", "phase_install"]))
    }

    @Test func theCommandRouteStopsWhileAnEntryStillNamesAKeyFile() throws {
        let check = try Script("sand-host-bootstrap.sh").body(of: "check_key_route")

        #expect(Self.inOrder(check, [
            "if [[ $key_route == command ]]; then",
            "! planned_config_sets privateKeyPath || die \"--key-route command writes no key file, but sand.yml names a key with privateKeyPath;",
            "if planned_config_sets privateKeyCommand; then",
            "note \"sand.yml names every key with privateKeyCommand, so configure fetches no key and writes no key file\"",
            "\n    else\n",
            "note \"--key-route command, so configure fetches no key and writes no key file; sand.yml names no key with privateKeyCommand\"",
            "\n    fi\n  elif [[ -n $key_source ]]",
        ]))
    }

    @Test func theFileRouteStopsWhenTheKeyFileItWouldWriteIsOneTheConfigNeverReads() throws {
        let check = try Script("sand-host-bootstrap.sh").body(of: "check_key_route")

        #expect(Self.inOrder(check, [
            "elif [[ -n $key_source ]] && ! planned_config_sets privateKeyPath && planned_config_sets privateKeyCommand; then",
            "die \"sand.yml names every key with privateKeyCommand, and sand loads a key only from where the config names it,",
            "run with --key-route command",
        ]))
    }

    @Test func theKeySettingIsFoundOutsideCommentsByAReaderThatTakesAllItsInput() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let sets = bootstrap.body(of: "sets_key").joined(separator: "\n")

        #expect(sets.contains("awk -v key=\"$1\" '{ sub(/(^|[ \\t])#.*/, \"\") }"))
        #expect(sets.contains(#"$0 ~ "(^|[ \t{,])[\"\047]?" key "[\"\047]?[ \t]*:""#))
        #expect(!sets.contains("grep"))
        #expect(Self.inOrder(bootstrap.body(of: "config_sets"), ["sudo -u \"$1\" -H env \"PATH=$PATH\" cat \"$2\" 2>/dev/null | sets_key \"$3\""]))
        #expect(Self.inOrder(bootstrap.body(of: "planned_config_sets"), [
            "if [[ -f $work/sand.yml ]]; then",
            "sets_key \"$1\" <\"$work/sand.yml\"",
            "else",
            "config_sets \"$run_user\" \"$run_home/sand.yml\" \"$1\"",
        ]))
    }

    @Test func configureNeitherLooksForNorRemovesAKeyFileItDidNotWrite() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let configure = bootstrap.body(of: "phase_configure")

        #expect(Self.inOrder(configure, [
            "[[ -z $key_source ]] || place_file \"$work/github-app.pem\" \"$config_dir/github-app.pem\" 400",
            "[[ -z $config_source ]] || place_file \"$work/sand.yml\" \"$config\" 600",
            "note \"validating $config\"",
        ]))
        #expect(!configure.contains("test -f \"$config_dir/github-app.pem\""))
        #expect(!bootstrap.matches(#"\brm\b.*github-app\.pem"#))
    }

    @Test func aKeyFileTheConfigDoesNotNameIsNoPartOfWhatSandRunsFrom() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "runner_state"), [
            "if config_sets \"$user\" \"$home/sand.yml\" privateKeyPath; then",
            "print -r -- \"github-app.pem $(user_file_sha \"$user\" \"$home/.config/sand/github-app.pem\")\"",
            "fi",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "planned_runner_state"), [
            "print -r -- \"sand.yml",
            "if ! planned_config_sets privateKeyPath; then",
            "return 0",
            "elif [[ -f $work/github-app.pem ]]; then",
        ]))
    }

    // The record lists the key file only when the config that was started names it, and changed_parts reports a line
    // the record lacks, so a sand that reloaded onto a config naming the key file would otherwise count as changed. A
    // recorded key line stays, so a key file that changed under a sand whose config named it still counts.
    @Test func aSandThatLoadedAnotherConfigByItselfRunsOnTheKeyFileChangedBeforeThatLoad() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let state = bootstrap.body(of: "running_state")

        #expect(Self.inOrder(state, [
            "pem=$run_home/.config/sand/github-app.pem",
            "line=$(running_sand) || { print -r -- \"$1\"; return 0; }",
            "for entry in ${(f)1}; do",
            "sand.yml) lines+=(\"sand.yml $sha\") ;;",
            "*) lines+=(\"$entry\") ;;",
            "done\n  if [[ $'\\n'$1$'\\n' != *$'\\n'\"sand.yml $sha\"$'\\n'* && $'\\n'$1 != *$'\\n'\"github-app.pem \"* ]] &&\n    since=$(job_started_at \"$runner_label\") && loaded=$(served_since \"$since\" \"$(sand_log)\") && changed_before \"$pem\" \"$loaded\"; then\n    lines+=(\"github-app.pem $(user_file_sha \"$run_user\" \"$pem\")\")\n  fi\n  print -r -- ${(F)lines}",
        ]))
        #expect(!state.contains { $0.contains("github-app.pem)") })
        // A rename or a copy that keeps the modification time would hide a new key from %m.
        #expect(Self.inOrder(bootstrap.body(of: "changed_before"), [
            "link=$(as_user stat -f %c \"$1\" 2>/dev/null) && target=$(as_user stat -L -f %c \"$1\" 2>/dev/null) || return 1",
            "[[ $(utc_time $(( link > target ? link : target ))) < $2 ]]",
        ]))
        #expect(!bootstrap.contains("stat -L -f %m"))
        // Both times compare as text, so they need the same form.
        #expect(bootstrap.body(of: "utc_time").contains("  date -u -r \"$1\" +%Y-%m-%dT%H:%M:%S"))
        #expect(bootstrap.body(of: "served_since").contains { $0.contains("{ last = substr($1, 1, 19) }") })
    }

    @Test func verifySaysThatDoctorRunsTheKeyCommandAsTheRunUser() throws {
        let verify = try Script("sand-host-bootstrap.sh").body(of: "phase_verify")

        #expect(Self.inOrder(verify, [
            "if config_sets \"$run_user\" \"$config\" privateKeyCommand; then",
            "note \"sand doctor, which loads each key and so runs each privateKeyCommand as $run_user\"",
            "else",
            "note \"sand doctor\"",
            "as_user sand doctor --config \"$config\"",
        ]))
    }

    @Test func theStoreOptionsAreCheckedBeforePrepareSoPhaseAllFailsBeforeALongInstall() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let check = try #require(bootstrap.index(of: "  configure|all) select_store ;;"))
        let prepare = try #require(bootstrap.index(of: "prepare"))

        #expect(check < prepare)
        #expect(Self.inOrder(bootstrap.body(of: "select_store"), ["die \"--region is required with $option\"", "require_match \"$option\" \"$store_prefix\" \"$pattern\""]))
    }

    @Test func aSecretNameStartingWithAHyphenIsRefusedSinceTheAWSCLIWouldReadItAsAnOption() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let patterns = bootstrap.code.compactMap { line -> String? in
            guard let range = line.range(of: "store_kind=secret pattern='[^']+'", options: .regularExpression) else {
                return nil
            }
            return String(line[range].dropFirst("store_kind=secret pattern='".count).dropLast())
        }

        #expect(patterns.count == 2)
        for pattern in patterns {
            let regex = try NSRegularExpression(pattern: pattern)
            func accepts(_ value: String) -> Bool {
                regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
            }
            #expect(!accepts("-x/y") && !accepts("--debug"), "\(pattern)")
            #expect(accepts("sand/prod"), "\(pattern)")
        }
    }

    @Test func verifyAndTheGuidesRunDoctorWithConfigSinceWithoutItAMissingSandYmlIsOnlyAWarning() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let docs = Self.directory.deletingLastPathComponent()

        #expect(bootstrap.index(of: "  as_user sand doctor --config \"$config\"") != nil)
        #expect(!bootstrap.matches(#"(as_user +|^\s*|[;&|(]\s*)(\S*/)?sand doctor(?! --config)"#))
        for guide in ["headless-mac.md", "ec2-mac.md", "signed-in-mac.md"] {
            let lines = try String(contentsOf: docs.appendingPathComponent(guide), encoding: .utf8).components(separatedBy: "\n")
            #expect(lines.contains { $0.contains("sand doctor --config") }, "\(guide)")
            #expect(!lines.contains { $0.range(of: "sand doctor(`|\\)|$)", options: .regularExpression) != nil }, "\(guide)")
        }
    }

    // MARK: Draining to a stop

    @Test func phaseStopRefusesAnOldSandBeforeItDisablesSignalsAndTakesTheJobOut() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "phase_stop"), [
            "sand_pid >/dev/null || die",
            "require_drain_stop",
            "send_drain_request \"$pid\"",
            "while true; do",
            "unload_job \"$runner_label\"",
            "vms=$(running_vms)",
        ]))
        // A second run against a sand already draining disables the job too, without a second signal.
        #expect(Self.inOrder(bootstrap.body(of: "phase_stop"), [
            "if state=$(drain_state \"$since\"); then",
            "launchctl disable \"system/$runner_label\"",
            "else",
            "require_drain_stop",
            "send_drain_request \"$pid\"",
            "fi",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "send_drain_request"), [
            "stop_disabled=1",
            "launchctl disable \"system/$runner_label\"",
            "launchctl kill SIGUSR1 \"system/$runner_label\"",
            "stop_disabled=0",
        ]))
    }

    // A stop that ends after the disable but before the signal would leave a serving sand that no reboot starts again.
    @Test func aStopThatEndsBeforeItsSignalEnablesTheJobAgain() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "finish"), [
            "(( ZSH_SUBSHELL == 0 )) || return 0",
            "(( stop_disabled == 0 )) || launchctl enable \"system/$runner_label\" || true",
            "stop_disabled=0",
            "explained=1",
        ]))
    }

    @Test func theDrainCheckAsksTheRunningImageForItsRunHelp() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let check = bootstrap.body(of: "require_drain_stop")

        #expect(Self.inOrder(bootstrap.body(of: "runner_drains_to_stop"), ["line=$(running_sand) || return 1", "as_user \"${line#* }\" run --help", "*SIGUSR1*"]))
        #expect(check.filter { $0.contains("SIGUSR1 would end it at once, as a kill does") }.count == 2)
    }

    // start restarts a sand only when a file it runs from changed, so an old sand on a host where nothing changed has to
    // be replaced before --reload or --restart does anything, and only a new sand can drain.
    @Test func theRefusalOfAnOldSandNamesOnlyCommandsThatReplaceIt() throws {
        let check = try Script("sand-host-bootstrap.sh").body(of: "require_drain_stop")

        #expect(Self.inOrder(check, [
            "runner_drains_to_stop && return 0",
            "if runner_watches_config; then",
            "install a newer sand with --phase install, apply it with --phase start --reload, which waits for its running jobs, or with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again\"",
            "fi",
            "install a newer sand with --phase install, apply it with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again\"",
        ]))
        #expect(!check.contains { $0.contains("stop it now") })
    }

    @Test func phaseStopWaitsForTheDoneLineSendsAgainAfterANewStartAndSaysWhatStillRunsAtItsLimit() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let stop = bootstrap.body(of: "phase_stop")

        // A second run waits for the done line since the process started, not since its own signal.
        #expect(Self.inOrder(stop, ["since=$(job_started_at \"$runner_label\") || since=$sent", "state=$(drain_state \"$since\") || state=", "stopped) break ;;"]))
        #expect(bootstrap.body(of: "drain_state").contains { $0.contains("/ drain to stop: SIGUSR1 again; sand is already stopped$/ { state = \"stopped\"") })
        // Only to sand itself, and only after a start that logged no drain: sand-launch.sh dies of SIGUSR1.
        #expect(Self.inOrder(stop, ["if [[ -z $state ]] && started_without_drain \"$sent\" && pid=$(sand_pid); then", "require_drain_stop", "sending SIGUSR1 again", "send_drain_request \"$pid\""]))
        #expect(bootstrap.body(of: "sand_pid").contains { $0.contains("== */sand ]] || return 1") })
        #expect(Self.inOrder(bootstrap.body(of: "started_without_drain"), ["{ started = 1; next }", "/ drain to stop: / { started = 0 }"]))
        // With no process for longer than launchd's ThrottleInterval, the job is loaded again so a sand takes up the VMs.
        #expect(bootstrap.index(of: "readonly restart_wait=45") != nil)
        #expect(Self.inOrder(stop, ["elif (( (gone += 10) > restart_wait )); then", "reload_job_for_drain"]))
        let reload = bootstrap.body(of: "reload_job_for_drain")
        #expect(Self.inOrder(reload, [
            "loading $runner_label again so that it takes up its VMs and finishes the drain",
            "unload_job \"$runner_label\"",
            "launchctl enable \"system/$runner_label\"",
            "launchctl bootstrap system \"$runner_plist\"",
            "record_loaded \"$runner_label\" \"$(runner_state)\"",
            "launchctl disable \"system/$runner_label\"",
        ]))
        // finish() would enable the job again under a sand that never got SIGUSR1.
        #expect(!reload.contains { $0.contains("stop_disabled") })
        #expect(Self.inOrder(stop, ["incomplete)", "unload_job \"$runner_label\"", "die \"sand gave up on its runners: $line"]))
        // At the limit, the message depends on whether the sand that runs now has logged its drain.
        #expect(Self.inOrder(stop, ["while true; do\n    state=\n    if pid=$(job_pid \"$runner_label\"); then"]))
        #expect(Self.inOrder(stop, [
            "if (( stop_timeout > 0 && waited >= stop_timeout )); then",
            "[[ -z $state ]] || die \"sand still waits for its running jobs after ${stop_timeout}s ($(last_reload_line \"$sent\" \" drain to stop waiting for \"",
            "die \"sand has not logged that it drains to a stop ${stop_timeout}s after the request; it does once it has started, and it keeps the request in $(stop_request), so a sand that starts again drains to a stop too.",
            "fi",
            "sleep 10",
        ]))
        #expect(Self.inOrder(stop, ["if line=$(last_reload_line \"$sent\" \" drain to stop waiting for \"); then", "note \"sand: $line\""]))
        #expect(Self.inOrder(stop, ["vms=$(running_vms) || die", "[[ -z $vms ]] || die \"$runner_label is stopped and disabled, but these VMs still run: $vms"]))
    }

    // The states the stop waits for, each from the line sand writes for it.
    @Test func theDrainStateComesFromTheExactLinesSandWrites() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "drain_state"), [
            "  as_user awk -v since=\"$1\" '\n",
            "    $1 < since || $3 != \"sand.reload\" { next }\n",
            "    / drain to stop: done; / || / drain to stop: SIGUSR1 again; sand is already stopped$/ { state = \"stopped\"; next }\n",
            "    / drain to stop: incomplete; / { if (state != \"stopped\") state = \"incomplete\"; next }\n",
            "    / drain to stop: started by / { if (state == \"\") state = \"draining\" }\n",
            "    END { if (state == \"\") exit 1; print state }' \"$(sand_log)\" 2>/dev/null",
        ]))
    }

    // sand keeps the request in its state directory, and start deletes it there before it loads the job.
    @Test func theRequestFileIsWhereSandKeepsIt() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let home = URL(fileURLWithPath: "/home-of-the-run-user")
        let sand = OnDemandStateStore.defaultDirectory(home: home).appendingPathComponent(StopRequest.fileName).path

        #expect(bootstrap.body(of: "stop_request") == [
            "stop_request() {",
            "  print -r -- \"\(sand.replacingOccurrences(of: home.path, with: "$run_home"))\"",
            "}",
        ])
    }

    @Test func stopWithTheJobNotLoadedStillLooksForVMsThatRunAJob() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "phase_stop"), ["if ! job_loaded \"$runner_label\"; then", "stop_unloaded", "return 0"]))
        #expect(Self.inOrder(bootstrap.body(of: "stop_unloaded"), ["launchctl disable \"system/$runner_label\"", "vms=$(running_vms) || die", "[[ -z $vms ]] || die", "note"]))
        #expect(Self.inOrder(bootstrap.body(of: "running_vms"), [
            "list=$(as_user tart list --format json) || return 1",
            "while name=$(print -r -- \"$list\" | plutil -extract \"$i.Name\" raw -o - - 2>/dev/null); do",
            "[[ $(print -r -- \"$list\" | plutil -extract \"$i.Running\" raw -o - - 2>/dev/null) != true ]] || names+=(\"$name\")",
            "print -r -- ${(j:, :)names}",
        ]))
    }

    // A sand that launchd starts while the request is there drains at once, so the request goes before the job is
    // enabled, and a refused start leaves a job that a stop disabled as it was.
    @Test func phaseStartDeletesTheRequestBeforeItEnablesTheJobAndStartsAgainASandStoppedByADrain() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let start = bootstrap.body(of: "phase_start")

        #expect(Self.inOrder(start, [
            "if job_loaded \"$runner_label\" && state=$(runner_drain_state); then",
            "if [[ $state != draining ]]; then",
            "stopped after a drain; starting it again",
            "unload_job \"$runner_label\"",
            "elif (( restart )); then",
            "restarting $runner_label, which is draining to a stop; this stops its VMs and any job in them",
            "unload_job \"$runner_label\"",
            "else",
            "die \"$(draining_refusal)\"",
            "if as_user test -e \"$(stop_request)\"; then\n    note \"removing $(stop_request), which kept sand from serving after a drain to stop\"",
            "as_user rm -f \"$(stop_request)\"",
            "changed_parts \"$(running_state \"$was\")\" \"$(runner_state)\"",
            "die \"$(restart_refusal \"its $runner_changes changed since it was started\" \"$runner_changes\")\"\n    fi\n  fi\n  launchctl enable \"system/$runner_label\"\n  if [[ -f $pf_plist ]]; then",
            "reload_runner",
            "launchctl bootstrap system \"$runner_plist\"",
        ]))
        #expect(start.filter { $0.contains("launchctl enable") && !Script.isComment($0) }.count == 1)
        #expect(Self.inOrder(bootstrap.body(of: "refuse_unasked_restart"), ["if state=$(runner_drain_state); then", "die \"$(draining_refusal)\"", "return 0", "changed_parts"]))
        #expect(Self.inOrder(bootstrap.body(of: "reload_runner"), ["! state=$(runner_drain_state) || die", "launchctl kill SIGHUP"]))
        #expect(bootstrap.body(of: "reload_outcome").contains { $0.contains("/ drain to stop: SIGHUP ignored; /") })
        #expect(Self.inOrder(bootstrap.body(of: "phase_verify"), ["state = running", "if state=$(runner_drain_state); then", "has drained to a stop and serves nothing", "is draining to a stop"]))
    }

    // With no sand process the log cannot say whether sand drained, and enabling the job need not start it. With the
    // request there and no drain logged, the process has not taken it yet and will drain. Either way start loads the job
    // again, and when a drain asked for the stop, a serving sand would stop VMs that may still run its jobs.
    @Test func phaseStartLoadsAgainAJobWhereNoSandServesAndRefusesWhileVMsFromItsDrainRun() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let start = bootstrap.body(of: "phase_start")

        #expect(bootstrap.body(of: "runner_has_no_sand") == [
            "runner_has_no_sand() {",
            "  as_user test -e \"$(stop_request)\" || ! job_pid \"$runner_label\" >/dev/null",
            "}",
        ])
        #expect(bootstrap.body(of: "refuse_vms_after_drain").filter { !Script.isComment($0) } == [
            "refuse_vms_after_drain() {",
            "  (( ! restart )) && as_user test -e \"$(stop_request)\" || return 0",
            "  local vms",
            "  vms=$(running_vms) || die \"$1, and tart list failed as $run_user; check tart list for VMs that may hold a job, and run --phase start --restart once their jobs have ended\"",
            "  [[ -z $vms ]] || die \"$1, and these VMs still run: $vms; they may hold a job, so run --phase start --restart once their jobs have ended, or now to stop them and any job in them\"",
            "}",
        ])
        #expect(Self.inOrder(start, [
            "die \"$(draining_refusal)\"",
            "    fi\n  elif job_loaded \"$runner_label\" && runner_has_no_sand; then",
            "    refuse_vms_after_drain \"$runner_label is loaded with no sand serving after a drain\"\n    note \"$runner_label is loaded but no sand serves in it; loading it again\"\n    unload_job \"$runner_label\"",
            "  elif ! job_loaded \"$runner_label\"; then\n    refuse_vms_after_drain \"$runner_label is not loaded after a drain\"\n  fi\n  if as_user test -e \"$(stop_request)\"; then",
            "launchctl enable \"system/$runner_label\"",
            "    if job_loaded \"$runner_label\"; then\n      note \"$runner_label is already loaded and up to date\"",
        ]))
        // Phase all refuses before install for the same VMs, and not for changes to a job that start loads again anyway.
        #expect(Self.inOrder(bootstrap.body(of: "refuse_unasked_restart"), [
            "(( restart == 0 )) || return 0",
            "  if ! job_loaded \"$runner_label\"; then\n    refuse_vms_after_drain \"$runner_label is not loaded after a drain\"\n    return 0\n  fi",
            "die \"$(draining_refusal)\"",
            "return 0",
            "  if runner_has_no_sand; then\n    refuse_vms_after_drain \"$runner_label is loaded with no sand serving after a drain\"\n    return 0\n  fi\n  was=$(loaded_state \"$runner_label\") || return 0",
        ]))
        // The stop names the command that start then accepts for VMs left after a drain.
        #expect(bootstrap.body(of: "stop_unloaded").contains { $0.contains("once their jobs have ended, run --phase start --restart, which cleans them up, and then --phase stop\"") })
        #expect(bootstrap.body(of: "phase_stop").contains { $0.contains("so do not reboot before their jobs have ended. Then run --phase start --restart to serve again, which cleans them up\"") })
    }

    @Test func usageAndOptionsNameTheStopPhaseAndItsTimeout() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let all = try #require(bootstrap.index(of: "  all)"))

        #expect(bootstrap.index(of: "  stop       drain sand (SIGUSR1): it takes no new jobs, lets its running jobs finish and stops its VMs;") != nil)
        #expect(bootstrap.index(of: "  --stop-timeout SEC    how long stop waits for sand's running jobs (default 0, no limit)") != nil)
        #expect(bootstrap.index(of: "        --stop-timeout) stop_timeout=$2 ;;") != nil)
        #expect(bootstrap.contains("|--reload-timeout|--stop-timeout)"))
        #expect(bootstrap.index(of: "require_match --stop-timeout \"$stop_timeout\" '^[0-9]+$'") != nil)
        #expect(bootstrap.contains("[[ $phase != stop ]] || (( restart == 0 && reload == 0 && reload_timeout == 0 )) || die"))
        #expect(bootstrap.index(of: "  install|start|verify|stop) ;;") != nil)
        #expect(bootstrap.index(of: "  stop) phase_stop ;;") != nil)
        #expect(!bootstrap.lines[all...].contains { $0.contains("phase_stop") })
    }

    // MARK: sand-guest-imds.pf

    static func pfRules() throws -> [String] {
        try Script("sand-guest-imds.pf").code.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    @Test func theMetadataBlockNamesNoInterfaceOrRangeSinceSoftnetCanTakeTheBridgeTheDefaultNetworkHad() throws {
        #expect(try Self.pfRules() == [
            "block drop in quick inet from any to 169.254.169.254",
            "block drop in quick inet6 from any to fd00:ec2::254",
        ])
    }

    @Test func theLoaderAndVerifyLookForTheMetadataRulesAsTheFileWritesThem() throws {
        let rules = try Self.pfRules()
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let start = try #require(bootstrap.index(of: "readonly pf_block_rules=("))
        let end = try #require(bootstrap.index(of: ")", after: start))
        let verified = bootstrap.lines[(start + 1)..<end].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " '")) }
        let counter = try Script("sand-pf-load.sh").body(of: "count_block_rules").joined(separator: "\n")
        let pattern = try #require(counter.firstMatch(of: /grep -Ec '([^']+)'/)?.1)

        #expect(verified == rules)
        #expect(Self.inOrder(bootstrap.body(of: "phase_verify"), ["for rule in $pf_block_rules; do", "*$'\\n'\"$rule\"$'\\n'*", "done"]))
        #expect(rules.allSatisfy { $0.range(of: String(pattern), options: .regularExpression) != nil })
        #expect(!bootstrap.contains("--guest-if"))
        #expect(!bootstrap.contains("--guest-net"))
        #expect(!bootstrap.contains("@GUEST_"))
    }

    @Test func theBootstrapInstallsThePrivateCopyOfTheMetadataRulesThatPfctlChecked() throws {
        let install = try Script("sand-host-bootstrap.sh").body(of: "install_pf_rules")

        #expect(Self.inOrder(install, [
            "cp \"$files_dir/sand-guest-imds.pf\" \"$work/guest-imds.pf\"",
            "pfctl -n -a \"$pf_anchor\" -f \"$work/guest-imds.pf\"",
            "install_root_file 644 \"$work/guest-imds.pf\" \"$pf_rules\"",
        ]))
        #expect(!install.contains { $0.contains("-f \"$files_dir/sand-guest-imds.pf\"") })
        #expect(!install.contains { $0.contains("install_root_file 644 \"$files_dir/sand-guest-imds.pf\"") })
    }

    // MARK: user-data.sh

    @Test func userDataLeavesEveryChoiceToALineThatIsCommentedInOrOutWithTheSameDefaults() throws {
        let userData = try Script("user-data.sh")
        let commented = ["#SSM_PREFIX=/sand/prod", "#SECRETS_PREFIX=sand/prod", "#KEY_SECRET=sand/prod/github-app-private-key",
                         "#CONFIG_SECRET=sand/prod/sand.yml", "#KEY_COMMAND=1", "#SOFTNET=1"]
        let firstCode = try #require(userData.index(of: "export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"))

        for line in commented + ["KEY_FILE=1", "BLOCK_IMDS=1"] {
            let index = try #require(userData.index(of: line), "\(line)")
            #expect(index < firstCode && Script.isComment(userData.lines[index - 1]), "\(line)")
        }
        // With set -u, a variable whose line is commented out stops the script unless it is read with a default. Only an
        // args+= line, which runs after a check that read the variable with one, reads it bare.
        for name in ["SSM_PREFIX", "SECRETS_PREFIX", "KEY_SECRET", "CONFIG_SECRET", "KEY_FILE", "KEY_COMMAND", "SOFTNET", "BLOCK_IMDS"] {
            let unguarded = userData.code.filter { $0.range(of: "\\$\(name)\\b|\\$\\{\(name)\\}", options: .regularExpression) != nil }
            #expect(unguarded.allSatisfy { $0.hasPrefix("  args+=(") }, "\(name): \(unguarded)")
        }
        #expect(userData.contains("if [[ ${BLOCK_IMDS:-0} == 1 ]]; then"))
        #expect(userData.contains("if [[ ${SOFTNET:-0} == 1 ]]; then"))
    }

    @Test func userDataStopsUnlessExactlyOneStoreAndOneKeyRouteAreLeftIn() throws {
        let userData = try Script("user-data.sh")
        let download = try #require(userData.firstCodeIndex(containing: "curl $curl_opts"))
        let stores = try #require(userData.index(of: "stores=(${SSM_PREFIX:+ssm} ${SECRETS_PREFIX:+prefix} ${${KEY_SECRET:-${CONFIG_SECRET:-}}:+secrets})"))
        let routes = try #require(userData.index(of: "[[ ${KEY_COMMAND:-0} != 1 ]] || routes+=(command)"))
        let secret = try #require(userData.index(of: "if [[ $routes == command && -n ${KEY_SECRET:-} ]]; then"))

        #expect(userData.index(of: "[[ ${KEY_FILE:-0} != 1 ]] || routes+=(file)") == routes - 1)
        #expect(userData.lines[routes + 1] == "if (( ${#routes} != 1 )); then")
        #expect(userData.lines[routes + 2].contains("exactly one of the KEY_FILE and KEY_COMMAND lines"))
        #expect(userData.lines[routes + 3] == "  exit 1")
        #expect(userData.lines[stores + 2].contains("exactly one of the SSM_PREFIX line, the SECRETS_PREFIX line, or the KEY_SECRET and CONFIG_SECRET lines"))
        #expect(userData.lines[stores + 3] == "  exit 1")
        #expect(userData.lines[secret + 1].contains("comment out the KEY_SECRET line"))
        #expect(userData.lines[secret + 2] == "  exit 1")
        #expect(stores < routes && routes < secret && secret < download)
    }

    @Test func userDataPassesTheCommandRouteOnlyWhenKeyCommandIsLeftIn() throws {
        let userData = try Script("user-data.sh")

        #expect(Self.inOrder(userData.lines, ["if [[ $routes == command ]]; then", "args+=(--key-route command)", "fi", "exec \"$dir/sand-host-bootstrap.sh\""]))
        #expect(userData.code.filter { $0.contains("--key-route") } == ["  args+=(--key-route command)"])
    }

    @Test func userDataQuotesItsArgumentsSoAnEmptyValueCannotShiftTheOnesAfterIt() throws {
        let userData = try Script("user-data.sh")

        #expect(userData.index(of: "exec \"$dir/sand-host-bootstrap.sh\" \"${args[@]}\"") != nil)
        #expect(!userData.matches(#"sand-host-bootstrap\.sh"? +\$args"#))
    }
}
