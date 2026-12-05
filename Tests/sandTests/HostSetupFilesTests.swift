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

    // MARK: The guides that show these files

    static func guide(_ name: String) throws -> String {
        try String(contentsOf: directory.deletingLastPathComponent().appendingPathComponent(name), encoding: .utf8)
    }

    static func codeBlocks(_ text: String) -> [String] {
        text.components(separatedBy: "```").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
    }

    @Test func theHeadlessGuideShowsTheWrapperAndTheJobAsTheyAre() throws {
        let guide = try Self.guide("headless-mac.md")
        let wrapper = try String(contentsOf: Self.directory.appendingPathComponent("sand-launch.sh"), encoding: .utf8)
        let plist = try String(contentsOf: Self.directory.appendingPathComponent("dev.sand.runner.plist"), encoding: .utf8)

        #expect(guide.contains("```sh\n\(wrapper)```\n"))
        #expect(guide.contains("```xml\n\(plist)```\n"))
    }

    @Test func theEC2GuideShowsThePfRulesAndTheirJobAsTheyAre() throws {
        let guide = try Self.guide("ec2-mac.md")
        let rules = try String(contentsOf: Self.directory.appendingPathComponent("sand-guest-imds.pf"), encoding: .utf8)
        let plist = try String(contentsOf: Self.directory.appendingPathComponent("dev.sand.pf-guest-imds.plist"), encoding: .utf8)

        #expect(guide.contains("```text\n\(rules)```\n"))
        #expect(guide.contains("```xml\n\(plist)```\n"))
    }

    @Test func theEC2GuidesChecksumCommandListsEveryFileThatUserDataChecks() throws {
        let sums = try String(contentsOf: Self.directory.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let listed = Set(sums.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) })
        let block = try #require(Self.codeBlocks(try Self.guide("ec2-mac.md")).first { $0.contains("> SHA256SUMS") })
        let command = try #require(block.replacingOccurrences(of: "\\\n", with: " ").components(separatedBy: "\n").first { $0.contains("> SHA256SUMS") })
        let words = command.split(separator: " ").map(String.init)
        let named = words.dropFirst(3).dropLast(2)

        #expect(words.prefix(3) == ["shasum", "-a", "256"] && words.suffix(2) == [">", "SHA256SUMS"], "\(command)")
        #expect(named.count == listed.count && Set(named) == listed, "\(command)")
    }

    // A pasted block runs every line even after one fails, so a failed check must leave the script unrunnable.
    @Test func theEC2GuideMakesTheBootstrapRunnableOnlyAfterItsFilesPassTheirChecksums() throws {
        let blocks = Self.codeBlocks(try Self.guide("ec2-mac.md"))
        let download = try #require(blocks.first { $0.contains("shasum -a 256 -c SHA256SUMS") })

        #expect(download.contains("\nFILES_SHA256=<"))
        #expect(download.contains("\necho \"$FILES_SHA256  SHA256SUMS\" | shasum -a 256 -c - && shasum -a 256 -c SHA256SUMS && chmod 755 sand-host-bootstrap.sh\n"))
    }

    // A pasted block runs every line even after one fails, so each check has to stop the commands after it by itself.
    @Test func theHeadlessGuideInstallsNothingAfterAFailedChecksumOrValidation() throws {
        let blocks = Self.codeBlocks(try Self.guide("headless-mac.md"))
        let install = try #require(blocks.first { $0.contains("shasum -a 256 -c") }).components(separatedBy: "\n")
        let download = try #require(install.firstIndex { $0.contains("curl ") })
        let link = try #require(install.firstIndex { $0.contains("sudo mv -fh /usr/local/bin/sand.new /usr/local/bin/sand") })
        let place = try #require(blocks.first { $0.contains("sand validate --config") }).components(separatedBy: "\n")
        let config = try #require(place.firstIndex { $0.contains("install -m 600 ") })
        let validate = try #require(place.firstIndex { $0.contains("sand validate --config") })

        #expect(download < link && install[download..<link].allSatisfy { $0.hasSuffix(" &&") }, "\(install)")
        #expect(Self.inOrder(install, [
            "shasum -a 256 -c", "tar -xzf ", "sudo install -d ", "sudo install -m 755 sand ",
            "sudo ln -s ", " /usr/local/bin/sand.new &&", "sudo mv -fh ",
        ]))
        #expect(!install.contains { $0.range(of: "ln -s[a-z]*f", options: .regularExpression) != nil })
        #expect(config < validate && place[config..<validate].allSatisfy { $0.hasSuffix(" &&") }, "\(place)")
        #expect(Self.inOrder(place, ["install -m 600 ", "install -m 400 ", "sand validate --config"]))
    }

    @Test func theHeadlessGuideRestartsOnlyOnceLaunchdHasUnloadedTheJob() throws {
        let restart = try #require(Self.codeBlocks(try Self.guide("headless-mac.md")).first { $0.contains("launchctl bootstrap system") && $0.contains("bootout") })

        #expect(Self.inOrder(restart.components(separatedBy: "\n"), [
            "sudo launchctl bootout system/dev.sand.runner",
            "while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done",
            "sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist",
        ]), "\(restart)")
    }

    // SIGHUP stops a sand that cannot reload, and the installed binary may already be newer than the running one, so the
    // check reads the running process's arguments, as the bootstrap does.
    @Test func theHeadlessGuideChecksTheRunningSandBeforeASIGHUP() throws {
        let reload = try #require(try Self.guide("headless-mac.md").components(separatedBy: "\n## ").first { $0.hasPrefix("Reload\n") })
        let wrapper = try Script("sand-launch.sh")

        #expect(reload.contains("`pgrep -lf -u \"$SAND_USER\" 'sand run'`") && reload.contains("`--watch-config`"))
        #expect(!reload.contains("--help"))
        #expect(wrapper.contains("exec /usr/local/bin/sand run $watch "))
        #expect(try Script("sand-host-bootstrap.sh").body(of: "runner_watches_config").contains { $0.contains("*\" --watch-config \"*") })
    }

    @Test func theKeyStoreCheckUnderLaunchdUsesThePathTheJobSets() throws {
        let plist = try Script("dev.sand.runner.plist").lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let key = try #require(plist.firstIndex(of: "<key>PATH</key>"))
        let path = plist[key + 1].replacingOccurrences(of: "<string>", with: "").replacingOccurrences(of: "</string>", with: "")
        let check = try #require(Self.codeBlocks(try Self.guide("key-stores.md")).first { $0.contains("env -i") })

        #expect(path.hasPrefix("/") && check.contains(" PATH=\(path) "), "\(path)")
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
