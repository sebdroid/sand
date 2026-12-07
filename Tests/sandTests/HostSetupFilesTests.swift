import Foundation
import Testing
@testable import sand

// The EC2 Mac setup files set up a real host, so these checks only read them, apart from a copy of user-data.sh and a
// few functions of the setup script that run against stubs as the test's user. Each one pins the statements a fix
// added and their order, and some pin message text, so a comment can change freely but a renamed function, a
// reworded message or a reshaped statement means updating the check.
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

    static func run(_ executable: String, _ arguments: [String], in folder: URL = directory, environment: [String: String]? = nil) async throws -> (status: Int32, output: String) {
        let run = try await runChild(executable, arguments, in: folder, environment: environment, mergingErrors: true)
        return (run.status, run.stdout)
    }

    // MARK: Every file

    @Test func everyHostFileMatchesSHA256SUMSSinceUserDataRefusesTheFilesOtherwise() async throws {
        let sums = try String(contentsOf: Self.directory.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let listed = sums.split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) }
        let names = listed.compactMap(\.last)
        let present = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path)
            .filter { !$0.hasPrefix(".") && $0 != "SHA256SUMS" && $0 != "user-data.sh" }
        let computed = try await Self.run("/usr/bin/shasum", ["-a", "256"] + names)

        #expect(computed.status == 0, "\(computed.output)")
        #expect(computed.output.split(separator: "\n").map { $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) } == listed)
        #expect(Set(names) == Set(present))
    }

    @Test func aHostScriptOrPlistThatDoesNotParseWouldStopTheHostSetup() async throws {
        for script in ["sand-host-bootstrap.sh", "sand-launch.sh", "sand-pf-load.sh", "user-data.sh"] {
            let result = try await Self.run("/bin/zsh", ["-n", script])
            #expect(result.status == 0, "\(script): \(result.output)")
        }
        for plist in ["dev.sand.runner.plist", "dev.sand.pf-guest-imds.plist"] {
            let result = try await Self.run("/usr/bin/plutil", ["-lint", plist])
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

    // The wrapper only runs sand run, with every argument it was given after its own, so the job's first start pulls
    // the images. The copy runs sand and security as fakes; PATH leaves out /usr/bin.
    @Test(arguments: [
        ([], ["run", "--watch-config", "--config", "@HOME@/sand.yml"]),
        (["prepare", "--log-level", "debug"], ["run", "--watch-config", "--config", "@HOME@/sand.yml", "prepare", "--log-level", "debug"]),
    ])
    func theWrapperRunsSandRunOnTheJobsConfigWithItsArguments(_ arguments: [String], expected: [String]) async throws {
        let folder = try TemporaryFolders.make("wrapper")
        let bin = folder.appendingPathComponent("bin")
        let home = folder.appendingPathComponent("home")
        let called = folder.appendingPathComponent("called")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let fakes = [
            "security": "#!/bin/sh\nexit 0\n",
            "sand": "#!/bin/sh\n[ \"$1 $2\" = \"run --help\" ] && { echo '--watch-config'; exit 0; }\nfor a in \"$@\"; do echo \"$a\"; done > '\(called.path)'\n",
        ]
        for (name, text) in fakes {
            let url = bin.appendingPathComponent(name)
            try Data(text.utf8).writeUnsynced(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let wrapper = try String(contentsOf: Self.directory.appendingPathComponent("sand-launch.sh"), encoding: .utf8)
        #expect(wrapper.components(separatedBy: "/usr/local/bin/sand ").count == 3)
        let copy = folder.appendingPathComponent("sand-launch.sh")
        try wrapper.replacingOccurrences(of: "/usr/local/bin/sand ", with: bin.appendingPathComponent("sand").path + " ").writeUnsynced(to: copy, atomically: true)

        let result = try await Self.run("/bin/zsh", [copy.path] + arguments, in: folder, environment: ["HOME": home.path, "PATH": "\(bin.path):/bin"])

        #expect(result.status == 0, "\(result.output)")
        let recorded = try String(contentsOf: called, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(recorded == expected.map { $0.replacingOccurrences(of: "@HOME@", with: home.path) })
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

    // Only a host that boots more than about 253 VMs a day needs the lease, so the sizing page is the only one that sets
    // it, and the headless page's table sends the script's step there.
    @Test func theGuidesAddTheDHCPLeaseTimeToBootpdAsTheBootstrapDoes() throws {
        let root = Self.directory.deletingLastPathComponent().deletingLastPathComponent()
        let pages = try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("docs").path).filter { $0.hasSuffix(".md") }
        let command = "sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict-add DHCPLeaseTimeSecs -int 600"

        #expect(!pages.isEmpty)
        var setting: [String] = []
        for page in ["README.md"] + pages.map({ "docs/" + $0 }) {
            let text = try String(contentsOf: root.appendingPathComponent(page), encoding: .utf8)
            #expect(text.range(of: "bootpd -dict( |$)", options: .regularExpression) == nil, "\(page)")
            #expect(!text.contains("brew trust"), "\(page)")
            if text.contains("DHCPLeaseTimeSecs") {
                setting.append(page)
            }
        }
        #expect(setting == ["docs/sizing.md"])
        let sizing = try Self.guide("sizing.md")
        let section = try #require(sizing.components(separatedBy: "\n## A host that boots many VMs a day\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        #expect(section.contains("more than about 253 VMs a day"))
        #expect(section.contains("```sh\n\(command)\n```\n"))
        let row = try #require(try Self.firstBootTable().first { $0.contains("`set_dhcp_lease`") })
        #expect(row.hasSuffix("about 253 VMs a day needs | [A host that boots many VMs a day](sizing.md#a-host-that-boots-many-vms-a-day) |"), "\(row)")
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

    @Test func verifyWaitsForPollsInsteadOfAnSSHReadyLineWhenNoRunnerIsWarm() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "phase_verify"), ["if has_warm_runner \"$routes\"; then", "wait_for_ssh", "else", "wait_for_polls"]))
    }

    static let routeTypes = """
        runnerTypes:
          - { name: macos-27, vm: { source: { type: local, name: golden } } }
          - { name: agent, vm: { source: { type: local, name: agent } } }
        """
    static let onDemandRoutes = """
        github:
          - name: work
            appId: 1
            privateKeyPath: /dev/null
            organizations: [ios]
        """
    static let warmRoutes = onDemandRoutes + "\n    overrides: [{ runnerType: macos-27, warm: 1 }]"
    static let scriptEntries = """
        script:
          - { name: buildkite, runnerType: agent, warm: 2, run: exec buildkite-agent start }
        """

    // verify reads the Routes table that sand validate prints, so each config's own table goes through the script's
    // has_warm_runner, which says whether to wait for SSH to a warm VM or for polls.
    @Test(arguments: [
        ("only on-demand routes", [onDemandRoutes], false),
        ("a warm route", [warmRoutes], true),
        ("only script entries", [scriptEntries], true),
        ("on-demand routes and script entries", [onDemandRoutes, scriptEntries], true),
    ])
    func verifyWaitsForAWarmVMOnlyWhenTheRoutesTableKeepsOne(_ name: String, sections: [String], warm: Bool) async throws {
        let config = try Config.load(path: writeTempFile(contents: ([Self.routeTypes] + sections).joined(separator: "\n")).path)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let table = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)))
        let routes = try TemporaryFolders.make("routes").appendingPathComponent("validate.txt")
        try Data((["Config is valid.", ""] + table).joined(separator: "\n").utf8).writeUnsynced(to: routes)

        let run = try await Self.runFunctions(["has_warm_runner"], setup: "", call: """
            if has_warm_runner "$(<'\(routes.path)')"; then print -r -- ssh; else print -r -- polls; fi
            """)

        #expect(table.first == "Routes:", "\(name)")
        #expect(run.status == 0 && run.output == (warm ? "ssh\n" : "polls\n"), "\(name): \(run.output)\n\(table.joined(separator: "\n"))")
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

    // MARK: The configure and verify phases against fakes

    struct FunctionRun {
        let status: Int32
        let output: String
        let ticks: Int
        let folder: URL
    }

    // Runs functions of the setup script in zsh with fakes for the commands they call. launchctl gives sand pid 4242, ps
    // lists $dir/pulling as a `tart pull` that sand runs, tart lists $dir/pulled as the images it has, and sleep runs the
    // scenario's `step` for each tick instead of waiting, while `date +%s` moves 10 seconds a tick, so a wait of hours
    // takes no time. A wait still going after 2000 ticks fails with status 3.
    static func runFunctions(_ names: [String], setup: String, call: String, pullLimit: String? = nil) async throws -> FunctionRun {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let folder = try TemporaryFolders.make("functions")
        var lines = [
            "#!/bin/zsh", "set -euo pipefail", "dir='\(folder.path)'", "run_user=$(id -un)", "run_home=$dir", "work=$dir/work",
            "runner_label=dev.sand.runner", "libexec_dir=/usr/local/libexec/sand", "log_file=$dir/sand.log", "verify_timeout=60", "tick=0",
            "pull_limit=\(try pullLimit ?? Self.readonlyValue("pull_limit", in: bootstrap))",
        ]
        for name in names {
            let body = bootstrap.body(of: name)
            try #require(body.count > 2, "\(name)")
            lines += body
        }
        lines += [
            #"note() { print -r -- "note: $*"; }"#,
            #"die() { print -r -- "die: $*"; exit 1; }"#,
            #"as_user() { "$@"; }"#,
            #"launchctl() { print -r -- $'\tpid = 4242'; }"#,
            #"ps() {"#,
            #"  if [[ $* == *lstart=* ]]; then print -r -- 'Thu Jan  1 00:00:00 2026'; return 0; fi"#,
            #"  print -r -- '    1 /sbin/launchd'"#,
            #"  print -r -- '  999 tart pull ghcr.io/example/not-from-sand:latest'"#,
            #"  [[ ! -f $dir/pulling ]] || print -r -- " 4242 tart pull $(<$dir/pulling)""#,
            #"}"#,
            #"tart() { [[ $* == 'list --source oci --quiet' && -f $dir/pulled ]] && cat $dir/pulled; return 0; }"#,
            #"start_time=$(command date +%s)"#,
            #"date() { if [[ $* == +%s ]]; then print -r -- $(( start_time + tick * 10 )); else command date "$@"; fi; }"#,
            #"step() { :; }"#,
            #"sleep() { (( ++tick )); print -r -- $tick >$dir/ticks; (( tick < 2000 )) || exit 3; step $tick; }"#,
            #"logline() { print -r -- "$1 $2" >>$log_file; }"#,
            setup,
            call,
        ]
        let script = folder.appendingPathComponent("run.zsh")
        try Data(lines.joined(separator: "\n").utf8).writeUnsynced(to: script)
        let result = try await Self.run("/bin/zsh", [script.path], in: folder, environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        let ticks = (try? String(contentsOf: folder.appendingPathComponent("ticks"), encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        return FunctionRun(status: result.status, output: result.output, ticks: ticks, folder: folder)
    }

    static let verifyFunctions = [
        "job_pid", "process_started", "utc_time", "job_started_at", "served_since", "ssh_ready_since", "failed_poll_since",
        "run_started_since", "pulling_image", "pull_failed_since", "pull_in_progress", "wait_for_ssh", "wait_for_polls",
    ]
    static let started = "logline 2026-02-01T00:00:00.000Z '[info] sand === sand run start ==='"
    static let image = "ghcr.io/cirruslabs/macos-tahoe-base:latest"

    // sand pulls every image itself at its first start, and a pull outlives the job's other steps, so configure leaves
    // the images alone and only checks the config.
    @Test func theConfigurePhaseChecksTheConfigAndPullsNothing() async throws {
        let run = try await Self.runFunctions(["phase_configure"], setup: """
            key_source=key config_source=config
            read_store() { :; }
            place_file() { print -r -- "place_file $*" >>$dir/calls; }
            as_user() { print -r -- "as_user $*" >>$dir/calls; }
            """, call: "phase_configure")
        let calls = try String(contentsOf: run.folder.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").map(String.init)

        #expect(run.status == 0, "\(run.output)")
        #expect(calls.filter { $0.hasPrefix("as_user") && !$0.hasPrefix("as_user zsh -f -c") } == ["as_user sand validate --config \(run.folder.path)/sand.yml"], "\(calls)")
        #expect(!calls.contains { $0.contains("prepare") || $0.contains("sand-launch") || $0.contains("--dry-run") || $0.contains("tart") }, "\(calls)")
        #expect(run.output.hasSuffix("note: configure done\n"), "\(run.output)")
    }

    // A first start can pull for longer than --verify-timeout, so verify waits through the pull, says once a minute
    // which image, and then gives the boot its own timeout. A refresh that failed with the image cached, and a failed
    // pull of an earlier sand, change nothing.
    @Test func verifyWaitsThroughAPullWithoutCountingItAgainstItsTimeout() async throws {
        let run = try await Self.runFunctions(Self.verifyFunctions, setup: """
            logline 2025-12-01T00:00:00.000Z '[error] host.macos-26-warm1 prepare source \(Self.image) failed: an earlier sand'
            \(Self.started)
            logline 2026-02-01T00:00:00.000Z '[warning] host.macos-26-warm1 refresh image \(Self.image) failed: timed out; using cached image, retry after 300s'
            print -r -- \(Self.image) >$dir/pulling
            step() {
              (( $1 != 20 )) || rm -f $dir/pulling
              (( $1 != 22 )) || logline 2026-02-01T00:10:00.000Z '[info] host.macos-26-warm1 SSH ready after 12s'
            }
            """, call: "wait_for_ssh $log_file; print -r -- returned")

        #expect(run.status == 0 && run.output.hasSuffix("returned\n"), "\(run.output)")
        #expect(run.ticks == 22, "\(run.output)")
        #expect(run.output.components(separatedBy: "note: sand is pulling \(Self.image); verify waits for it without counting the time against --verify-timeout\n").count == 2, "\(run.output)")
        #expect(Self.inOrder(run.output.components(separatedBy: "\n"), ["still pulling \(Self.image) after 1m", "after 2m", "after 3m"]), "\(run.output)")
        #expect(!run.output.contains("after 4m") && !run.output.contains("not-from-sand"), "\(run.output)")

        let polls = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            mkdir -p $dir/.local/state/sand && print -r -- 4242 >$dir/.local/state/sand/on-demand.lock
            print -r -- \(Self.image) >$dir/pulling
            step() { (( $1 != 30 )) || rm -f $dir/pulling; }
            """, call: "wait_for_polls $log_file 30; print -r -- returned")

        #expect(polls.status == 0 && polls.output.hasSuffix("returned\n") && polls.ticks == 31, "\(polls.output)")
    }

    // A failed pull leaves the route without a VM, so verify stops at once with sand's own line instead of waiting out
    // its timeout: the warm runner's error, and the on-demand scheduler's warning.
    @Test(arguments: [
        ("wait_for_ssh $log_file", "[error] host.macos-26-warm1 prepare source \(image) failed: tart pull exited with status 1", "prepare source \(image) failed: tart pull exited with status 1"),
        ("wait_for_polls $log_file 30", "[warning] sand.scheduler prepare image \(image) failed: tart pull exited with status 1; retrying in 1m", "prepare image \(image) failed: tart pull exited with status 1; retrying in 1m"),
    ])
    func verifyStopsAtOnceWithSandsLineWhenAPullFails(_ call: String, line: String, reported: String) async throws {
        let run = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            mkdir -p $dir/.local/state/sand && print -r -- 4242 >$dir/.local/state/sand/on-demand.lock
            print -r -- \(Self.image) >$dir/pulling
            step() { (( $1 != 2 )) || { rm -f $dir/pulling; logline 2026-02-01T00:05:00.000Z '\(line)'; }; }
            """, call: call)

        #expect(run.status == 1 && run.ticks == 2, "\(run.output)")
        #expect(run.output.hasSuffix("die: sand could not pull an image, so it cannot boot a VM from it, and tries again by itself; fix the cause and run --phase verify again. It logged: \(reported)\n"), "\(run.output)")
    }

    // sand pulls a failed image again by itself and logs nothing when that works, so a failure stops verify only while
    // sand neither has the image nor pulls it again. Without that a sand that got past one registry error could never
    // pass verify again until it restarts.
    @Test(arguments: [
        ("wait_for_ssh $log_file", "[error] host.macos-26-warm1 prepare source \(image) failed: tart pull exited with status 1"),
        ("wait_for_polls $log_file 30", "[warning] sand.scheduler prepare image \(image) failed: tart pull exited with status 1; retrying in 1m"),
    ])
    func verifyPassesOnceSandHasPulledAnImageThatFailedBefore(_ call: String, line: String) async throws {
        let ready = call.hasPrefix("wait_for_ssh") ? "logline 2026-02-01T00:10:00.000Z '[info] host.macos-26-warm1 SSH ready after 12s'" : ":"
        let run = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            mkdir -p $dir/.local/state/sand && print -r -- 4242 >$dir/.local/state/sand/on-demand.lock
            logline 2026-02-01T00:01:00.000Z '\(line)'
            print -r -- \(Self.image) >$dir/pulling
            step() { (( $1 != 3 )) || { rm -f $dir/pulling; print -r -- \(Self.image) >$dir/pulled; \(ready); }; }
            """, call: "\(call); print -r -- returned")

        #expect(run.status == 0 && run.output.hasSuffix("returned\n"), "\(run.output)")
        #expect(!run.output.contains("could not pull"), "\(run.output)")
    }

    // The limit counts each pull from its own start, and verify names each image that sand moves on to.
    @Test func verifyCountsEachPullOnItsOwnWhenSandMovesToTheNextImage() async throws {
        let next = "ghcr.io/cirruslabs/macos-sequoia-base:latest"
        let run = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            print -r -- \(Self.image) >$dir/pulling
            step() { (( $1 != 10 )) || print -r -- \(next) >$dir/pulling; }
            """, call: "wait_for_ssh $log_file", pullLimit: "120")

        #expect(run.status == 1 && run.ticks == 22, "\(run.output)")
        #expect(Self.inOrder(run.output.components(separatedBy: "\n"), ["note: sand is pulling \(Self.image); verify waits for it without counting the time against --verify-timeout", "note: sand is pulling \(next); verify waits for it without counting the time against --verify-timeout"]), "\(run.output)")
        #expect(run.output.hasSuffix("die: sand is still pulling \(next) after 120s; check the host's network and free disk, then run --phase verify again\n"), "\(run.output)")
    }

    // The scheduler runs `tart list` between two pulls, so a tick that finds no pull right after one waits a tick more
    // before the polls can pass, and does not pass while the next image is still to come.
    @Test func verifyWaitsATickAfterAPullBeforeThePollsCanPass() async throws {
        let next = "ghcr.io/cirruslabs/macos-sequoia-base:latest"
        let run = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            mkdir -p $dir/.local/state/sand && print -r -- 4242 >$dir/.local/state/sand/on-demand.lock
            print -r -- \(Self.image) >$dir/pulling
            step() {
              (( $1 != 3 )) || rm -f $dir/pulling
              (( $1 != 4 )) || print -r -- \(next) >$dir/pulling
              (( $1 != 8 )) || rm -f $dir/pulling
            }
            """, call: "wait_for_polls $log_file 30; print -r -- returned")

        #expect(run.status == 0 && run.output.hasSuffix("returned\n") && run.ticks == 9, "\(run.output)")
        #expect(run.output.contains("note: sand is pulling \(next);"), "\(run.output)")
    }

    // Waiting through pulls must not make verify wait for ever: a sand that never gets a VM still fails at the timeout,
    // and one pull fails at the fixed limit.
    @Test func verifyStillTimesOutOnASandThatNeverGetsAVMAndOnAPullThatNeverEnds() async throws {
        let stuck = try await Self.runFunctions(Self.verifyFunctions, setup: Self.started, call: "wait_for_ssh $log_file")

        #expect(stuck.status == 1 && stuck.ticks == 6, "\(stuck.output)")
        #expect(stuck.output.hasSuffix("die: no 'SSH ready' line from dev.sand.runner in \(stuck.folder.path)/sand.log after 60s\n"), "\(stuck.output)")

        let pulling = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            print -r -- \(Self.image) >$dir/pulling
            """, call: "wait_for_ssh $log_file", pullLimit: "120")

        #expect(pulling.status == 1 && pulling.ticks == 12, "\(pulling.output)")
        #expect(pulling.output.hasSuffix("die: sand is still pulling \(Self.image) after 120s; check the host's network and free disk, then run --phase verify again\n"), "\(pulling.output)")
        #expect(try Self.readonlyValue("pull_limit", in: Script("sand-host-bootstrap.sh")) == "10800")
    }

    static let program = "/usr/local/bin/sand -> /opt/sand/1.2.0/sand"

    static func runningLine(_ time: String, sha: String, inPlace: Bool = false) -> String {
        let snapshot = ConfigSnapshot(path: "/Users/ec2-user/sand.yml", data: Data(sha.utf8))
        let line = Run.runningConfigLine(snapshot, program: program, inPlace: inPlace)
        return "logline \(time) '[info] sand \(line)'"
    }

    // Taking a config without a reload replaces no VM, so an idle warm runner logs no new "SSH ready" line and the one
    // from before still counts. A start in sand's own process, or a reload's drain that was called off, replaces VMs,
    // so it still needs a newer one.
    @Test func verifyCountsAnSSHReadyLineFromBeforeAConfigTakenWithoutAReloadButNotFromBeforeARestartOrACallOff() async throws {
        let ready = "logline 2026-02-01T00:05:00.000Z '[info] host.macos-26-warm1 SSH ready after 12s'"
        let kept = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            \(Self.runningLine("2026-02-01T00:00:01.000Z", sha: "first"))
            \(ready)
            \(Self.runningLine("2026-02-01T00:10:00.000Z", sha: "second", inPlace: true))
            """, call: "wait_for_ssh $log_file; print -r -- returned")

        #expect(kept.status == 0 && kept.output.hasSuffix("returned\n") && kept.ticks == 0, "\(kept.output)")

        let restarted = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            \(Self.runningLine("2026-02-01T00:00:01.000Z", sha: "first"))
            \(ready)
            \(Self.runningLine("2026-02-01T00:10:00.000Z", sha: "second"))
            """, call: "wait_for_ssh $log_file")

        #expect(restarted.status == 1 && restarted.ticks == 6, "\(restarted.output)")
        #expect(restarted.output.hasSuffix("die: no 'SSH ready' line from dev.sand.runner in \(restarted.folder.path)/sand.log after 60s\n"), "\(restarted.output)")

        // The drain before a call-off removed idle runners, which boot again after it.
        let calledOff = try await Self.runFunctions(Self.verifyFunctions, setup: """
            \(Self.started)
            \(Self.runningLine("2026-02-01T00:00:01.000Z", sha: "first"))
            \(ready)
            logline 2026-02-01T00:08:00.000Z '[info] sand.reload draining for reload: no new jobs; 0 running jobs finish first'
            logline 2026-02-01T00:10:00.000Z '[info] sand.reload reload called off: /Users/ec2-user/sand.yml no longer changes what sand serves'
            \(Self.runningLine("2026-02-01T00:10:00.000Z", sha: "second", inPlace: true))
            step() { (( $1 != 2 )) || logline 2026-02-01T00:11:00.000Z '[info] host.macos-26-warm1 SSH ready after 15s'; }
            """, call: "wait_for_ssh $log_file; print -r -- returned")

        #expect(calledOff.status == 0 && calledOff.output.hasSuffix("returned\n") && calledOff.ticks == 2, "\(calledOff.output)")
    }

    // What runs, and whether the key file changed before sand last read it, come from a config taken without a reload
    // as from a start.
    @Test func whatRunsAndWhenTheKeysWereReadComeAlsoFromAConfigTakenWithoutAReload() async throws {
        let setup = """
            log_file=$dir/Library/Logs/sand.log
            mkdir -p $dir/Library/Logs $dir/.config/sand
            \(Self.runningLine("2026-02-01T00:00:01.000Z", sha: "first"))
            : >$dir/.config/sand/github-app.pem
            \(Self.runningLine("$(command date -u -v+1d +%Y-%m-%dT%H:%M:%S).000Z", sha: "second", inPlace: true))
            user_file_sha() { print -r -- pem-sha; }
            """
        let functions = ["job_pid", "process_started", "utc_time", "job_started_at", "sand_log", "running_sand", "loaded_since", "changed_before", "running_state"]
        let first = ConfigSnapshot(path: "", data: Data("first".utf8)).sha256
        let second = ConfigSnapshot(path: "", data: Data("second".utf8)).sha256

        let running = try await Self.runFunctions(functions, setup: setup, call: "running_sand")
        #expect(running.status == 0 && running.output == "\(second) /opt/sand/1.2.0/sand\n", "\(running.output)")

        let state = try await Self.runFunctions(functions, setup: setup, call: "running_state $'sand /opt/sand/1.2.0/sand none\\nsand.yml \(first)'")
        #expect(state.status == 0, "\(state.output)")
        #expect(state.output == "sand /opt/sand/1.2.0/sand none\nsand.yml \(second)\ngithub-app.pem pem-sha\n", "\(state.output)")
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
            "done\n  if [[ $'\\n'$1$'\\n' != *$'\\n'\"sand.yml $sha\"$'\\n'* && $'\\n'$1 != *$'\\n'\"github-app.pem \"* ]] &&\n    since=$(job_started_at \"$runner_label\") && loaded=$(loaded_since \"$since\" \"$(sand_log)\") && changed_before \"$pem\" \"$loaded\"; then\n    lines+=(\"github-app.pem $(user_file_sha \"$run_user\" \"$pem\")\")\n  fi\n  print -r -- ${(F)lines}",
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
        #expect(bootstrap.body(of: "loaded_since").contains { $0.contains("{ last = substr($1, 1, 19) }") })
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
    // The README's Install carries the install half of this check.
    @Test func theHeadlessGuideInstallsNothingAfterAFailedChecksumOrValidation() throws {
        let blocks = Self.codeBlocks(try Self.guide("headless-mac.md"))
        let place = try #require(blocks.first { $0.contains("sand validate --config") }).components(separatedBy: "\n")
        let config = try #require(place.firstIndex { $0.contains("install -m 600 ") })
        let validate = try #require(place.firstIndex { $0.contains("sand validate --config") })

        #expect(!blocks.contains { $0.contains("shasum -a 256 -c") })
        #expect(config < validate && place[config...validate].allSatisfy { $0.hasSuffix(" &&") }, "\(place)")
        #expect(Self.inOrder(place, [
            "install -m 600 -o \"$SAND_USER\" -g \"$SAND_GROUP\" ~/.config/sand/config.yml \"$SAND_HOME/sand.yml\"",
            "install -m 400 -o \"$SAND_USER\" -g \"$SAND_GROUP\" ~/.config/sand/github-app.pem \"$SAND_HOME/.config/sand/github-app.pem\"",
            "sand validate --config", "rm -f ~/.config/sand/github-app.pem",
        ]))
    }

    // The fetch by hand reads the store as fetch_parameter and fetch_secret do, fills @RUNNER_PREFIX@ as
    // fill_runner_prefix does, and gives the files the modes phase_configure gives them, all before sand validate.
    @Test func theHeadlessGuideFetchesFromAStoreAsTheConfigurePhaseDoes() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let guide = try Self.guide("headless-mac.md")
        let block = try #require(Self.codeBlocks(guide).first { $0.contains("aws ssm get-parameter") }).components(separatedBy: "\n")
        let parameter = try #require(bootstrap.body(of: "fetch_parameter").first { $0.contains(" ssm get-parameter ") })
        let secret = try #require(bootstrap.body(of: "fetch_secret").first { $0.contains(" secretsmanager get-secret-value ") })
        func arguments(_ line: String, name: String) throws -> String {
            let start = try #require(line.range(of: "\"$aws_cli\" ")).upperBound
            let end = try #require(line.range(of: " >\"$out\"")).lowerBound
            return String(line[start..<end]).replacingOccurrences(of: "\"$region\"", with: "\"$REGION\"").replacingOccurrences(of: "\"$name\"", with: name)
        }
        let first = try #require(block.firstIndex { $0.contains("aws ssm get-parameter") })
        let last = try #require(block.firstIndex { $0.contains("sand validate --config") })

        #expect(first < last && block[first..<last].allSatisfy { $0.hasSuffix(" &&") || $0 == ") &&" || $0 == "  rm -f github-app.pem sand.yml" }, "\(block)")
        #expect(block.contains("  umask 077 && cd \"$(mktemp -d)\" &&"))
        #expect(Self.inOrder(block, [
            "aws " + (try arguments(parameter, name: "\"$PREFIX/sand.yml\"")) + " > sand.yml &&",
            "aws " + (try arguments(parameter, name: "\"$PREFIX/github-app-private-key\"")) + " > github-app.pem &&",
            "sed -i '' \"s|@RUNNER_PREFIX@|$RUNNER_PREFIX|g\" sand.yml &&",
            "sudo install -m 600 -o \"$SAND_USER\" -g \"$SAND_GROUP\" sand.yml \"$SAND_HOME/sand.yml\" &&",
            "sudo install -m 400 -o \"$SAND_USER\" -g \"$SAND_GROUP\" github-app.pem \"$SAND_HOME/.config/sand/github-app.pem\" &&",
            "sand validate --config \"$SAND_HOME/sand.yml\"",
        ]), "\(block)")
        #expect(guide.contains("`aws " + (try arguments(secret, name: "\"$PREFIX/sand.yml\"")) + "`"))
        #expect(Self.inOrder(bootstrap.body(of: "phase_configure"), [
            "place_file \"$work/github-app.pem\" \"$config_dir/github-app.pem\" 400", "place_file \"$work/sand.yml\" \"$config\" 600", "sand validate --config",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "fill_runner_prefix"), ["render \"$file\" \"@RUNNER_PREFIX@=$runner_prefix\""]))
        // fetch_secret stops on a binary secret's None, but sand validate never reads the key file, so the page by hand
        // asks for --secret-string and does not claim that validate catches a key stored as binary.
        #expect(bootstrap.body(of: "fetch_secret").contains { $0.contains("None) die ") })
        #expect(guide.contains("store each file as plain text with `--secret-string`"))
        #expect(!guide.contains("which `sand validate` then rejects"))
    }

    static func firstBootTable() throws -> [String] {
        let guide = try Self.guide("headless-mac.md")
        let section = try #require(guide.components(separatedBy: "\n### First boot on an EC2 Mac\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        return section.components(separatedBy: "\n").filter { $0.hasPrefix("| ") }.dropFirst(2).map { $0 }
    }

    // A reader who takes only some of the setup script finds each of its steps as a section to do by hand. Every
    // function a phase calls is named in the table, except the ones that only log, compare recorded state or wrap a
    // command, so a step added to a phase fails here until the table has a row for it.
    @Test func theHeadlessGuideMapsEveryStepOfTheSetupScriptsToASectionByHand() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let rows = try Self.firstBootTable()
        let named = Set(rows.flatMap { row in row.components(separatedBy: " | ")[0].matches(of: /`([^`]+)`/).map { String($0.1) } })
        let functions = bootstrap.lines.compactMap { $0.firstMatch(of: /^([a-z_]+)\(\) \{$/).map { String($0.1) } }
        let bookkeeping: Set<String> = [
            "note", "die", "require_match", "as_user", "job_loaded", "loaded_state", "record_loaded", "runner_state", "pf_state",
            "running_state", "changed_parts", "drop_parts", "restart_only", "restart_refusal", "require_watching",
            "runner_watches_config", "config_note", "user_file_sha", "config_sets", "running_sand", "has_warm_runner", "longest_poll",
            "job_pid", "job_started_at", "stop_request", "draining_refusal",
        ]
        var called: Set<String> = []
        for phase in ["prepare", "phase_install", "phase_configure", "read_store", "phase_start", "phase_verify", "phase_stop"] {
            let body = bootstrap.body(of: phase).dropFirst().filter { !Script.isComment($0) }
            #expect(!body.isEmpty, "\(phase)")
            for function in functions where body.contains(where: { $0.range(of: "(^|[\\s;&|(!$])\(function)($|[\\s;)\"])", options: .regularExpression) != nil }) {
                called.insert(function)
            }
        }
        called.formUnion(["fetch_parameter", "fetch_secret", "refuse_unasked_restart"])

        #expect(called.contains("install_tart") && called.contains("fill_runner_prefix") && called.contains("wait_for_polls") && called.contains("send_drain_request"), "\(called)")
        let trap = try #require(rows.first { $0.contains("`finish`") })
        #expect(trap.contains("sudo launchctl enable system/dev.sand.runner") && bootstrap.body(of: "finish").contains { $0.contains("launchctl enable \"system/$runner_label\"") }, "\(trap)")
        #expect(called.subtracting(bookkeeping).subtracting(named).isEmpty, "not in the table: \(called.subtracting(bookkeeping).subtracting(named).sorted())")
        #expect(named.filter { $0.range(of: "^[a-z_]+$", options: .regularExpression) != nil }.allSatisfy { functions.contains($0) || ["install", "configure", "start", "verify", "stop"].contains($0) })
        for phase in ["install", "configure", "start", "verify", "stop"] {
            #expect(rows.contains { $0.hasPrefix("| `\(phase)`: ") }, "\(phase)")
        }
        for step in ["`user-data.sh`: its settings", "`user-data.sh`: `umask 077` and its log", "`user-data.sh`: the download", "`user-data.sh`: `--phase all`"] {
            #expect(rows.contains { $0.hasPrefix("| \(step) |") }, "\(step)")
        }
        #expect(try Script("user-data.sh").contains("umask 077"))
        #expect(rows.allSatisfy { $0.components(separatedBy: " | ").count == 3 && !$0.hasSuffix("|  |") }, "\(rows)")

        // The rows whose step has no section of its own give the check by hand with the script's own values.
        let disk = try #require(rows.first { $0.contains("`check_disk`") })
        let minFree = try Self.readonlyValue("min_free_gb", in: bootstrap, readonly: false)
        #expect(disk.contains("\(minFree) GB") && disk.contains("`df -g /System/Volumes/Data`"), "\(disk)")
        let marker = try #require(rows.first { $0.contains("`pf_marker_fresh`") })
        let markerPath = try Self.readonlyValue("pf_marker", in: bootstrap)
        let maxAge = try Self.readonlyValue("pf_marker_max_age", in: bootstrap)
        #expect(marker.contains(markerPath) && marker.contains("\(maxAge) seconds"), "\(marker)")
        #expect(marker.contains("`sysctl -n kern.bootsessionuuid`") && bootstrap.body(of: "pf_marker_fresh").contains { $0.contains("sysctl -n kern.bootsessionuuid") })
    }

    // The first boot builds on this page, so the subsection names each numbered step of the EC2 reference page.
    @Test func theHeadlessFirstBootLinksEveryStepOfTheEC2Page() throws {
        let guide = try Self.guide("headless-mac.md")
        let section = try #require(guide.components(separatedBy: "\n### First boot on an EC2 Mac\n").dropFirst().first?.components(separatedBy: "\n| ").first)
        let steps = try Self.guide("ec2-mac.md").components(separatedBy: "\n").filter { $0.range(of: "^## [0-9]+\\. ", options: .regularExpression) != nil }

        #expect(steps.count == 5, "\(steps)")
        for (index, step) in steps.enumerated() {
            let title = String(step.dropFirst(3))
            let anchor = title.lowercased().compactMap { $0 == " " ? "-" : ($0.isLetter || $0.isNumber || $0 == "-") ? String($0) : nil }.joined()
            let name = String(title.drop { $0 != " " }.dropFirst())
            #expect(section.contains("\n\(index + 1). [\(name)](ec2-mac.md#\(anchor))"), "\(step)")
        }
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

    // The drain by hand takes the stop phase's steps in its order, and serving again deletes the request before the job
    // is enabled, as the start phase does, because a sand that launchd starts while the request is there drains at once.
    @Test func theHeadlessGuideDrainsAndServesAgainInTheOrderTheScriptDoes() throws {
        let drain = try #require(try Self.guide("headless-mac.md").components(separatedBy: "\n## ").first { $0.hasPrefix("Drain to a stop\n") })
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let home = URL(fileURLWithPath: "/home-of-the-run-user")
        let request = OnDemandStateStore.defaultDirectory(home: home).appendingPathComponent(StopRequest.fileName).path
            .replacingOccurrences(of: home.path, with: "$SAND_HOME")

        #expect(Self.inOrder(drain.components(separatedBy: "\n"), [
            "> Only a sand whose `sand run --help` names SIGUSR1 can drain to a stop.",
            "sudo launchctl disable system/dev.sand.runner\nsudo launchctl kill SIGUSR1 system/dev.sand.runner\n",
            "`drain to stop: done`",
            "sudo -u \"$SAND_USER\" tail -f \"$SAND_HOME/Library/Logs/sand.log\" | grep --line-buffered 'drain to stop'\n",
            "sudo launchctl bootout system/dev.sand.runner\n",
            "sudo -u \"$SAND_USER\" rm -f \"\(request)\"\nsudo launchctl enable system/dev.sand.runner\nsudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist\n",
        ]), "\(drain)")
        #expect(Self.inOrder(bootstrap.body(of: "send_drain_request"), ["launchctl disable \"system/$runner_label\"", "launchctl kill SIGUSR1 \"system/$runner_label\""]))
        #expect(Self.inOrder(bootstrap.body(of: "phase_start"), ["as_user rm -f \"$(stop_request)\"", "launchctl enable \"system/$runner_label\"", "launchctl bootstrap system \"$runner_plist\""]))
        #expect(bootstrap.body(of: "drain_state").contains { $0.contains("/ drain to stop: done; /") })
    }

    @Test func theKeyStoreCheckUnderLaunchdUsesThePathTheJobSets() throws {
        let plist = try Script("dev.sand.runner.plist").lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let key = try #require(plist.firstIndex(of: "<key>PATH</key>"))
        let path = plist[key + 1].replacingOccurrences(of: "<string>", with: "").replacingOccurrences(of: "</string>", with: "")
        let check = try #require(Self.codeBlocks(try Self.guide("key-stores.md")).first { $0.contains("env -i") })

        #expect(path.hasPrefix("/") && check.contains(" PATH=\(path) "), "\(path)")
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

    // A config taken without a reload keeps the sand that got the signal, which logs its drain once it takes it, so
    // only a start since the signal sends it again.
    @Test func aConfigTakenWithoutAReloadIsNoStartThatLostTheSignal() async throws {
        func run(_ lines: [String]) async throws -> Int32 {
            let stubs = ["as_user() { \"$@\"; }", "sand_log() { print -r -- sand.log; }", "logline() { print -r -- \"$1 $2\" >>sand.log; }"] + lines
            return try await Self.runFunctions(["started_without_drain"], stubs: stubs.joined(separator: "\n"), call: "started_without_drain 2026-02-01T00:01:00").status
        }
        let started = Self.runningLine("2026-02-01T00:00:00.000Z", sha: "first")
        let drain = "logline 2026-02-01T00:03:00.000Z '[info] sand.reload drain to stop: started by SIGUSR1; no new jobs'"

        #expect(try await run([started, Self.runningLine("2026-02-01T00:02:00.000Z", sha: "second", inPlace: true)]) == 1)
        #expect(try await run([started, Self.runningLine("2026-02-01T00:02:00.000Z", sha: "second")]) == 0)
        #expect(try await run([started, Self.runningLine("2026-02-01T00:02:00.000Z", sha: "second"), drain]) == 1)
    }

    // sand takes a config that serves the same at once, and drains for any other.
    @Test func theNoteForAChangedConfigHoldsWhetherOrNotSandReloads() async throws {
        let stubs = ["run_home=/home", "user_file_sha() { print -r -- sha; }", "sand_rejected() { return 1; }"].joined(separator: "\n")
        let note = try await Self.runFunctions(["config_note"], stubs: stubs, call: "config_note")

        #expect(note.status == 0)
        #expect(note.output == "sand.yml changed; sand applies it by itself, at once if it serves the same and otherwise once its running jobs finish\n")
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

    // Runs the named functions of the setup script under zsh with the given stubs in their place, then `call`.
    static func runFunctions(_ names: [String], stubs: String, call: String) async throws -> (status: Int32, output: String) {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let bodies = try names.map { name in
            let body = bootstrap.body(of: name)
            try #require(body.count > 1, "no function \(name)")
            return body.joined(separator: "\n")
        }
        let folder = try TemporaryFolders.make("bootstrap-functions")
        let script = folder.appendingPathComponent("run.zsh")
        let text = ["set -euo pipefail", "runner_label=dev.sand.runner", "run_user=runner", stubs] + bodies + [call]
        try Data(text.joined(separator: "\n").utf8).writeUnsynced(to: script)
        return try await run("/bin/zsh", ["-f", script.path], in: folder)
    }

    static let stopStubs = """
        note() { print -r -- "note: $*"; }
        die() { print -r -- "die: $*"; exit 1; }
        job_loaded() { return 0; }
        job_pid() { return 1; }
        launchctl() { print -r -- "launchctl $*"; }
        unload_job() { print -r -- "unload_job $1"; }
        as_user() { "$@"; }
        stop_request() { print -r -- request; }
        """

    // A job with no process and no request has no sand to drain, and the sand that launchd starts again after its
    // throttle would serve, so the stop takes it out and looks for VMs as a stop of a job that is not loaded does.
    @Test func stopWithTheJobLoadedButNoProcessTakesItOutAndEnds() async throws {
        let idle = try await Self.runFunctions(["phase_stop", "stop_unloaded"], stubs: Self.stopStubs + "\nrunning_vms() { print -r -- ''; }", call: "phase_stop")

        #expect(idle.status == 0, "\(idle.output)")
        #expect(idle.output == """
            launchctl disable system/dev.sand.runner
            note: dev.sand.runner is loaded with no process, so no sand is left to drain; taking it out
            unload_job dev.sand.runner
            launchctl disable system/dev.sand.runner
            note: dev.sand.runner is not loaded and no VM runs; it is disabled now, so a reboot does not start it; run --phase start to serve again

            """)

        let busy = try await Self.runFunctions(["phase_stop", "stop_unloaded"], stubs: Self.stopStubs + "\nrunning_vms() { print -r -- 'macos-od1'; }", call: "phase_stop")

        #expect(busy.status == 1)
        #expect(Self.inOrder(busy.output.components(separatedBy: "\n"), [
            "unload_job dev.sand.runner",
            "die: dev.sand.runner is not loaded, but these VMs still run: macos-od1; they may hold a job. It is disabled now; once their jobs have ended, run --phase start --restart, which cleans them up, and then --phase stop",
        ]), "\(busy.output)")
        #expect(!busy.output.contains("run stop again in a moment"))

        let row = try #require(try Self.guide("headless-mac.md").components(separatedBy: "\n").first { $0.hasPrefix("| `stop`: `stop_unloaded` |") })
        #expect(row.contains("With the job not loaded, or loaded with no process and no request, which it takes out first,"))
        #expect(try Self.guide("ec2-mac.md").contains("A stop that finds the job loaded with no process and no request has no sand to drain, so it takes the job out and fails when a VM still runs."))
    }

    // launchd starts a loaded KeepAlive job again after its throttle even while it is disabled, and with the request
    // there that sand drains at once, so the stop waits for it to finish the drain an earlier sand began instead of
    // taking the job out under VMs that may still run its jobs.
    @Test func stopWithTheJobLoadedButNoProcessWaitsForTheSandThatFinishesAnEarlierDrain() async throws {
        let stubs = Self.stopStubs + """

            restart_wait=45 stop_timeout=0
            : >request
            job_pid() { [[ -e started ]] || return 1; print -r -- 7; }
            sleep() { : >started; }
            job_started_at() { print -r -- 2026-02-01T00:00:00; }
            drain_state() { print -r -- stopped; }
            last_reload_line() { print -r -- 'drain to stop: done; 0 jobs'; }
            running_vms() { print -r -- ''; }
            """
        let resumed = try await Self.runFunctions(["phase_stop", "stop_unloaded"], stubs: stubs, call: "phase_stop")

        #expect(resumed.status == 0, "\(resumed.output)")
        #expect(resumed.output == """
            launchctl disable system/dev.sand.runner
            note: dev.sand.runner is loaded with no process, and request is there, so a sand ended during its drain; waiting for the sand that launchd starts again to finish it
            note: sand: drain to stop: done; 0 jobs
            unload_job dev.sand.runner
            note: dev.sand.runner is stopped and disabled, so a reboot does not start it; run --phase start to serve again

            """, "\(resumed.output)")
        #expect(try Self.guide("ec2-mac.md").contains("With the request there, it waits instead for the sand that launchd starts again, which drains at once, to finish the drain."))
    }

    // launchd can start the sand of an enabled job between the look for its process and the disable, and that sand
    // is drained rather than taken out with a SIGTERM that would stop the VMs it waits on.
    @Test func stopDrainsASandThatLaunchdStartedJustBeforeTheDisable() async throws {
        let stubs = """
            note() { print -r -- "note: $*"; }
            die() { print -r -- "die: $*"; exit 1; }
            job_loaded() { return 0; }
            job_pid() { [[ -e started ]] || return 1; print -r -- 7; }
            launchctl() { print -r -- "launchctl $*"; [[ $1 != disable ]] || : > started; }
            unload_job() { print -r -- "unload_job $1"; }
            running_vms() { print -r -- ''; }
            sand_pid() { exit 3; }
            """
        let raced = try await Self.runFunctions(["phase_stop", "stop_unloaded"], stubs: stubs, call: "phase_stop")

        #expect(raced.status == 3, "\(raced.output)")
        #expect(raced.output == "launchctl disable system/dev.sand.runner\n")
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

    static func startStubs(drain: String, vms: String, request: URL) -> String {
        """
        restart=0
        run_home=\(request.deletingLastPathComponent().path)
        runner_plist=\(request.path)
        pf_plist=/nonexistent
        note() { print -r -- "note: $*"; }
        die() { print -r -- "die: $*"; exit 1; }
        as_user() { "$@"; }
        stop_request() { print -r -- "\(request.path)"; }
        imds_block_required() { return 1; }
        job_loaded() { return 0; }
        require_runner_files() { :; }
        runner_drain_state() { print -r -- \(drain); }
        running_vms() { print -r -- '\(vms)'; }
        unload_job() { print -r -- "unload_job $1"; exit 0; }
        """
    }

    // A sand that gave up on its runners during a drain to a stop may have left VMs whose jobs still run, and the sand
    // that start brings up would stop them, so start and phase all refuse then as after any other drain.
    @Test(arguments: ["phase_start", "refuse_unasked_restart"])
    func startAfterADrainThatGaveUpRefusesWhileVMsRun(phase: String) async throws {
        let folder = try TemporaryFolders.make("start-home")
        let request = folder.appendingPathComponent("sand.yml")
        try Data().writeUnsynced(to: request)
        let functions = [phase, "refuse_vms_after_drain"]
        let refusal = "die: dev.sand.runner gave up on its runners during a drain, and these VMs still run: macos-od1; they may hold a job, so run --phase start --restart once their jobs have ended, or now to stop them and any job in them\n"

        let busy = try await Self.runFunctions(functions, stubs: Self.startStubs(drain: "incomplete", vms: "macos-od1", request: request), call: phase)
        #expect(busy.status == 1 && busy.output == refusal, "\(busy.output)")

        let idle = try await Self.runFunctions(functions, stubs: Self.startStubs(drain: "incomplete", vms: "", request: request), call: phase)
        #expect(idle.status == 0 && !idle.output.contains("die:"), "\(idle.output)")

        let stopped = try await Self.runFunctions(functions, stubs: Self.startStubs(drain: "stopped", vms: "macos-od1", request: request), call: phase)
        #expect(stopped.status == 0 && !stopped.output.contains("die:"), "\(stopped.output)")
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

    static func readonlyValue(_ name: String, in script: Script, readonly: Bool = true) throws -> String {
        let prefix = readonly ? "readonly \(name)=" : "\(name)="
        let line = try #require(script.lines.first { $0.hasPrefix(prefix) }, "no \(prefix)")
        return String(line.dropFirst(prefix.count))
    }

    // The block by hand does what install_pf_rules and phase_start do, in their order: the rules parse before anything
    // is installed, they are in force before their job loads, and only then does the runner job start to require them,
    // which launchd applies only when it loads the job again.
    @Test func theEC2GuideInstallsTheMetadataBlockByHandAsTheInstallAndStartPhasesDo() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let anchor = try Self.readonlyValue("pf_anchor", in: bootstrap)
        let rules = try Self.readonlyValue("pf_rules", in: bootstrap)
        let plist = try Self.readonlyValue("pf_plist", in: bootstrap)
        let libexec = try Self.readonlyValue("libexec_dir", in: bootstrap)
        let blocks = Self.codeBlocks(try Self.guide("ec2-mac.md"))
        let install = try #require(blocks.first { $0.contains("pfctl -n -a ") }).components(separatedBy: "\n")
        let runner = try #require(blocks.first { $0.contains("@REQUIRE_GUEST_IMDS_BLOCK@|1|g") }).components(separatedBy: "\n")
        let first = try #require(install.firstIndex { $0.contains("pfctl -n ") })
        let last = try #require(install.firstIndex { $0.contains("launchctl bootstrap system ") })

        #expect(first < last && install[first..<last].allSatisfy { $0.hasSuffix(" &&") }, "\(install)")
        #expect(Self.inOrder(install, [
            "sudo pfctl -n -a \(anchor) -f docs/ec2-mac/sand-guest-imds.pf &&",
            "sudo install -m 644 -o root -g wheel docs/ec2-mac/sand-guest-imds.pf \(rules) &&",
            "sudo install -m 755 -o root -g wheel docs/ec2-mac/sand-pf-load.sh \(libexec)/sand-pf-load.sh &&",
            "sudo install -m 644 -o root -g wheel docs/ec2-mac/dev.sand.pf-guest-imds.plist \(plist) &&",
            "sudo \(libexec)/sand-pf-load.sh &&",
            "sudo launchctl bootstrap system \(plist)",
        ]), "\(install)")
        #expect(Self.inOrder(bootstrap.body(of: "install_pf_rules"), [
            "pfctl -n -a \"$pf_anchor\"", "install_root_file 644 \"$work/guest-imds.pf\" \"$pf_rules\"",
            "install_root_file 755 \"$files_dir/sand-pf-load.sh\" \"$libexec_dir/sand-pf-load.sh\"",
            "install_root_file 644 \"$files_dir/dev.sand.pf-guest-imds.plist\" \"$pf_plist\"",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "phase_start"), [
            "\"$libexec_dir/sand-pf-load.sh\" ||", "launchctl bootstrap system \"$pf_plist\"", "launchctl bootstrap system \"$runner_plist\"",
        ]))
        #expect(Self.inOrder(runner, [
            "-e \"s|@REQUIRE_GUEST_IMDS_BLOCK@|1|g\" docs/ec2-mac/dev.sand.runner.plist",
            "| sudo tee /Library/LaunchDaemons/dev.sand.runner.plist >/dev/null",
            "sudo launchctl bootout system/dev.sand.runner",
            "while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done",
            "sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist",
        ]), "\(runner)")
    }

    // The hardening page's stat line names every folder that prepare refuses to install under unless root alone can
    // write it, which prepare checks on every run.
    @Test func theHardeningPageChecksEveryFolderThatTheSetupScriptRequiresRootOnly() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let loop = try #require(bootstrap.body(of: "prepare").first { $0.contains("for dir in /usr/local/bin ") })
        #expect(loop == "  for dir in /usr/local/bin \"$libexec_dir\" \"${pf_rules:h}\" \"${pf_marker:h}\" \"${runner_plist:h}\"; do")
        let folders = try ["/usr/local/bin", Self.readonlyValue("libexec_dir", in: bootstrap),
                           (Self.readonlyValue("pf_rules", in: bootstrap) as NSString).deletingLastPathComponent,
                           (Self.readonlyValue("pf_marker", in: bootstrap) as NSString).deletingLastPathComponent,
                           (Self.readonlyValue("runner_plist", in: bootstrap) as NSString).deletingLastPathComponent]
        let page = try Self.guide("guest-host-isolation.md")
        let section = try #require(page.components(separatedBy: "\n## Who can read the config and key\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        let command = try #require(Self.codeBlocks(section).first { $0.contains("stat -f ") })
        let named = Set(command.split(whereSeparator: { " \\\n".contains($0) }).map(String.init).filter { $0.hasPrefix("/") })

        for folder in folders {
            var prefix = ""
            for part in folder.split(separator: "/") {
                prefix += "/\(part)"
                #expect(named.contains(prefix), "\(prefix)")
            }
        }
        #expect(section.contains("stat -f '%Su %Sp %N' "))
    }

    // MARK: user-data.sh

    static let userDataSettingNames = [
        "REPO", "FILES_REF", "FILES_SHA256", "SAND_TAG", "SAND_SHA256", "REGION", "RUNNER_PREFIX",
        "SSM_PREFIX", "SECRETS_PREFIX", "KEY_SECRET", "CONFIG_SECRET", "KEY_FILE", "KEY_COMMAND", "SOFTNET", "BLOCK_IMDS",
    ]

    struct UserDataSetting {
        let name: String
        let commented: Bool
        let value: String
    }

    // Each assignment between `set -euo pipefail` and `export PATH=`, with the value inside NAME=${NAME-value}.
    static func userDataSettings() throws -> [UserDataSetting] {
        let userData = try Script("user-data.sh")
        let start = try #require(userData.index(of: "set -euo pipefail"))
        let end = try #require(userData.lines.firstIndex { $0.hasPrefix("export PATH=") })
        return userData.lines[(start + 1)..<end].compactMap { line in
            guard let match = line.firstMatch(of: /^ *(#?)([A-Z][A-Z0-9_]*)=(.*)$/) else {
                return nil
            }
            let name = String(match.2)
            var value = String(match.3)
            if value.hasPrefix("${\(name)-") && value.hasSuffix("}") {
                value = String(value.dropFirst(name.count + 3).dropLast())
            }
            return UserDataSetting(name: name, commented: !match.1.isEmpty, value: value)
        }
    }

    // user-data.sh as someone who downloads it edits it, or with a template's assignments above it.
    struct UserDataText {
        var lines: [String]

        init() throws {
            lines = try Script("user-data.sh").lines
        }

        mutating func change(_ old: String, to new: String) throws {
            let found = lines.indices.filter { lines[$0] == old }
            try #require(found.count == 1, "\(old)")
            lines[found[0]] = new
        }

        mutating func fill(_ name: String, _ value: String) throws {
            try change("\(name)=${\(name)-REPLACE_ME}", to: "\(name)=${\(name)-\(value)}")
        }

        var text: String {
            lines.joined(separator: "\n")
        }

        func withAssignments(_ assignments: [String]) -> String {
            (["#!/bin/zsh"] + assignments + lines).joined(separator: "\n")
        }
    }

    static let filesRef = "0123456789abcdef0123456789abcdef01234567"

    static func requiredSettings(_ filesSHA256: String) -> [(name: String, value: String)] {
        [("FILES_REF", filesRef), ("FILES_SHA256", filesSHA256), ("SAND_TAG", "v0.0.0-example"),
         ("SAND_SHA256", String(repeating: "5", count: 64)), ("REGION", "xx-example-1"), ("RUNNER_PREFIX", "ec2-example")]
    }

    static func requiredAssignments(_ filesSHA256: String) -> [String] {
        requiredSettings(filesSHA256).map { "\($0.name)=\($0.value)" }
    }

    static func filledUserData(_ filesSHA256: String) throws -> UserDataText {
        var text = try UserDataText()
        for setting in requiredSettings(filesSHA256) {
            try text.fill(setting.name, setting.value)
        }
        return text
    }

    struct UserDataRun {
        let status: Int32
        let log: String
        let args: [String]?
        let urls: [String]
    }

    // A folder that stands in for the instance: curl serves stub host files, and the stub setup script records the
    // options it was given. The copy of user-data.sh points root's paths into the folder and runs as the test's user.
    struct UserDataStubs {
        let folder: URL
        let filesSHA256: String

        var served: URL {
            folder.appendingPathComponent("served")
        }

        init() async throws {
            folder = try TemporaryFolders.make("user-data")
            let served = folder.appendingPathComponent("served")
            let bin = folder.appendingPathComponent("bin")
            for dir in [served, bin] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let hostFiles = ["sand-host-bootstrap.sh", "sand-launch.sh", "sand-pf-load.sh"]
            try Data("#!/bin/zsh\nprint -rl -- \"$@\" >\"${0:A:h:h}/args\"\n".utf8).writeUnsynced(to: served.appendingPathComponent(hostFiles[0]))
            for name in hostFiles.dropFirst() {
                try Data("#!/bin/sh\n".utf8).writeUnsynced(to: served.appendingPathComponent(name))
            }
            let sums = try await HostSetupFilesTests.run("/usr/bin/shasum", ["-a", "256"] + hostFiles, in: served)
            try #require(sums.status == 0, "\(sums.output)")
            try Data(sums.output.utf8).writeUnsynced(to: served.appendingPathComponent("SHA256SUMS"))
            let sum = try await HostSetupFilesTests.run("/usr/bin/shasum", ["-a", "256", "SHA256SUMS"], in: served)
            try #require(sum.status == 0, "\(sum.output)")
            filesSHA256 = String(sum.output.prefix(64))
            let curl = bin.appendingPathComponent("curl")
            try Data("""
                #!/bin/zsh
                print -r -- "${@[-1]}" >>'\(folder.path)/urls'
                [[ ! -e '\(folder.path)/fail-'"${${@[-1]}:t}" ]] || exit 22
                cp '\(served.path)/'"${${@[-1]}:t}" "${@[${@[(i)-o]}+1]}"

                """.utf8).writeUnsynced(to: curl)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        }

        func failDownload(of name: String) throws {
            try Data().writeUnsynced(to: folder.appendingPathComponent("fail-\(name)"))
        }

        var expectedArgs: [String] {
            ["--phase", "all", "--files-dir", folder.appendingPathComponent("files").path, "--repo", "sebdroid/sand",
             "--sand-tag", "v0.0.0-example", "--sand-sha256", String(repeating: "5", count: 64), "--region", "xx-example-1",
             "--runner-prefix", "ec2-example"]
        }

        func run(_ userData: String) async throws -> UserDataRun {
            var lines = userData.components(separatedBy: "\n")
            for (line, local) in [
                ("export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "export PATH=\(folder.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin"),
                ("export HOME=/var/root", "export HOME=\(folder.path)"),
                ("exec >>/var/log/sand-bootstrap.log 2>&1", "exec >>\(folder.path)/sand-bootstrap.log 2>&1"),
                ("dir=/var/db/sand-bootstrap/files", "dir=\(folder.path)/files"),
            ] {
                let found = lines.indices.filter { lines[$0] == line }
                try #require(found.count == 1, "\(line)")
                lines[found[0]] = local
            }
            for name in ["args", "urls", "sand-bootstrap.log", "files"] {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let script = folder.appendingPathComponent("user-data.sh")
            try Data(lines.joined(separator: "\n").utf8).writeUnsynced(to: script)
            let result = try await HostSetupFilesTests.run("/bin/zsh", [script.path], in: folder, environment: ["PATH": "/usr/bin:/bin", "HOME": folder.path])
            func read(_ name: String) -> String? {
                try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            }
            return UserDataRun(
                status: result.status,
                log: (read("sand-bootstrap.log") ?? "") + result.output,
                args: read("args").map { $0.split(separator: "\n").map(String.init) },
                urls: (read("urls") ?? "").split(separator: "\n").map(String.init)
            )
        }
    }

    struct UserDataChoice: CustomTestStringConvertible, Sendable {
        enum Store: CaseIterable, Sendable {
            case parameterStore, secretsPrefix, bothSecrets, keySecretOnly, configSecretOnly
        }

        let store: Store
        let keyCommand: Bool
        let softnet: Bool
        let blockIMDS: Bool

        static let all = Store.allCases.flatMap { store in
            [false, true].flatMap { keyCommand in
                [false, true].flatMap { softnet in
                    [false, true].map { UserDataChoice(store: store, keyCommand: keyCommand, softnet: softnet, blockIMDS: $0) }
                }
            }
        }

        var testDescription: String {
            "\(store), key \(keyCommand ? "command" : "file"), softnet \(softnet ? "on" : "off"), metadata block \(blockIMDS ? "on" : "off")"
        }

        // The names a reader gives, which differ from the examples on the commented lines.
        var stores: [(name: String, value: String)] {
            switch store {
            case .parameterStore: [("SSM_PREFIX", "/team/sand")]
            case .secretsPrefix: [("SECRETS_PREFIX", "team/sand")]
            case .bothSecrets: [("KEY_SECRET", "team/sand/key"), ("CONFIG_SECRET", "team/sand/config")]
            case .keySecretOnly: [("KEY_SECRET", "team/sand/key")]
            case .configSecretOnly: [("CONFIG_SECRET", "team/sand/config")]
            }
        }

        static let examples = ["SSM_PREFIX": "/sand/prod", "SECRETS_PREFIX": "sand/prod",
                               "KEY_SECRET": "sand/prod/github-app-private-key", "CONFIG_SECRET": "sand/prod/sand.yml"]
        static let options = ["SSM_PREFIX": "--ssm-prefix", "SECRETS_PREFIX": "--secrets-prefix",
                              "KEY_SECRET": "--key-secret", "CONFIG_SECRET": "--config-secret"]

        // What the reader does to the downloaded file: comment one line out, the other in, and replace its value.
        func edit(_ text: inout UserDataText) throws {
            try text.change("  SSM_PREFIX=/sand/prod", to: "  #SSM_PREFIX=/sand/prod")
            for (name, value) in stores {
                try text.change("  #\(name)=\(Self.examples[name]!)", to: "  \(name)=\(value)")
            }
            if keyCommand {
                try text.change("  KEY_FILE=1", to: "  #KEY_FILE=1")
                try text.change("  #KEY_COMMAND=1", to: "  KEY_COMMAND=1")
            }
            if softnet {
                try text.change("#SOFTNET=${SOFTNET-1}", to: "SOFTNET=${SOFTNET-1}")
            }
            if !blockIMDS {
                try text.change("BLOCK_IMDS=${BLOCK_IMDS-1}", to: "#BLOCK_IMDS=${BLOCK_IMDS-1}")
            }
        }

        // What a template puts above the script: only the choices it makes, so that every other line keeps its default.
        var assignments: [String] {
            stores.map { "\($0.name)=\($0.value)" } + (keyCommand ? ["KEY_COMMAND=1"] : []) + (softnet ? ["SOFTNET=1"] : [])
                + (blockIMDS ? [] : ["BLOCK_IMDS="])
        }

        // The setup script's options for this choice, or nil where user data has to refuse it.
        var options: [String]? {
            if keyCommand && stores.contains(where: { $0.name == "KEY_SECRET" }) {
                return nil
            }
            return stores.flatMap { [Self.options[$0.name]!, $0.value] } + (keyCommand ? ["--key-route", "command"] : [])
                + (blockIMDS ? ["--block-imds"] : []) + (softnet ? ["--softnet"] : [])
        }
    }

    @Test(arguments: UserDataChoice.all)
    func userDataPassesTheSameOptionsWhetherAChoiceIsEditedInOrAssignedAboveIt(_ choice: UserDataChoice) async throws {
        let stubs = try await UserDataStubs()
        var edited = try Self.filledUserData(stubs.filesSHA256)
        try choice.edit(&edited)
        let byHand = try await stubs.run(edited.text)
        let assigned = try await stubs.run(try UserDataText().withAssignments(Self.requiredAssignments(stubs.filesSHA256) + choice.assignments))

        for run in [byHand, assigned] {
            if let options = choice.options {
                #expect(run.status == 0, "\(run.log)")
                #expect(run.args == stubs.expectedArgs + options, "\(run.log)")
            } else {
                #expect(run.status == 1 && run.args == nil && run.urls.isEmpty, "\(run.log)")
                #expect(run.log == "user-data: KEY_COMMAND fetches no key at setup, so leave KEY_SECRET out and name that secret in the config's privateKeyCommand\n")
            }
        }
    }

    @Test func userDataDefaultsToParameterStoreTheKeyFileAndTheMetadataBlockWithoutSoftnet() async throws {
        let stubs = try await UserDataStubs()
        let byHand = try await stubs.run(try Self.filledUserData(stubs.filesSHA256).text)
        let assigned = try await stubs.run(try UserDataText().withAssignments(Self.requiredAssignments(stubs.filesSHA256)))

        for run in [byHand, assigned] {
            #expect(run.args == stubs.expectedArgs + ["--ssm-prefix", "/sand/prod", "--block-imds"], "\(run.log)")
            #expect(run.urls.first == "https://raw.githubusercontent.com/sebdroid/sand/\(Self.filesRef)/docs/ec2-mac/SHA256SUMS")
        }
    }

    @Test func assignmentsAboveTheScriptWinOverEveryLineOfItsSettingsEvenWhenEmpty() async throws {
        let stubs = try await UserDataStubs()
        var edited = try UserDataText()
        for (name, value) in [("FILES_REF", String(repeating: "f", count: 40)), ("FILES_SHA256", String(repeating: "0", count: 64)),
                              ("SAND_TAG", "v9.9.9-edited"), ("SAND_SHA256", String(repeating: "9", count: 64)),
                              ("REGION", "yy-edited-1"), ("RUNNER_PREFIX", "edited")] {
            try edited.fill(name, value)
        }
        try edited.change("#SOFTNET=${SOFTNET-1}", to: "SOFTNET=${SOFTNET-1}")
        let assignments = ["REPO=example-org/sand-fork"] + Self.requiredAssignments(stubs.filesSHA256)
            + ["SECRETS_PREFIX=team/sand", "KEY_COMMAND=1", "SOFTNET=", "BLOCK_IMDS=0"]
        let run = try await stubs.run(edited.withAssignments(assignments))
        var expected = stubs.expectedArgs
        expected[5] = "example-org/sand-fork"

        #expect(run.args == expected + ["--secrets-prefix", "team/sand", "--key-route", "command"], "\(run.log)")
        #expect(run.urls.first == "https://raw.githubusercontent.com/example-org/sand-fork/\(Self.filesRef)/docs/ec2-mac/SHA256SUMS")
    }

    struct UserDataRefusal: CustomTestStringConvertible, Sendable {
        let testDescription: String
        var unfilled: String?
        var changes: [[String]] = []
        var assignments: [String] = []
        let message: String

        static let stores = "set exactly one of SSM_PREFIX, SECRETS_PREFIX, or KEY_SECRET and CONFIG_SECRET before launching"
        static let routes = "set exactly one of KEY_FILE and KEY_COMMAND to 1 before launching"
        static let keySecret = "KEY_COMMAND fetches no key at setup, so leave KEY_SECRET out and name that secret in the config's privateKeyCommand"
        static let ssmOut = ["  SSM_PREFIX=/sand/prod", "  #SSM_PREFIX=/sand/prod"]
        static let commandIn = [["  KEY_FILE=1", "  #KEY_FILE=1"], ["  #KEY_COMMAND=1", "  KEY_COMMAND=1"]]

        static let all: [UserDataRefusal] =
            ["FILES_REF", "FILES_SHA256", "SAND_TAG", "SAND_SHA256", "REGION", "RUNNER_PREFIX"].map { (name: String) in
                UserDataRefusal(testDescription: "\(name) left at REPLACE_ME", unfilled: name, message: "set \(name) before launching")
            } + [
                UserDataRefusal(testDescription: "REPO assigned empty", assignments: ["REPO="], message: "set REPO before launching"),
                UserDataRefusal(testDescription: "FILES_REF assigned empty", assignments: ["FILES_REF="], message: "set FILES_REF before launching"),
                UserDataRefusal(testDescription: "no store by hand", changes: [ssmOut], message: stores),
                UserDataRefusal(testDescription: "no store assigned", assignments: ["SSM_PREFIX="], message: stores),
                UserDataRefusal(testDescription: "two stores by hand", changes: [["  #SECRETS_PREFIX=sand/prod", "  SECRETS_PREFIX=sand/prod"]], message: stores),
                UserDataRefusal(testDescription: "two stores assigned", assignments: ["SSM_PREFIX=/sand/prod", "CONFIG_SECRET=sand/prod/sand.yml"], message: stores),
                UserDataRefusal(testDescription: "no key route by hand", changes: [["  KEY_FILE=1", "  #KEY_FILE=1"]], message: routes),
                UserDataRefusal(testDescription: "no key route assigned", assignments: ["KEY_FILE=0"], message: routes),
                UserDataRefusal(testDescription: "two key routes by hand", changes: [["  #KEY_COMMAND=1", "  KEY_COMMAND=1"]], message: routes),
                UserDataRefusal(testDescription: "two key routes assigned", assignments: ["KEY_FILE=1", "KEY_COMMAND=1"], message: routes),
                UserDataRefusal(testDescription: "a key secret with the command route by hand",
                                changes: [ssmOut, ["  #KEY_SECRET=sand/prod/github-app-private-key", "  KEY_SECRET=sand/prod/github-app-private-key"]] + commandIn,
                                message: keySecret),
                UserDataRefusal(testDescription: "a key secret with the command route assigned",
                                assignments: ["KEY_SECRET=sand/prod/github-app-private-key", "KEY_COMMAND=1"], message: keySecret),
            ] + [("KEY_FILE", "2"), ("KEY_COMMAND", "yes"), ("SOFTNET", "on"), ("BLOCK_IMDS", "true")].map { name, value in
                UserDataRefusal(testDescription: "\(name)=\(value)", assignments: ["\(name)=\(value)"],
                                message: "set \(name) to 1 to turn it on, or to 0 or nothing to turn it off, not \(value)")
            }
    }

    @Test(arguments: UserDataRefusal.all)
    func userDataRefusesWithOneLineThatNamesTheSettingBeforeItDownloadsAnything(_ refusal: UserDataRefusal) async throws {
        let stubs = try await UserDataStubs()
        var text = try UserDataText()
        for setting in Self.requiredSettings(stubs.filesSHA256) where setting.name != refusal.unfilled {
            try text.fill(setting.name, setting.value)
        }
        for change in refusal.changes {
            try text.change(change[0], to: change[1])
        }
        let run = try await stubs.run(refusal.assignments.isEmpty ? text.text : text.withAssignments(refusal.assignments))

        #expect(run.status == 1)
        #expect(run.log == "user-data: \(refusal.message)\n")
        #expect(run.urls.isEmpty && run.args == nil)
    }

    @Test func userDataSaysWhatToChangeWhenADownloadOrAChecksumFails() async throws {
        let base = "https://raw.githubusercontent.com/sebdroid/sand/\(Self.filesRef)/docs/ec2-mac"
        func lastLine(_ run: UserDataRun) -> String {
            run.log.split(separator: "\n").last.map(String.init) ?? ""
        }

        let stubs = try await UserDataStubs()
        let filled = try Self.filledUserData(stubs.filesSHA256).text
        try stubs.failDownload(of: "SHA256SUMS")
        let sums = try await stubs.run(filled)
        #expect(sums.status == 1 && sums.args == nil)
        #expect(lastLine(sums) == "user-data: could not download \(base)/SHA256SUMS; check REPO and FILES_REF, and that the instance reaches raw.githubusercontent.com on port 443")

        let other = try await UserDataStubs()
        try other.failDownload(of: "sand-launch.sh")
        let file = try await other.run(try Self.filledUserData(other.filesSHA256).text)
        #expect(file.status == 1 && file.args == nil)
        #expect(lastLine(file) == "user-data: could not download \(base)/sand-launch.sh; check that the instance reaches raw.githubusercontent.com on port 443")

        let mismatch = try await UserDataStubs()
        let wrongSum = try await mismatch.run(try Self.filledUserData(String(repeating: "0", count: 64)).text)
        #expect(wrongSum.status == 1 && wrongSum.args == nil && wrongSum.urls.count == 1)
        #expect(lastLine(wrongSum) == "user-data: SHA256SUMS at FILES_REF does not match FILES_SHA256; set FILES_SHA256 to the SHA-256 of docs/ec2-mac/SHA256SUMS at FILES_REF")

        let changed = try await UserDataStubs()
        try Data("#!/bin/sh\nexit 0\n".utf8).writeUnsynced(to: changed.served.appendingPathComponent("sand-pf-load.sh"))
        let wrongFile = try await changed.run(try Self.filledUserData(changed.filesSHA256).text)
        #expect(wrongFile.status == 1 && wrongFile.args == nil)
        #expect(lastLine(wrongFile) == "user-data: the files at FILES_REF do not match its SHA256SUMS; set FILES_REF to a commit of REPO whose docs/ec2-mac files pass shasum -a 256 -c SHA256SUMS")
    }

    @Test func userDataWithEverySettingAssignedAboveItStaysUnderTheUserDataLimit() throws {
        let name = String(repeating: "n", count: 512)
        let arn = "arn:aws:secretsmanager:xx-example-1:123456789012:secret:\(name)-AbCdEf"
        let values = [
            "REPO": "\(String(repeating: "o", count: 39))/\(String(repeating: "r", count: 100))", "FILES_REF": Self.filesRef,
            "FILES_SHA256": String(repeating: "a", count: 64), "SAND_TAG": "v\(String(repeating: "1", count: 63))",
            "SAND_SHA256": String(repeating: "b", count: 64), "REGION": "xx-example-1", "RUNNER_PREFIX": String(repeating: "p", count: 64),
            "SSM_PREFIX": "/\(name)", "SECRETS_PREFIX": name, "KEY_SECRET": arn, "CONFIG_SECRET": arn,
            "KEY_FILE": "1", "KEY_COMMAND": "0", "SOFTNET": "1", "BLOCK_IMDS": "1",
        ]
        let userData = try UserDataText().withAssignments(Self.userDataSettingNames.map { "\($0)=\(values[$0]!)" })

        #expect(Set(values.keys) == Set(try Self.userDataSettings().map(\.name)))
        #expect(userData.utf8.count <= 16384, "\(userData.utf8.count) bytes")
    }

    @Test func userDataOffersEveryChoiceAsALineToCommentInOrOutAndEverySettingWithADefaultAnAssignmentAboveKeeps() throws {
        let userData = try Script("user-data.sh")
        let settings = try Self.userDataSettings()
        let groups = [
            "if [[ -z ${SSM_PREFIX+set}${SECRETS_PREFIX+set}${KEY_SECRET+set}${CONFIG_SECRET+set} ]]; then":
                ["  SSM_PREFIX=/sand/prod", "  #SECRETS_PREFIX=sand/prod", "  #KEY_SECRET=sand/prod/github-app-private-key", "  #CONFIG_SECRET=sand/prod/sand.yml"],
            "if [[ -z ${KEY_FILE+set}${KEY_COMMAND+set} ]]; then": ["  KEY_FILE=1", "  #KEY_COMMAND=1"],
        ]

        #expect(settings.map(\.name) == Self.userDataSettingNames)
        for (guard_, lines) in groups {
            let start = try #require(userData.index(of: guard_), "\(guard_)")
            let end = try #require(userData.index(of: "fi", after: start))
            for line in lines {
                let index = try #require(userData.index(of: line), "\(line)")
                #expect(start < index && index < end && Script.isComment(userData.lines[index - 1]), "\(line)")
            }
        }
        let grouped = Set(groups.values.joined().map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " #")).components(separatedBy: "=")[0] })
        for name in Self.userDataSettingNames where !grouped.contains(name) {
            let line = try #require(userData.lines.firstIndex { $0.range(of: "^#?\(name)=\\$\\{\(name)-[^}]*\\}$", options: .regularExpression) != nil }, "\(name)")
            #expect(Script.isComment(userData.lines[line - 1]), "\(name)")
        }
        #expect(userData.index(of: "#SOFTNET=${SOFTNET-1}") != nil)
        #expect(userData.index(of: "BLOCK_IMDS=${BLOCK_IMDS-1}") != nil)
        // With set -u, a setting whose line is commented out stops the script unless it is read with a default. Only an
        // args+= line, which runs after a check that read it with one, reads it bare.
        for name in Self.userDataSettingNames.dropFirst(7) {
            let unguarded = userData.code.filter { $0.range(of: "\\$\(name)\\b|\\$\\{\(name)\\}", options: .regularExpression) != nil }
            #expect(unguarded.allSatisfy { $0.hasPrefix("  args+=(") }, "\(name): \(unguarded)")
        }
    }

    @Test func userDataChecksItsSettingsOnceItsLogIsOpenAndBeforeItDownloadsAnything() throws {
        let userData = try Script("user-data.sh")
        let log = try #require(userData.index(of: "exec >>/var/log/sand-bootstrap.log 2>&1"))
        let download = try #require(userData.index(of: "mkdir -p \"$dir\""))
        let checks = userData.lines.indices.filter { userData.lines[$0].contains("|| fail \"") && !userData.lines[$0].contains("curl ") && !userData.lines[$0].contains("shasum ") }

        #expect(checks.count == 5, "\(checks.map { userData.lines[$0] })")
        #expect(checks.allSatisfy { log < $0 && $0 < download })
        #expect(userData.index(of: "stores=(${SSM_PREFIX:+ssm} ${SECRETS_PREFIX:+prefix} ${${KEY_SECRET:-${CONFIG_SECRET:-}}:+secrets})") != nil)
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

    @Test func theEC2GuideListsEveryUserDataSettingWithTheScriptsDefault() throws {
        var defaults: [String: String] = [:]
        for setting in try Self.userDataSettings() {
            defaults[setting.name] = setting.commented ? "Not set" : setting.value == "REPLACE_ME" ? "**Required.**" : "`\(setting.value)`"
        }
        let guide = try Self.guide("ec2-mac.md").components(separatedBy: "\n")
        let header = try #require(guide.firstIndex(of: "| Variable | Description | Default |"))
        var listed: [String: String] = [:]
        for row in guide[(header + 2)...].prefix(while: { $0.hasPrefix("| ") }) {
            let cells = row.dropFirst(2).dropLast(2).components(separatedBy: " | ")
            try #require(cells.count == 3, "\(row)")
            let name = cells[0].trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            #expect(listed[name] == nil, "\(name)")
            listed[name] = cells[2]
        }

        #expect(listed == defaults)
        #expect(guide.filter { $0 == "| Variable | Description | Default |" }.count == 1)
    }

    // Builds the user data the way Terraform would: <<- strips the smallest indent its lines share and fills ${...},
    // while file() returns the script as written. The result runs against the stubs, so the order of the join, the
    // shebang and every assignment are all checked by what the script then passes to the setup script.
    @Test func theEC2GuidesTerraformExampleGivesUserDataThatStartsWithItsShebangAndSetsUpTheHost() async throws {
        let block = try #require(Self.codeBlocks(try Self.guide("ec2-mac.md")).first { $0.hasPrefix("hcl\n") && $0.contains("aws_instance") })
        let lines = block.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.hasSuffix("sand_settings = <<-EOT") })
        let end = try #require(lines.indices.first { $0 > start && lines[$0].trimmingCharacters(in: .whitespaces) == "EOT" })
        let body = lines[(start + 1)..<end]
        let indent = body.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
        let stubs = try await UserDataStubs()
        let variables = ["var.sand_files_ref": Self.filesRef, "var.sand_files_sha256": stubs.filesSHA256, "var.sand_tag": "v0.0.0-example",
                         "var.sand_sha256": String(repeating: "5", count: 64), "var.region": "xx-example-1"]
        var settings = body.map { String($0.dropFirst(indent)) }.joined(separator: "\n") + "\n"
        for (name, value) in variables {
            settings = settings.replacingOccurrences(of: "${\(name)}", with: value)
        }
        let names = settings.components(separatedBy: "\n").dropFirst(2).filter { !$0.isEmpty }.map { $0.components(separatedBy: "=")[0] }
        let join = try #require(lines.lazy.compactMap { $0.firstMatch(of: /^  user_data += join\("", \[(.*)\]\)$/) }.first)
        let script = try String(contentsOf: Self.directory.appendingPathComponent("user-data.sh"), encoding: .utf8)
        let pieces = ["local.sand_settings": settings, "file(\"${path.module}/user-data.sh\")": script]
        let userData = try join.1.components(separatedBy: ", ").map { try #require(pieces[$0], "\($0)") }.joined()
        let run = try await stubs.run(userData)

        #expect(settings.hasPrefix("#!/bin/zsh\nset -e\n"), "\(settings)")
        #expect(!settings.contains("${") && !settings.contains("REPLACE_ME"), "\(settings)")
        #expect(!names.isEmpty && names.allSatisfy { Self.userDataSettingNames.contains($0) }, "\(names)")
        #expect(!block.contains("templatefile"))
        #expect(run.status == 0, "\(run.log)")
        #expect(run.args == stubs.expectedArgs.dropLast() + ["ec2-1", "--ssm-prefix", "/sand/prod", "--block-imds"], "\(run.log)")
    }

    @Test func theEC2GuideSaysWhereAFirstBootThatFailedLeftItsReason() throws {
        let guide = try Self.guide("ec2-mac.md")

        #expect(guide.contains("sudo tail -n 20 /var/log/sand-bootstrap.log"))
    }
}
