import Foundation
import Testing
@testable import sand

// The host setup files in docs/ec2-mac set up a real host, so these checks only read them, apart from a copy of
// user-data.sh and a few functions of the setup script that run against stubs as the test's user. Each one pins the
// statements a fix added and their order, and some pin message text, so a comment can change freely but a renamed
// function, a reworded message or a reshaped statement means updating the check.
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

    // A copy of the wrapper whose two sand paths lead into a temporary folder, with security as a fake and a PATH that
    // leaves out /usr/bin, so no run depends on the sand this Mac has. A sand fake records the path it ran as, then
    // its arguments.
    struct WrapperCopy {
        static let linkPath = "/usr/local/bin/sand"
        static let homebrewPath = "/opt/homebrew/bin/sand"

        let folder: URL
        let home: URL
        let bin: URL
        let link: URL
        let homebrew: URL
        let called: URL
        let script: URL

        init() throws {
            folder = try TemporaryFolders.make("wrapper")
            home = folder.appendingPathComponent("home")
            bin = folder.appendingPathComponent("bin")
            link = folder.appendingPathComponent("usr-local-bin/sand")
            homebrew = folder.appendingPathComponent("opt-homebrew-bin/sand")
            called = folder.appendingPathComponent("called")
            script = folder.appendingPathComponent("sand-launch.sh")
            for directory in [home, bin, link.deletingLastPathComponent(), homebrew.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try WrapperCopy.write("#!/bin/sh\nexit 0\n", to: bin.appendingPathComponent("security"))
            let wrapper = try String(contentsOf: HostSetupFilesTests.directory.appendingPathComponent("sand-launch.sh"), encoding: .utf8)
            try #require(wrapper.contains("sand=\(WrapperCopy.linkPath)\n") && wrapper.contains("sand=\(WrapperCopy.homebrewPath)\n"))
            try wrapper
                .replacingOccurrences(of: WrapperCopy.linkPath, with: link.path)
                .replacingOccurrences(of: WrapperCopy.homebrewPath, with: homebrew.path)
                .writeUnsynced(to: script, atomically: true)
        }

        static func write(_ text: String, to url: URL) throws {
            try Data(text.utf8).writeUnsynced(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        func installSand(at url: URL) throws {
            try WrapperCopy.write("#!/bin/sh\n[ \"$1 $2\" = \"run --help\" ] && { echo '--watch-config'; exit 0; }\n{ echo \"$0\"; for a in \"$@\"; do echo \"$a\"; done; } > '\(called.path)'\n", to: url)
        }

        // The job's working folder is the home, as the plist's WorkingDirectory says. zsh keeps a PWD that names the
        // folder it starts in, so the paths the wrapper builds from it are spelled as the test spells them.
        func run(_ arguments: [String] = [], in workingFolder: URL? = nil, environment: [String: String] = [:]) async throws -> (status: Int32, output: String) {
            let workingFolder = workingFolder ?? home
            let base = ["HOME": home.path, "PATH": "\(bin.path):/bin", "PWD": workingFolder.path]
            return try await HostSetupFilesTests.run("/bin/zsh", [script.path] + arguments, in: workingFolder, environment: base.merging(environment) { $1 })
        }

        func recorded() throws -> [String] {
            try String(contentsOf: called, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        // Empty files at paths below the copy's folder; a path that ends in / is made a folder.
        func make(_ paths: [String]) throws {
            for path in paths {
                let url = folder.appendingPathComponent(path)
                if path.hasSuffix("/") {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                } else {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().writeUnsynced(to: url)
                }
            }
        }

        func unreadLines(runs found: String, unread: [String]) -> String {
            unread.map { "sand-launch: sand runs \(folder.path)/\(found), so \(folder.path)/\($0) is not read; remove one of them\n" }.joined()
        }
    }

    // The wrapper only runs sand run, with every argument it was given after its own, so the job's first start pulls
    // the images.
    @Test(arguments: [
        ([], ["run", "--watch-config"]),
        (["prepare", "--log-level", "debug"], ["run", "--watch-config", "prepare", "--log-level", "debug"]),
    ])
    func theWrapperRunsSandRunOnTheJobsConfigWithItsArguments(_ arguments: [String], expected: [String]) async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.link)

        let result = try await copy.run(arguments)

        #expect(result.status == 0, "\(result.output)")
        #expect(try copy.recorded() == [copy.link.path] + expected)
    }

    // Without SAND_CONFIG, sand finds the config from the job's working folder: ./sand.yml, then the config folder's
    // config.yml, and a sand after 0.1.2 also ~/sand.yml. The wrapper passes no --config and only names each file
    // after the first that sand leaves unread. From the home, ./sand.yml and ~/sand.yml are one file.
    @Test(arguments: [
        ("home", [String](), nil, [String]()),
        ("home", ["home/sand.yml"], "home/sand.yml", []),
        ("home", ["home/.config/sand/config.yml"], "home/.config/sand/config.yml", []),
        ("home", ["home/sand.yml", "home/.config/sand/config.yml"], "home/sand.yml", ["home/.config/sand/config.yml"]),
        ("home", ["home/sand.yml/", "home/.config/sand/config.yml"], "home/.config/sand/config.yml", []),
        ("work", ["work/sand.yml", "home/.config/sand/config.yml", "home/sand.yml"], "work/sand.yml", ["home/.config/sand/config.yml", "home/sand.yml"]),
        ("work", ["home/.config/sand/config.yml", "home/sand.yml"], "home/.config/sand/config.yml", ["home/sand.yml"]),
        ("work", ["home/sand.yml"], "home/sand.yml", []),
    ] as [(String, [String], String?, [String])])
    func theWrapperLeavesFindingTheConfigToSand(_ workingFolder: String, files: [String], found: String?, unread: [String]) async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.link)
        try copy.make(files + ["\(workingFolder)/"])

        let result = try await copy.run(in: copy.folder.appendingPathComponent(workingFolder))

        #expect(result.status == 0, "\(result.output)")
        #expect(try copy.recorded() == [copy.link.path, "run", "--watch-config"])
        #expect(result.output == (found.map { copy.unreadLines(runs: $0, unread: unread) } ?? ""), "\(result.output)")
    }

    // An absolute XDG_CONFIG_HOME moves the config folder for sand, so the wrapper looks there too.
    @Test func theWrapperLooksInTheConfigFolderThatXDGConfigHomeNames() async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.link)
        try copy.make(["home/.config/sand/config.yml", "xdg/sand/config.yml", "home/sand.yml"])

        let result = try await copy.run(environment: ["XDG_CONFIG_HOME": copy.folder.appendingPathComponent("xdg").path])

        #expect(result.status == 0, "\(result.output)")
        #expect(try copy.recorded() == [copy.link.path, "run", "--watch-config"])
        #expect(result.output == copy.unreadLines(runs: "home/sand.yml", unread: ["xdg/sand/config.yml"]), "\(result.output)")
    }

    // The wrapper checks the env file's owner and mode with stat and id, which the copy's PATH has only through these
    // links.
    @Test func theWrapperRunsTheEnvFilesSandConfig() async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.link)
        for tool in ["stat", "id"] {
            try FileManager.default.createSymbolicLink(atPath: copy.bin.appendingPathComponent(tool).path, withDestinationPath: "/usr/bin/\(tool)")
        }
        let folder = copy.home.appendingPathComponent(".config/sand")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().writeUnsynced(to: copy.home.appendingPathComponent("sand.yml"))
        try Data().writeUnsynced(to: folder.appendingPathComponent("config.yml"))
        let config = copy.folder.appendingPathComponent("elsewhere.yml").path
        let env = folder.appendingPathComponent("env")
        try Data("SAND_CONFIG=\(config)\n".utf8).writeUnsynced(to: env)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: env.path)

        let result = try await copy.run()

        #expect(result.status == 0, "\(result.output)")
        #expect(try copy.recorded() == [copy.link.path, "run", "--watch-config", "--config", config])
        #expect(result.output.isEmpty, "\(result.output)")
    }

    @Test func theWrapperStartsHomebrewsSandWhenThereIsNoLink() async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.homebrew)

        let result = try await copy.run()

        #expect(result.status == 0, "\(result.output)")
        let recorded = try copy.recorded()
        #expect(recorded.first == copy.homebrew.path, "\(recorded)")
    }

    // The README's install by hand puts sand in /usr/local/bin, so a host that has it runs that sand and not Homebrew's.
    @Test func theWrapperStartsTheSandInUsrLocalBinOverHomebrews() async throws {
        let copy = try WrapperCopy()
        try copy.installSand(at: copy.link)
        try copy.installSand(at: copy.homebrew)

        let result = try await copy.run()

        #expect(result.status == 0, "\(result.output)")
        let recorded = try copy.recorded()
        #expect(recorded.first == copy.link.path, "\(recorded)")
    }

    @Test func theWrapperStartsHomebrewsSandWhenTheLinksTargetIsGone() async throws {
        let copy = try WrapperCopy()
        try FileManager.default.createSymbolicLink(atPath: copy.link.path, withDestinationPath: copy.folder.appendingPathComponent("gone/sand").path)
        try copy.installSand(at: copy.homebrew)

        let result = try await copy.run()

        #expect(result.status == 0, "\(result.output)")
        let recorded = try copy.recorded()
        #expect(recorded.first == copy.homebrew.path, "\(recorded)")
    }

    @Test func theWrapperRefusesToStartWhenNeitherSandCanBeRun() async throws {
        let copy = try WrapperCopy()

        let result = try await copy.run()

        #expect(result.status == 78, "\(result.output)")
        #expect(result.output.contains("refusing to start sand: neither \(copy.link.path) nor \(copy.homebrew.path) can be run\n"), "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: copy.called.path))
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
        // A message can name --phase install --upgrade, so quoted text does not count.
        let installs = bootstrap.code.filter {
            let command = $0.replacingOccurrences(of: #""[^"]*""#, with: "\"\"", options: .regularExpression)
            return command.range(of: #"\binstall +-"#, options: .regularExpression) != nil && command.range(of: #"\binstall +-d "#, options: .regularExpression) == nil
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
        #expect(Self.inOrder(bootstrap.body(of: "require_run_user_can_run"), ["for program in \"$brew_sand\" \"$brew_prefix/bin/tart\"; do", "as_user \"$program\" --help", "|| die"]))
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

    // Homebrew loads a formula only from a trusted tap, and a formula named after a version also loads the one without a
    // version, so a page trusts both taps as wholes, and only inside a block of the README's lines, in their order.
    static let brewLines = [
        "brew tap openai/tools", "brew trust openai/tools", "brew tap sebdroid/tap", "brew trust sebdroid/tap", "brew install sebdroid/tap/sand",
    ]

    static func trustsOnlyInBrewLines(_ text: String) -> Bool {
        let blocks = codeBlocks(text).filter { block in
            block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } == ["sh"] + brewLines
        }
        return text.components(separatedBy: "brew trust").count - 1 == blocks.count * brewLines.filter { $0.hasPrefix("brew trust") }.count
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
            #expect(Self.trustsOnlyInBrewLines(text), "\(page)")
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

    @Test func aRerunLeavesMatchingFilesAloneAndMovesAnOldSandLinkInOneRename() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.inOrder(bootstrap.body(of: "retire_sand_link"), [
            "if [[ $(readlink \"$bin_dir/sand\") != \"$brew_sand\" ]]; then",
            "ln -s \"$brew_sand\" \"$work/sand-link\"",
            "mv -fh \"$work/sand-link\" \"$bin_dir/sand\"",
        ]))
        #expect(!bootstrap.matches(#"\bln +-[a-z]*f"#))
        #expect(bootstrap.contains("[[ -e $brew_prefix/opt/tart || -f $state_dir/tart-version ]] || check_disk"))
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
    static let typeWarmTypes = routeTypes.replacingOccurrences(of: "name: golden } } }", with: "name: golden } }, warm: 1, maxRunners: 3 }")
    static let typeWarmTypesWithoutCap = typeWarmTypes.replacingOccurrences(of: ", maxRunners: 3", with: "")
    static let severalTargets = onDemandRoutes.replacingOccurrences(of: "[ios]", with: "[ios, android]")
    static let severalTargetsLine = severalTargets + "\n    overrides: [{ runnerType: macos-27, warm: 1 }]"

    // verify reads the Routes table that sand validate prints, so each config's own table goes through the script's
    // has_warm_runner, which says whether to wait for SSH to a warm VM or for polls.
    @Test(arguments: [
        ("only on-demand routes", routeTypes, [onDemandRoutes], false),
        ("a warm route", routeTypes, [warmRoutes], true),
        ("only script entries", routeTypes, [scriptEntries], true),
        ("on-demand routes and script entries", routeTypes, [onDemandRoutes, scriptEntries], true),
        ("a type's warm on several targets that also boots on demand", typeWarmTypes, [severalTargets], true),
        ("a type's warm on several targets with no cap", typeWarmTypesWithoutCap, [severalTargets], true),
        ("a line's warm on several targets", routeTypes, [severalTargetsLine], true),
    ])
    func verifyWaitsForAWarmVMOnlyWhenTheRoutesTableKeepsOne(_ name: String, types: String, sections: [String], warm: Bool) async throws {
        let config = try Config.load(path: writeTempFile(contents: ([types] + sections).joined(separator: "\n")).path)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let table = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)))
        let routes = try TemporaryFolders.make("routes").appendingPathComponent("validate.txt")
        try Data((["Config is valid.", ""] + table).joined(separator: "\n").utf8).writeUnsynced(to: routes)

        let run = try await Self.runFunctions(["has_warm_runner"], setup: "", call: """
            if has_warm_runner "$(<'\(routes.path)')"; then print -r -- ssh; else print -r -- polls; fi
            """)

        #expect(table.first == "Routes:", "\(name)")
        #expect(!name.contains("several targets") || table.contains { $0.hasSuffix("(warm 1 for each target)") }, "\(name)")
        #expect(run.status == 0 && run.output == (warm ? "ssh\n" : "polls\n"), "\(name): \(run.output)\n\(table.joined(separator: "\n"))")
    }

    @Test func aSignalStillRemovesTheWorkDirectoryThatCanHoldTheKey() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(bootstrap.index(of: "trap 'exit 129' HUP") != nil)
        #expect(bootstrap.index(of: "trap 'exit 130' INT") != nil)
        #expect(bootstrap.index(of: "trap 'exit 143' TERM") != nil)
        #expect(Self.inOrder(bootstrap.body(of: "prepare"), ["remove_stale_work_dirs", "mktemp -d \"$state_dir/work.$$.XXXXXX\""]))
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

    // MARK: Homebrew

    // Before prepare changes anything, so a Mac that cannot take Tart's formula is left as it was.
    @Test func theSetupRefusesAMacOSBefore26AtItsStart() async throws {
        let prepare = try Script("sand-host-bootstrap.sh").body(of: "prepare")

        #expect(Self.inOrder(prepare, ["die \"needs macOS on Apple silicon\"", "require_macos", "require_root_only_dir", "install -d", "mktemp -d"]))
        for (version, expected) in [
            ("15.7.1", "die: needs macOS 26 or later, and this Mac has macOS 15.7.1; set up an older Mac by hand as the README's Install describes\n"),
            ("26.0", "passed\n"), ("27.1.2", "passed\n"),
        ] {
            let run = try await Self.runFunctions(["require_macos"], setup: "sw_vers() { print -r -- \(version); }", call: "require_macos; print -r -- passed")
            #expect(run.output == expected, "\(version): \(run.output)")
        }
    }

    // brew runs as the user that owns the prefix, who can be the run user or another one, and never as root or as a uid
    // that sudo cannot name.
    @Test func theSetupRunsHomebrewAsItsOwnerAndRefusesOneThatIsMissingOrRoots() async throws {
        let prepare = try Script("sand-host-bootstrap.sh").body(of: "prepare")
        let user = NSUserName()

        #expect(Self.inOrder(prepare, ["[[ $phase != (install|all) ]] || require_brew", "require_root_only_dir", "install -d"]))
        for (owner, brew, expected) in [
            (user, false, "die: Homebrew is not installed at $dir/homebrew; install it first, or install sand by hand as the README's Install describes\n"),
            ("root", true, "die: $dir/homebrew is owned by root, and the script never runs Homebrew as root; give it to the user that installed Homebrew\n"),
            ("502", true, "die: $dir/homebrew is owned by uid 502, which has no account; give it to the user that installed Homebrew\n"),
            ("someone-else", true, "brew as someone-else, sand as \(user)\n"),
            (user, true, "brew as \(user), sand as \(user)\n"),
        ] {
            let run = try await Self.runFunctions(["require_brew"], setup: """
                brew_prefix=$dir/homebrew brew=$dir/homebrew/bin/brew
                mkdir -p $brew_prefix/bin
                \(brew ? "print -r -- '#!/bin/sh' >$brew && chmod 755 $brew" : ":")
                stat() { [[ $* == "-f %Su $brew_prefix" ]] && print -r -- \(owner); }
                """, call: "require_brew; print -r -- \"brew as $brew_user, sand as $run_user\"")
            #expect(run.output == expected.replacingOccurrences(of: "$dir", with: run.folder.path), "\(owner), brew \(brew): \(run.output)")
        }
    }

    // Homebrew's owner can be another user, so the run user may lack the right to run what it installed. The check
    // runs once the chosen sand is linked, and before an old link moves to it.
    @Test func theInstallStopsWhenTheRunUserCannotRunHomebrewsSandOrTart() async throws {
        let setup = "brew_prefix=$dir/homebrew brew_sand=$dir/homebrew/bin/sand brew_user=someone-else"
        let fine = try await Self.runFunctions(["require_run_user_can_run"], setup: setup + "\nas_user() { print -r -- \"$*\" >>$dir/ran; }", call: "require_run_user_can_run")
        let ran = try String(contentsOf: fine.folder.appendingPathComponent("ran"), encoding: .utf8)
        #expect(fine.status == 0 && fine.output.isEmpty, "\(fine.output)")
        #expect(ran == "\(fine.folder.path)/homebrew/bin/sand --help\n\(fine.folder.path)/homebrew/bin/tart --help\n", "\(ran)")

        for denied in ["bin/sand", "bin/tart"] {
            let run = try await Self.runFunctions(["require_run_user_can_run"], setup: setup + "\nas_user() { [[ $1 != $dir/homebrew/\(denied) ]]; }", call: "require_run_user_can_run")
            #expect(run.status == 1 && run.output == "die: \(NSUserName()) cannot run \(run.folder.path)/homebrew/\(denied), which Homebrew installed as someone-else; let other users read and search \(run.folder.path)/homebrew\n", "\(run.output)")
        }
        #expect(Self.inOrder(try Script("sand-host-bootstrap.sh").body(of: "install_with_brew"), ["as_brew pin $pins", "link_chosen_sand"]))
        #expect(Self.inOrder(try Script("sand-host-bootstrap.sh").body(of: "phase_install"), ["install_with_brew", "require_run_user_can_run", "retire_sand_link"]))
    }

    // A user owns Homebrew's folder, so root's PATH leaves it out, and only the run user's commands search it. They find
    // sand and softnet in /usr/local/bin before Homebrew's, and the AWS CLI, which can be only in Homebrew's folder, runs as
    // the run user too.
    @Test func rootSearchesNoFolderTheRunUserCanWriteAndTheAWSCLIRunsAsTheRunUser() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let runs = bootstrap.code.filter { $0.contains("\"$aws_cli\" ") }

        #expect(bootstrap.code.filter { $0.hasPrefix("export PATH=") } == ["export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"])
        #expect(try Self.readonlyValue("user_path", in: bootstrap) == "/usr/local/bin:$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(bootstrap.body(of: "as_user").contains("  sudo -u \"$run_user\" -H env \"PATH=$user_path\" \"$@\""))
        #expect(bootstrap.body(of: "find_aws_cli").contains { $0.hasPrefix("  aws_cli=$(PATH=$user_path; command -v aws) || die ") })
        #expect(runs.count == 2 && runs.allSatisfy { $0.hasPrefix("  as_user \"$aws_cli\" ") }, "\(runs)")
    }

    // The options that pinned a download are gone, and what picks the formula is checked before anything changes, since
    // --sand-version becomes part of the formula's name.
    @Test func theSetupTakesTheTapTheVersionAndUpgradeAndRefusesTheOptionsOfTheDownload() async throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let start = try #require(bootstrap.index(of: "while (( $# > 0 )); do"))
        let end = try #require(bootstrap.index(of: "done", after: start))
        let folder = try TemporaryFolders.make("options")
        func parse(_ arguments: String) async throws -> String {
            let lines = ["set -euo pipefail", "usage() { :; }", #"die() { print -r -- "die: $*"; exit 1; }"#, "tap=sebdroid/tap sand_version= upgrade=0", "set -- \(arguments)"]
                + bootstrap.lines[start...end] + [#"print -r -- "$tap $sand_version $upgrade""#]
            let script = folder.appendingPathComponent("parse.zsh")
            try Data(lines.joined(separator: "\n").utf8).writeUnsynced(to: script)
            return try await Self.run("/bin/zsh", ["-f", script.path], in: folder).output
        }

        #expect(try await parse("--tap example/tap --sand-version 1.2.3 --upgrade") == "example/tap 1.2.3 1\n")
        #expect(try await parse("") == "sebdroid/tap  0\n")
        #expect(try await parse("--sand-version") == "die: --sand-version needs a value\n")
        for option in ["--sand-tag", "--sand-sha256", "--tart-version", "--tart-sha256", "--repo"] {
            #expect(try await parse("\(option) x") == "die: unknown option \(option)\n", "\(option)")
        }

        for (tap, version, expected) in [
            ("sebdroid/tap", "", "passed"), ("example-org/my.tap", "1.2.3", "passed"),
            ("x/y/z", "", "die: --tap has an unexpected format: x/y/z"), ("/tap", "", "die: --tap has an unexpected format: /tap"),
            ("''", "", "die: --tap has an unexpected format: "), ("sebdroid/tap", "1.2", "die: --sand-version has an unexpected format: 1.2"),
            ("sebdroid/tap", "1.2.3-rc", "die: --sand-version has an unexpected format: 1.2.3-rc"), ("sebdroid/tap", "../1.2.3", "die: --sand-version has an unexpected format: ../1.2.3"),
        ] {
            let run = try await Self.runFunctions(Self.optionFunctions, setup: try Self.installOptions + "\ntap=\(tap) sand_version=\(version)",
                                                  call: "check_install_options; print -r -- passed")
            #expect(run.output == expected + "\n", "\(tap) \(version): \(run.output)")
        }
    }

    static let optionFunctions = ["require_match", "is_old_tart_wrapper", "has_old_tart", "check_install_options"]

    // The job counts as loaded while $dir/loaded exists.
    static var installOptions: String {
        get throws {
            let wrapper = try #require(try Script("sand-host-bootstrap.sh").lines.first { $0.hasPrefix("readonly old_tart_wrapper=") }).dropFirst("readonly ".count)
            return "tap=sebdroid/tap sand_version= block_imds=0 softnet=0 pf_plist=$dir/none state_dir=$dir/state bin_dir=$dir/bin \(wrapper)\nmkdir -p $dir/state $dir/bin\njob_loaded() { [[ -f $dir/loaded ]]; }"
        }
    }

    // A host whose runners used Softnet keeps passing --softnet, as with --block-imds, so options and host never disagree.
    // The script's record or the file in /usr/local/bin shows it.
    @Test func theInstallRefusesToLeaveOutSoftnetWhereTheHostHasIt() async throws {
        let refusal = "die: $dir/bin/softnet is installed, so pass --softnet again; to drop Softnet, remove $dir/bin/softnet and $dir/state/softnet-version first\n"
        for (setup, softnet, expected) in [
            ("print -r -- 0.26.0 >$dir/state/softnet-version", 0, refusal), ("print -r -- 0.26.0 >$dir/state/softnet-version", 1, "passed\n"),
            (": >$dir/bin/softnet", 0, refusal), (": >$dir/bin/softnet", 1, "passed\n"), (":", 0, "passed\n"), (":", 1, "passed\n"),
        ] {
            let run = try await Self.runFunctions(Self.optionFunctions, setup: try Self.installOptions + "\nsoftnet=\(softnet)\n\(setup)",
                                                  call: "check_install_options; print -r -- passed")
            #expect(run.output == expected.replacingOccurrences(of: "$dir", with: run.folder.path), "\(setup), softnet \(softnet): \(run.output)")
        }
        #expect(Self.inOrder(try Script("sand-host-bootstrap.sh").body(of: "phase_install"), ["check_install_options", "install_with_brew"]))
    }

    static let brewFunctions = ["as_brew", "brew_installed", "trust_taps", "brew_left_all_in_place", "unlink_other_sand", "link_chosen_sand", "install_with_brew"]
    static let trustCalls = ["tap openai/tools", "trust openai/tools", "tap sebdroid/tap", "trust sebdroid/tap"]

    // Every brew call as the shell saw it, without the sudo and env in front, which each one must have, as the user that
    // owns Homebrew.
    static func brewCalls(_ run: FunctionRun, owner: String = NSUserName()) -> [String] {
        let prefix = "sudo -u \(owner) -H env PATH=\(run.folder.path)/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ASK=1 HOMEBREW_NO_COLOR=1 HOMEBREW_NO_EMOJI=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_INSTALL_UPGRADE=1 \(run.folder.path)/homebrew/bin/brew "
        let text = (try? String(contentsOf: run.folder.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        let calls = text.split(separator: "\n").map(String.init)
        #expect(calls.allSatisfy { $0.hasPrefix(prefix) }, "\(calls)")
        return calls.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
    }

    // sudo records the call, fails it when $dir/fail names its brew command, lets it do nothing when $dir/no-op does, and
    // sends the run SIGTERM when $dir/signal does. place lays a formula out as Homebrew does, a keg in Cellar with its opt
    // link, and links its command into bin when that is free and $dir/unlinked does not exist, as Homebrew links a
    // formula named after a version only when no other sand is linked. installed lists the formulae placed before the
    // run, and an install places each one it names, and with sand's formula tart and softnet too, then fails when
    // $dir/fail-after names its command. With upgrade every formula starts outdated; an upgrade leaves outdated only what
    // $dir/upgrade-leaves lists, and outdated prints that and fails. unlink removes Homebrew's bin/sand when it leads to
    // the formula's keg, and link makes it lead there but fails while another formula's is there, as Homebrew refuses to
    // link over it. A call that is not brew's is codesign's, which it records and finds Tart's signature valid unless
    // $dir/unsigned exists.
    static func brewSetup(version: String = "", upgrade: Bool = false, installed: [String] = [], owner: String? = nil, tap: String = "sebdroid/tap") throws -> String {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let formula = try #require(bootstrap.lines.first { $0.hasPrefix("sand_formula=") })
        let program = try #require(bootstrap.lines.first { $0.hasPrefix("sand_program=") })
        return """
            \(try #require(bootstrap.lines.first { $0.hasPrefix("export PATH=") }))
            brew_prefix=$dir/homebrew brew=$dir/homebrew/bin/brew brew_sand=$dir/homebrew/bin/sand tart_tap=\(try Self.readonlyValue("tart_tap", in: bootstrap))
            tap=\(tap) sand_version=\(version) upgrade=\(upgrade ? 1 : 0) unpinned=() relink= brew_user=\(owner ?? "$run_user")
            \(formula)
            \(program)
            place() {
              local keg=../Cellar/$1/1.0.0 base=${1%@*}
              mkdir -p $brew_prefix/Cellar/$1/1.0.0/bin $brew_prefix/opt $brew_prefix/bin
              print -r -- '#!/bin/sh' >$brew_prefix/Cellar/$1/1.0.0/bin/$base && chmod 755 $brew_prefix/Cellar/$1/1.0.0/bin/$base
              [[ -e $brew_prefix/opt/$1 ]] || command ln -s $keg $brew_prefix/opt/$1
              [[ -f $dir/unlinked || -e $brew_prefix/bin/$base || -L $brew_prefix/bin/$base ]] || command ln -s $keg/bin/$base $brew_prefix/bin/$base
            }
            for name in \(installed.joined(separator: " ")); do place $name; done
            \(upgrade ? "print -rl -- $sand_formula $tart_tap/tart $tart_tap/softnet >$dir/outdated" : ":")
            sudo() {
              if (( ! ${argv[(Ie)$brew]} )); then
                print -r -- "sudo $*" >>$dir/codesign
                [[ ! -f $dir/unsigned ]] || return 1
                return 0
              fi
              print -r -- "sudo $*" >>$dir/calls
              [[ ! -f $dir/signal || " $* " != *" $(<$dir/signal) "* ]] || kill -TERM $$
              [[ ! -f $dir/fail || " $* " != *" $(<$dir/fail) "* ]] || return 1
              [[ ! -f $dir/no-op || " $* " != *" $(<$dir/no-op) "* ]] || return 0
              local i=${argv[(Ie)$brew]} name
              case ${argv[i+1]} in
                (install)
                  for name in ${argv[i+2,-1]:#-*}; do
                    place ${name:t}
                    [[ ${name:t} != sand* ]] || { place tart; place softnet; }
                  done
                  ;;
                (unlink) [[ ! $brew_prefix/bin/sand -ef $brew_prefix/opt/${argv[i+2]}/bin/sand ]] || command rm $brew_prefix/bin/sand ;;
                (link)
                  name=${argv[i+2]:t}
                  [[ ! -e $brew_prefix/bin/sand && ! -L $brew_prefix/bin/sand || $brew_prefix/bin/sand -ef $brew_prefix/opt/$name/bin/sand ]] || return 1
                  [[ -e $brew_prefix/bin/sand ]] || command ln -s $(command readlink $brew_prefix/opt/$name)/bin/sand $brew_prefix/bin/sand
                  ;;
                (upgrade) if [[ -f $dir/upgrade-leaves ]]; then command mv $dir/upgrade-leaves $dir/outdated; else command rm -f $dir/outdated; fi ;;
                (outdated) [[ ! -f $dir/outdated ]] || { print -r -- "$(<$dir/outdated)"; return 1; } ;;
              esac
              [[ ! -f $dir/fail-after || " $* " != *" $(<$dir/fail-after) "* ]]
            }
            """
    }

    // As the script's own traps do, so that a run that ends early pins again what it unpinned.
    static let brewTraps = "stop_disabled=0 explained=1 last_note=\ntrap 'finish $?' EXIT ZERR\ntrap 'exit 143' TERM"

    // A first install takes the commands the README shows, as the prefix owner, then pins what must not move on
    // its own. Tart and Softnet stay pinned; a formula named after a version never changes, so only the newest one is.
    @Test func aFirstInstallTapsAndTrustsBothTapsThenInstallsTheFormulaAndPinsAsHomebrewsOwner() async throws {
        let other = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(owner: "someone-else"), call: "install_with_brew")
        #expect(other.status == 0 && other.output.contains("note: installing sebdroid/tap/sand, openai/tools/tart, openai/tools/softnet with Homebrew as someone-else"), "\(other.output)")
        #expect(Self.brewCalls(other, owner: "someone-else") == Self.trustCalls + [
            "install sebdroid/tap/sand", "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand",
        ])

        let linked = "install_with_brew; [[ $brew_sand -ef $sand_program ]] && print -r -- $sand_program"
        let newest = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(), call: linked)
        #expect(newest.status == 0, "\(newest.output)")
        #expect(Self.brewCalls(newest) == Self.trustCalls + [
            "install sebdroid/tap/sand", "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand",
        ])
        #expect(newest.output.hasSuffix("\(newest.folder.path)/homebrew/opt/sand/bin/sand\n"), "\(newest.output)")
        #expect(Self.codesignCalls(newest).isEmpty && !newest.output.contains("going on"))

        let version = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", installed: ["sand", "tart", "softnet"]), call: linked)
        #expect(version.status == 0, "\(version.output)")
        #expect(Self.brewCalls(version) == ["unlink sand"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", "pin openai/tools/tart openai/tools/softnet"])
        #expect(version.output.hasSuffix("\(version.folder.path)/homebrew/opt/sand@1.2.3/bin/sand\n"), "\(version.output)")

        let clean = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3"), call: linked)
        #expect(clean.status == 0, "\(clean.output)")
        #expect(Self.brewCalls(clean) == Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", "pin openai/tools/tart openai/tools/softnet"])

        let otherTap = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(tap: "other/tap"), call: "install_with_brew")
        #expect(otherTap.status == 0, "\(otherTap.output)")
        #expect(Self.brewCalls(otherTap) == [
            "tap openai/tools", "trust openai/tools", "tap other/tap", "trust other/tap", "install other/tap/sand", "pin openai/tools/tart openai/tools/softnet other/tap/sand",
        ])
    }

    // Homebrew's own line says why; the script's line says which step it was.
    @Test(arguments: ["tap", "trust"])
    func aTapOrTrustThatFailsStopsTheInstallWithALineThatNamesIt(_ step: String) async throws {
        let run = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup() + "\nprint -r -- \(step) >$dir/fail", call: "install_with_brew")

        #expect(run.status == 1 && run.output.hasSuffix("die: brew \(step) openai/tools failed; see the lines above\n"), "\(run.output)")
        #expect(!Self.brewCalls(run).contains { $0.hasPrefix("install") })
    }

    @Test func aRerunInstallsAndUpgradesNothingThatIsInstalledAndUpgradeUnpinsUpgradesAndPinsAgain() async throws {
        let all = ["sand", "tart", "softnet"]
        let rerun = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(installed: all), call: "install_with_brew")
        #expect(rerun.status == 0 && rerun.output.contains("note: sebdroid/tap/sand, tart and softnet already installed"), "\(rerun.output)")
        #expect(Self.brewCalls(rerun) == ["pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand"])
        #expect(Self.codesignCalls(rerun).isEmpty && !rerun.output.contains("going on"))

        let pins = "openai/tools/tart openai/tools/softnet sebdroid/tap/sand"
        let upgrade = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(upgrade: true, installed: all), call: "install_with_brew")
        #expect(upgrade.status == 0, "\(upgrade.output)")
        #expect(Self.brewCalls(upgrade) == Self.trustCalls + ["update", "unpin \(pins)", "upgrade sebdroid/tap/sand openai/tools/tart openai/tools/softnet", "pin \(pins)"])
        #expect(Self.codesignCalls(upgrade).isEmpty && !upgrade.output.contains("going on"))

        let version = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", upgrade: true, installed: ["sand@1.2.3", "tart", "softnet"]),
                                                  call: "install_with_brew")
        #expect(Self.brewCalls(version) == Self.trustCalls + [
            "update", "unpin openai/tools/tart openai/tools/softnet", "upgrade sebdroid/tap/sand@1.2.3 openai/tools/tart openai/tools/softnet",
            "pin openai/tools/tart openai/tools/softnet",
        ])
    }

    // An upgrade that fails, or a run that a signal ends while the pins are off, still leaves them on, as Homebrew's owner.
    @Test(arguments: ["fail", "signal"])
    func anUpgradeThatEndsEarlyPinsAgainWhatItUnpinned(_ how: String) async throws {
        let pins = "openai/tools/tart openai/tools/softnet sebdroid/tap/sand"
        let run = try await Self.runFunctions(Self.brewFunctions + ["finish"], setup: try Self.brewSetup(upgrade: true, installed: ["sand", "tart", "softnet"], owner: "someone-else")
                                              + "\n\(Self.brewTraps)\nprint -r -- upgrade >$dir/\(how)", call: "install_with_brew")

        let checked = how == "fail" ? [Self.outdatedCall] : []
        #expect(Self.brewCalls(run, owner: "someone-else") == Self.trustCalls + ["update", "unpin \(pins)", "upgrade sebdroid/tap/sand openai/tools/tart openai/tools/softnet"] + checked + ["pin \(pins)"])
        if how == "fail" {
            #expect(run.status == 1 && run.output.hasSuffix("die: brew upgrade failed; see the lines above. What it upgraded stays, and what it unpinned is pinned again\n"), "\(run.output)")
        } else {
            #expect(run.status == 143, "\(run.output)")
        }
    }

    static func inPlaceNote(_ state: String = "installed") -> String {
        "note: Homebrew ended with an error, but sebdroid/tap/sand, tart and softnet are \(state) and tart's signature is valid; going on. See its lines above\n"
    }

    static let outdatedCall = "outdated --formula --quiet sebdroid/tap/sand openai/tools/tart openai/tools/softnet"

    // Every codesign call, without the sudo and env in front, which each one must have, as the user that owns Homebrew
    // and with the shell's own PATH, which brewSetup sets as the script does, without Homebrew's folder.
    static func codesignCalls(_ run: FunctionRun) -> [String] {
        let prefix = "sudo -u \(NSUserName()) -H env PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin codesign "
        let text = (try? String(contentsOf: run.folder.appendingPathComponent("codesign"), encoding: .utf8)) ?? ""
        let calls = text.split(separator: "\n").map(String.init)
        #expect(calls.allSatisfy { $0.hasPrefix(prefix) }, "\(calls)")
        return calls.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
    }

    // Homebrew can end with an error after it installed everything, so the install goes on when every formula and
    // Homebrew's tart command are in place and Tart's app is still signed, and otherwise stops with the line it always had.
    @Test func anInstallThatEndsWithAnErrorGoesOnOnlyWhenEverythingIsInPlaceAndTartsSignatureIsValid() async throws {
        let failed = "die: brew install failed; see the lines above; when it names a pinned formula, run again with --upgrade, which lets tart and softnet move too\n"

        let goesOn = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup() + "\nprint -r -- install >$dir/fail-after",
                                                 call: "install_with_brew; print -r -- reached")
        #expect(goesOn.status == 0 && goesOn.output.hasSuffix(Self.inPlaceNote() + "reached\n"), "\(goesOn.output)")
        #expect(Self.brewCalls(goesOn) == Self.trustCalls + ["install sebdroid/tap/sand", "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand"])
        #expect(Self.codesignCalls(goesOn) == ["--verify --strict -R=anchor apple generic \(goesOn.folder.path)/homebrew/opt/tart/libexec/tart.app"])

        let rest = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(installed: ["sand"]) + "\nprint -r -- install >$dir/fail-after",
                                               call: "install_with_brew; print -r -- reached")
        #expect(rest.status == 0 && rest.output.hasSuffix(Self.inPlaceNote() + "reached\n"), "\(rest.output)")
        #expect(Self.brewCalls(rest) == Self.trustCalls + ["install openai/tools/tart openai/tools/softnet", "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand"])

        let unsigned = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup() + "\nprint -r -- install >$dir/fail-after\n: >$dir/unsigned",
                                                   call: "install_with_brew; print -r -- reached")
        #expect(unsigned.status == 1 && unsigned.output.hasSuffix(failed) && !unsigned.output.contains("going on"), "\(unsigned.output)")
        #expect(Self.brewCalls(unsigned) == Self.trustCalls + ["install sebdroid/tap/sand"])
        #expect(Self.codesignCalls(unsigned).count == 1)

        let unlinked = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup() + "\nprint -r -- install >$dir/fail-after\n: >$dir/unlinked",
                                                   call: "install_with_brew; print -r -- reached")
        #expect(unlinked.status == 1 && unlinked.output.hasSuffix(failed) && !unlinked.output.contains("going on"), "\(unlinked.output)")
        #expect(Self.codesignCalls(unlinked).isEmpty)

        let missing = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup() + "\nprint -r -- install >$dir/fail",
                                                  call: "install_with_brew; print -r -- reached")
        #expect(missing.status == 1 && missing.output.hasSuffix(failed), "\(missing.output)")
        #expect(Self.codesignCalls(missing).isEmpty)
    }

    // An upgrade goes on after an error only when it left nothing outdated, and pins again either way.
    @Test func anUpgradeThatEndsWithAnErrorGoesOnOnlyWhenNothingIsLeftOutdatedAndPinsAgain() async throws {
        let pins = "openai/tools/tart openai/tools/softnet sebdroid/tap/sand"
        let calls = Self.trustCalls + ["update", "unpin \(pins)", "upgrade sebdroid/tap/sand openai/tools/tart openai/tools/softnet", Self.outdatedCall, "pin \(pins)"]
        let setup = try Self.brewSetup(upgrade: true, installed: ["sand", "tart", "softnet"]) + "\n\(Self.brewTraps)\nprint -r -- upgrade >$dir/fail-after"

        let done = try await Self.runFunctions(Self.brewFunctions + ["finish"], setup: setup, call: "install_with_brew; print -r -- reached")
        #expect(done.status == 0 && done.output.hasSuffix(Self.inPlaceNote("installed and up to date") + "reached\n"), "\(done.output)")
        #expect(Self.brewCalls(done) == calls)
        #expect(Self.codesignCalls(done).count == 1)

        let halfway = try await Self.runFunctions(Self.brewFunctions + ["finish"], setup: setup + "\nprint -r -- openai/tools/tart >$dir/upgrade-leaves",
                                                  call: "install_with_brew; print -r -- reached")
        #expect(halfway.status == 1 && halfway.output.hasSuffix("die: brew upgrade failed; see the lines above. What it upgraded stays, and what it unpinned is pinned again\n"),
                "\(halfway.output)")
        #expect(!halfway.output.contains("going on") && Self.codesignCalls(halfway).isEmpty)
        #expect(Self.brewCalls(halfway) == calls)
    }

    // codesign comes from root's PATH, which leaves out Homebrew's folder, runs as Homebrew's owner, and only reads.
    @Test func theSignatureCheckRunsTheSystemsCodesignAsHomebrewsOwnerAndOnlyVerifies() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let body = bootstrap.body(of: "brew_left_all_in_place")

        #expect(body.filter { $0.contains("codesign") && !$0.hasPrefix("#") } == [
            "  sudo -u \"$brew_user\" -H env \"PATH=$PATH\" codesign --verify --strict -R='anchor apple generic' \"$brew_prefix/opt/tart/libexec/tart.app\" \\",
        ], "\(body)")
        #expect(bootstrap.lines.contains("export PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"))
    }

    // Homebrew installs nothing that needs a newer release of a pinned formula, so another --sand-version unpins Tart and
    // Softnet only with --upgrade, and without it a failed install says so. What is missing is installed by its name.
    @Test func anotherVersionOrAMissingFormulaIsInstalledAndOnlyUpgradeUnpins() async throws {
        let all = ["sand", "tart", "softnet"]
        let pinned = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", installed: all) + "\nprint -r -- install >$dir/fail",
                                                 call: "install_with_brew")
        #expect(pinned.status == 1 && pinned.output.hasSuffix("die: brew install failed; see the lines above; when it names a pinned formula, run again with --upgrade, which lets tart and softnet move too\n"), "\(pinned.output)")
        #expect(Self.brewCalls(pinned) == ["unlink sand"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3"])

        let upgrade = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", upgrade: true, installed: all), call: "install_with_brew")
        #expect(upgrade.status == 0, "\(upgrade.output)")
        #expect(Self.brewCalls(upgrade) == Self.trustCalls + [
            "update", "unpin openai/tools/tart openai/tools/softnet", "unlink sand", "install sebdroid/tap/sand@1.2.3",
            "upgrade sebdroid/tap/sand@1.2.3 openai/tools/tart openai/tools/softnet", "pin openai/tools/tart openai/tools/softnet",
        ])

        let missing = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(installed: ["sand"]), call: "install_with_brew")
        #expect(missing.status == 0, "\(missing.output)")
        #expect(Self.brewCalls(missing) == Self.trustCalls + [
            "install openai/tools/tart openai/tools/softnet", "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand",
        ])
    }

    // A keg as Homebrew lays it out, with its opt link and one for each alias and, when linked, Homebrew's bin/sand.
    static func keg(_ formula: String, _ version: String, aliases: [String] = [], linked: Bool = true) -> String {
        let keg = "\(formula)/\(version)"
        return """
            mkdir -p $brew_prefix/Cellar/\(keg)/bin $brew_prefix/opt $brew_prefix/bin
            print -r -- '#!/bin/sh' >$brew_prefix/Cellar/\(keg)/bin/sand && chmod 755 $brew_prefix/Cellar/\(keg)/bin/sand
            for name in \(([formula] + aliases).joined(separator: " ")); do command ln -s ../Cellar/\(keg) $brew_prefix/opt/$name; done
            \(linked ? "command ln -s ../Cellar/\(keg)/bin/sand $brew_prefix/bin/sand" : ":")
            """
    }

    // The wrapper starts the sand in Homebrew's bin, so the chosen formula's sand is the one linked there. Homebrew
    // refuses to link a sand over another one, so another sand linked there is unlinked first, as Homebrew's owner, and
    // the chosen one is linked after the install when Homebrew left it out. The rack to unlink comes from the link, so an
    // alias such as sand@1 is never named, and nothing that is not a sand's is unlinked.
    @Test func theChosenSandIsLinkedIntoHomebrewsBinOnceAnyOtherIsUnlinked() async throws {
        let check = "install_with_brew; [[ $brew_sand -ef $sand_program ]] && print -r -- chosen-linked"
        func run(_ version: String, _ host: String, call: String? = nil) async throws -> FunctionRun {
            try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: version, installed: ["tart", "softnet"]) + "\n" + host, call: call ?? check)
        }
        let pinsWithout = "pin openai/tools/tart openai/tools/softnet"
        let pinsWith = "pin openai/tools/tart openai/tools/softnet sebdroid/tap/sand"

        let older = try await run("1.2.3", Self.keg("sand@1.2.2", "1.2.2"))
        #expect(older.status == 0 && older.output.contains("note: unlinking sand@1.2.2 from \(older.folder.path)/homebrew/bin\n"), "\(older.output)")
        #expect(older.output.hasSuffix("chosen-linked\n"), "\(older.output)")
        #expect(Self.brewCalls(older) == ["unlink sand@1.2.2"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", pinsWithout])

        let leftOut = try await run("1.2.3", Self.keg("sand@1.2.2", "1.2.2") + "\n: >$dir/unlinked")
        #expect(leftOut.status == 0 && leftOut.output.contains("note: linking sebdroid/tap/sand@1.2.3 into \(leftOut.folder.path)/homebrew/bin\n"), "\(leftOut.output)")
        #expect(leftOut.output.hasSuffix("chosen-linked\n"), "\(leftOut.output)")
        #expect(Self.brewCalls(leftOut) == ["unlink sand@1.2.2"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", pinsWithout, "link sebdroid/tap/sand@1.2.3"])

        let switched = try await run("1.2.3", Self.keg("sand", "1.2.0") + "\n" + Self.keg("sand@1.2.3", "1.2.3", linked: false))
        #expect(switched.status == 0 && switched.output.hasSuffix("chosen-linked\n"), "\(switched.output)")
        #expect(Self.brewCalls(switched) == ["unlink sand", pinsWithout, "link sebdroid/tap/sand@1.2.3"])

        let newest = try await run("", Self.keg("sand@1.2.2", "1.2.2"))
        #expect(newest.status == 0 && newest.output.hasSuffix("chosen-linked\n"), "\(newest.output)")
        #expect(Self.brewCalls(newest) == ["unlink sand@1.2.2"] + Self.trustCalls + ["install sebdroid/tap/sand", pinsWith])

        let back = try await run("", Self.keg("sand", "1.2.0", linked: false) + "\n" + Self.keg("sand@1.2.2", "1.2.2"))
        #expect(back.status == 0 && back.output.hasSuffix("chosen-linked\n"), "\(back.output)")
        #expect(Self.brewCalls(back) == ["unlink sand@1.2.2", pinsWith, "link sebdroid/tap/sand"])

        let alias = try await run("1.2.3", Self.keg("sand", "1.2.0", aliases: ["sand@1"]))
        #expect(alias.status == 0 && alias.output.hasSuffix("chosen-linked\n"), "\(alias.output)")
        #expect(Self.brewCalls(alias) == ["unlink sand"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", pinsWithout])

        let same = try await run("1.2.3", Self.keg("sand@1.2.3", "1.2.3"))
        #expect(same.status == 0 && same.output.hasSuffix("chosen-linked\n"), "\(same.output)")
        #expect(!same.output.contains("note: unlinking") && !same.output.contains("note: linking"), "\(same.output)")
        #expect(Self.brewCalls(same) == [pinsWithout])

        let rerun = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", installed: ["sand@1.2.3", "tart", "softnet"]), call: check)
        #expect(rerun.status == 0 && rerun.output.contains("note: sebdroid/tap/sand@1.2.3, tart and softnet already installed") && rerun.output.hasSuffix("chosen-linked\n"), "\(rerun.output)")
        #expect(Self.brewCalls(rerun) == [pinsWithout])

        // Homebrew then refuses the link, and the script stops with the line that names it.
        let other = "mkdir -p $brew_prefix/bin && command ln -s ../Cellar/other/1.0/bin/sand $brew_prefix/bin/sand"
        let foreign = try await run("", other)
        #expect(foreign.status == 1 && foreign.output.hasSuffix("die: brew link sebdroid/tap/sand failed; see the lines above\n"), "\(foreign.output)")
        #expect(Self.brewCalls(foreign) == Self.trustCalls + ["install sebdroid/tap/sand", pinsWith, "link sebdroid/tap/sand"])

        // A link made by hand whose path only looks like a rack's leads outside the rack's folder, so it is not unlinked.
        let byHand = Self.keg("sand", "1.2.0", linked: false)
            + "\nmkdir -p $dir/src/sand/.build/release && print -r -- '#!/bin/sh' >$dir/src/sand/.build/release/sand && command ln -s $dir/src/sand/.build/release/sand $brew_prefix/bin/sand"
        let handMade = try await run("1.2.3", byHand)
        #expect(handMade.status == 1 && handMade.output.hasSuffix("die: brew link sebdroid/tap/sand@1.2.3 failed; see the lines above\n"), "\(handMade.output)")
        #expect(!handMade.output.contains("note: unlinking"), "\(handMade.output)")
        #expect(Self.brewCalls(handMade) == Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", pinsWithout, "link sebdroid/tap/sand@1.2.3"])
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: handMade.folder.appendingPathComponent("homebrew/bin/sand").path)) == "\(handMade.folder.path)/src/sand/.build/release/sand")

        let failed = try await run("1.2.3", Self.keg("sand@1.2.2", "1.2.2") + "\nprint -r -- unlink >$dir/fail", call: "install_with_brew")
        #expect(failed.status == 1 && failed.output.hasSuffix("die: brew unlink sand@1.2.2 failed; see the lines above\n"), "\(failed.output)")
        #expect(Self.brewCalls(failed) == ["unlink sand@1.2.2"])
    }

    // A link that Homebrew reports as done can still leave something else in its bin, so the install ends only once
    // Homebrew's sand is the chosen formula's, and otherwise says what is there.
    @Test func theInstallStopsUnlessHomebrewsSandIsTheChosenFormulasAfterTheLink() async throws {
        let unlinked = Self.keg("sand@1.2.3", "1.2.3", linked: false) + "\nprint -r -- link >$dir/no-op"
        let advice = "not the sand of sebdroid/tap/sand@1.2.3, which the wrapper is to start; have Homebrew link sebdroid/tap/sand@1.2.3 there as \(NSUserName()) and run install again\n"
        for (host, what) in [
            ("mkdir -p $brew_prefix/bin && command ln -s ../Cellar/other/1.0/bin/sand $brew_prefix/bin/sand", "a link to ../Cellar/other/1.0/bin/sand"),
            ("mkdir -p $brew_prefix/bin && print -r -- '#!/bin/sh' >$brew_prefix/bin/sand", "a file"),
            (":", "missing"),
        ] {
            let run = try await Self.runFunctions(Self.brewFunctions, setup: try Self.brewSetup(version: "1.2.3", installed: ["tart", "softnet"]) + "\n\(unlinked)\n\(host)",
                                                  call: "install_with_brew")
            #expect(run.status == 1 && run.output.hasSuffix("die: \(run.folder.path)/homebrew/bin/sand is \(what), \(advice)"), "\(host): \(run.output)")
            #expect(Self.brewCalls(run) == ["pin openai/tools/tart openai/tools/softnet", "link sebdroid/tap/sand@1.2.3"], "\(host)")
        }
    }

    // Between the unlink and the link no sand is in Homebrew's bin, so a run that fails there links the one it unlinked
    // again as it ends, and still stops with the line of what failed, also when that link fails too.
    @Test func aRunThatFailsAfterTheUnlinkLinksTheOtherSandAgain() async throws {
        func run(_ host: String, fail: String, installed: [String] = ["tart", "softnet"]) async throws -> FunctionRun {
            try await Self.runFunctions(Self.brewFunctions + ["finish"], setup: try Self.brewSetup(version: "1.2.3", installed: installed)
                                        + "\n\(host)\n\(Self.brewTraps)\nprint -r -- '\(fail)' >$dir/fail", call: "install_with_brew")
        }
        func linked(_ run: FunctionRun) -> String? {
            try? FileManager.default.destinationOfSymbolicLink(atPath: run.folder.appendingPathComponent("homebrew/bin/sand").path)
        }
        let switching = Self.keg("sand", "1.2.0") + "\n" + Self.keg("sand@1.2.3", "1.2.3", linked: false)

        let link = try await run(switching, fail: "link sebdroid/tap/sand@1.2.3")
        #expect(link.status == 1 && link.output.hasSuffix("die: brew link sebdroid/tap/sand@1.2.3 failed; see the lines above\n"), "\(link.output)")
        #expect(Self.brewCalls(link) == ["unlink sand", "pin openai/tools/tart openai/tools/softnet", "link sebdroid/tap/sand@1.2.3", "link sand"])
        #expect(linked(link) == "../Cellar/sand/1.2.0/bin/sand")

        let install = try await run(":", fail: "install", installed: ["sand", "tart", "softnet"])
        #expect(install.status == 1 && install.output.hasSuffix("die: brew install failed; see the lines above; when it names a pinned formula, run again with --upgrade, which lets tart and softnet move too\n"), "\(install.output)")
        #expect(Self.brewCalls(install) == ["unlink sand"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", "link sand"])
        #expect(linked(install) == "../Cellar/sand/1.0.0/bin/sand")

        let both = try await run(switching, fail: "link")
        #expect(both.status == 1, "\(both.output)")
        #expect(Self.inOrder(both.output.components(separatedBy: "\n"), [
            "die: brew link sebdroid/tap/sand@1.2.3 failed; see the lines above",
            "sand-bootstrap: error: Homebrew could not link sand again; link it by hand as \(NSUserName())",
        ]), "\(both.output)")
        #expect(Self.brewCalls(both) == ["unlink sand", "pin openai/tools/tart openai/tools/softnet", "link sebdroid/tap/sand@1.2.3", "link sand"])

        let unlink = try await run(Self.keg("sand", "1.2.0"), fail: "unlink")
        #expect(unlink.status == 1 && unlink.output.hasSuffix("die: brew unlink sand failed; see the lines above\n"), "\(unlink.output)")
        #expect(Self.brewCalls(unlink) == ["unlink sand"])
    }

    // Once a sand is in Homebrew's bin again, a run that stops later leaves it there: the chosen one after the link, or
    // after an install that Homebrew linked by itself. A link that Homebrew reports as done but that leaves no sand there
    // links the other one again.
    @Test func theOtherSandIsLinkedAgainOnlyWhileHomebrewsBinHasNoSand() async throws {
        let switching = Self.keg("sand", "1.2.0") + "\n" + Self.keg("sand@1.2.3", "1.2.3", linked: false)
        func run(_ host: String, _ extra: String, call: String) async throws -> FunctionRun {
            try await Self.runFunctions(Self.brewFunctions + ["finish"], setup: try Self.brewSetup(version: "1.2.3", installed: ["tart", "softnet"])
                                        + "\n\(host)\n\(Self.brewTraps)\n\(extra)", call: call)
        }
        func linked(_ run: FunctionRun) -> String? {
            try? FileManager.default.destinationOfSymbolicLink(atPath: run.folder.appendingPathComponent("homebrew/bin/sand").path)
        }

        let later = try await run(switching, ":", call: "install_with_brew; exit 1")
        #expect(later.status == 1 && !later.output.contains("could not link"), "\(later.output)")
        #expect(Self.brewCalls(later) == ["unlink sand", "pin openai/tools/tart openai/tools/softnet", "link sebdroid/tap/sand@1.2.3"])
        #expect(linked(later) == "../Cellar/sand@1.2.3/1.2.3/bin/sand")

        let pin = try await run(Self.keg("sand", "1.2.0"), "print -r -- pin >$dir/fail", call: "install_with_brew")
        #expect(pin.status == 1 && !pin.output.contains("could not link"), "\(pin.output)")
        #expect(Self.brewCalls(pin) == ["unlink sand"] + Self.trustCalls + ["install sebdroid/tap/sand@1.2.3", "pin openai/tools/tart openai/tools/softnet"])
        #expect(linked(pin) == "../Cellar/sand@1.2.3/1.0.0/bin/sand")

        let noop = try await run(switching, "print -r -- 'link sebdroid/tap/sand@1.2.3' >$dir/no-op", call: "install_with_brew")
        #expect(noop.status == 1 && noop.output.contains("die: \(noop.folder.path)/homebrew/bin/sand is missing, "), "\(noop.output)")
        #expect(Self.brewCalls(noop) == ["unlink sand", "pin openai/tools/tart openai/tools/softnet", "link sebdroid/tap/sand@1.2.3", "link sand"])
        #expect(linked(noop) == "../Cellar/sand/1.2.0/bin/sand")
    }

    // Root never runs brew itself, and as_brew is the only way to it.
    @Test func brewRunsOnlyThroughSudoAsHomebrewsOwner() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let runs = bootstrap.code.filter { $0.contains("\"$brew\"") }

        #expect(runs.count == 1 && runs.allSatisfy { bootstrap.body(of: "as_brew").contains($0) }, "\(runs)")
        #expect(bootstrap.body(of: "as_brew").dropFirst().first?.hasPrefix("  sudo -u \"$brew_user\" -H env ") == true)
        #expect(bootstrap.body(of: "finish").contains { $0.contains("as_brew pin $unpinned || ") && $0.contains("pin them by hand as $brew_user") })
        #expect(!bootstrap.matches(#"(^|[\s;&|(])brew +[a-z]"#))
    }

    // The fake host's /usr/local/bin and libexec_dir are folders under $dir, Homebrew's sand is a file there, and mv
    // records each call before it moves. The job counts as loaded while $dir/loaded exists.
    static let sandLinkHost = """
        bin_dir=$dir/bin libexec_dir=$dir/libexec brew_prefix=$dir/homebrew brew_sand=$dir/homebrew/bin/sand
        mkdir -p $bin_dir $brew_prefix/bin $libexec_dir/v1.0.0 $work
        print -r -- '#!/bin/sh' >$brew_sand && chmod 755 $brew_sand
        job_loaded() { [[ -f $dir/loaded ]]; }
        mv() { print -r -- "mv $*" >>$dir/moved; command mv "$@"; }
        """

    // The old links that the script, the guides and the README's install by hand made, as each leads from /usr/local/bin.
    static let oldSandLinks = ["$dir/homebrew/opt/sand/bin/sand", "$dir/homebrew/opt/sand@1.2.3/bin/sand", "$dir/homebrew/bin/sand", "$dir/libexec/v1.0.0/sand"]

    // The wrapper starts /usr/local/bin/sand before Homebrew's sand. An old link goes once the wrapper and the job's
    // files are in place. A sand that runs was started through it and runs that path again when it reloads, so with the
    // job loaded the link leads to Homebrew's sand instead, moved in one rename, until start removes it.
    @Test func anOldSandLinkGoesWithTheJobOutAndLeadsToHomebrewsSandWhileItIsLoaded() async throws {
        #expect(Self.inOrder(try Script("sand-host-bootstrap.sh").body(of: "phase_install"), ["install_runner_job", "retire_sand_link", "retire_old_install"]))
        for link in Self.oldSandLinks {
            let out = try await Self.runFunctions(["is_old_sand_link", "retire_sand_link"], setup: Self.sandLinkHost + "\ncommand ln -s \(link) $bin_dir/sand", call: "retire_sand_link")
            #expect(out.status == 0 && out.output == "note: removing \(out.folder.path)/bin/sand, which the wrapper would start before Homebrew's sand\n", "\(link): \(out.output)")
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: out.folder.appendingPathComponent("bin/sand").path)) == nil, "\(link)")

            let loaded = try await Self.runFunctions(["is_old_sand_link", "retire_sand_link"], setup: Self.sandLinkHost + "\ncommand ln -s \(link) $bin_dir/sand\n: >$dir/loaded",
                                                     call: "retire_sand_link")
            let path = loaded.folder.path
            let moved = (try? String(contentsOf: loaded.folder.appendingPathComponent("moved"), encoding: .utf8)) ?? ""
            #expect(loaded.status == 0 && loaded.output == "note: \(path)/bin/sand leads to \(path)/homebrew/bin/sand while dev.sand.runner is loaded, since the sand started through it runs it again when it reloads; a start that loads the job again removes it\n", "\(link): \(loaded.output)")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: "\(path)/bin/sand") == "\(path)/homebrew/bin/sand", "\(link)")
            #expect(moved == (link == "$dir/homebrew/bin/sand" ? "" : "mv -fh \(path)/work/sand-link \(path)/bin/sand\n"), "\(link): \(moved)")
        }

        let none = try await Self.runFunctions(["is_old_sand_link", "retire_sand_link"], setup: Self.sandLinkHost + "\n: >$dir/loaded", call: "retire_sand_link")
        #expect(none.status == 0 && none.output.isEmpty, "\(none.output)")
        #expect(!FileManager.default.fileExists(atPath: none.folder.appendingPathComponent("bin/sand").path))
    }

    // Anything else at /usr/local/bin/sand would be what the wrapper starts, so install stops before it changes anything.
    @Test func theInstallRefusesASandInUsrLocalBinThatNoGuideOrOlderScriptPutThere() async throws {
        let refusal = "die: the wrapper would start $dir/bin/sand instead of Homebrew's sand, and it is not a link that this script or sand's guides made; remove it\n"
        let others = ["print -r -- '#!/bin/sh' >$dir/bin/sand", "command ln -s /somewhere/sand $dir/bin/sand", "command ln -s $dir/libexec-other/sand $dir/bin/sand"]
        var cases: [(host: String, expected: String)] = [(":", "passed\n")]
        cases += Self.oldSandLinks.map { (host: "command ln -s \($0) $dir/bin/sand", expected: "passed\n") }
        cases += others.map { (host: $0, expected: refusal) }
        for (host, expected) in cases {
            for loaded in [false, true] {
                let run = try await Self.runFunctions(Self.optionFunctions + ["is_old_sand_link"], setup: try Self.installOptions + "\nlibexec_dir=$dir/libexec brew_prefix=$dir/homebrew\n" + host
                                                      + (loaded ? "\n: >$dir/loaded" : ""), call: "check_install_options; print -r -- passed")
                #expect(run.output == expected.replacingOccurrences(of: "$dir", with: run.folder.path), "\(host), loaded \(loaded): \(run.output)")
            }
        }
    }

    // Only the link that install leaves while the job is loaded leads to Homebrew's sand, and start removes it just
    // before it loads the job. Any other link stays, so a host that an older script set up keeps the sand it starts
    // until an install moves its link.
    @Test func startRemovesOnlyTheLinkToHomebrewsSandAndOnlyJustBeforeItLoadsTheJob() async throws {
        let start = try Script("sand-host-bootstrap.sh").body(of: "phase_start")
        #expect(Self.inOrder(start, [
            "    if job_loaded \"$runner_label\"; then\n      note \"$runner_label is already loaded and up to date\"\n    else\n      remove_tart_wrapper\n      remove_sand_link\n      launchctl bootstrap system \"$runner_plist\"\n",
        ]))
        #expect(start.filter { $0.contains("remove_sand_link") }.count == 1)

        for (host, removed) in [
            ("command ln -s $dir/homebrew/bin/sand $bin_dir/sand", true), ("command ln -s $dir/homebrew/opt/sand/bin/sand $bin_dir/sand", false),
            ("command ln -s $dir/libexec/v1.0.0/sand $bin_dir/sand", false), ("print -r -- '#!/bin/sh' >$bin_dir/sand", false), (":", false),
        ] {
            let run = try await Self.runFunctions(["remove_sand_link"], setup: Self.sandLinkHost + "\n" + host, call: "remove_sand_link")
            let path = run.folder.path
            let left = FileManager.default.fileExists(atPath: "\(path)/bin/sand") || (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(path)/bin/sand")) != nil
            #expect(run.status == 0 && run.output == (removed ? "note: removing \(path)/bin/sand, which leads to \(path)/homebrew/bin/sand\n" : ""), "\(host): \(run.output)")
            #expect(left == (!removed && host != ":"), "\(host)")
        }
    }

    @Test(arguments: [0, 1])
    func theInstallPhaseInstallsSoftnetOnlyWithTheSoftnetOption(_ softnet: Int) async throws {
        let steps = [
            "check_install_options", "check_disk", "install_with_brew", "require_run_user_can_run", "remove_tart_wrapper", "install_softnet",
            "set_dhcp_lease", "install_runner_job", "retire_sand_link", "install_pf_rules", "retire_old_install",
        ]
        let run = try await Self.runFunctions(["phase_install"], setup: (["softnet=\(softnet) block_imds=1 brew_prefix=$dir/homebrew state_dir=$dir/state"]
                                                + steps.map { "\($0)() { print -r -- \($0); }" }).joined(separator: "\n"), call: "phase_install")

        #expect(run.status == 0, "\(run.output)")
        #expect(run.output == (steps.filter { softnet == 1 || $0 != "install_softnet" } + ["note: install done", ""]).joined(separator: "\n"), "\(run.output)")
    }

    // Homebrew's softnet has no setuid bit and sits in a folder a user owns, so root fetches the pinned release itself,
    // checks it against the SHA-256 in the script, and installs it in /usr/local/bin owned by root with the bit.
    @Test func softnetComesFromItsPinnedReleaseCheckedAndInstalledByRootWithTheSetuidBit() async throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        #expect(bootstrap.lines.contains("softnet_version=0.26.0"))
        #expect(bootstrap.lines.contains("softnet_sha256=8469759f9cdfaaba52a150b629877985129308461702bc074c3ad7727837db82"))
        #expect(bootstrap.code.filter { $0.contains("install_softnet") }.count == 2)
        #expect(Self.inOrder(bootstrap.body(of: "install_softnet"), [
            "fetch \"https://github.com/openai/softnet/releases/download/$softnet_version/softnet.tar.gz\" \"$softnet_sha256\" \"$work/softnet.tar.gz\"",
            "tar -xzf \"$work/softnet.tar.gz\" --no-same-owner -C \"$work/softnet\" softnet", "install_root_file 4755 \"$work/softnet/softnet\" \"$bin_dir/softnet\"",
            "chmod 4755 \"$bin_dir/softnet\"", "print -r -- \"$softnet_version\" >\"$marker\"",
        ]))
        #expect(Self.inOrder(bootstrap.body(of: "fetch"), ["curl -fsSL ", "-o \"$dest\" \"$url\"", "shasum -a 256 -c - >/dev/null || die \"checksum mismatch for $url\""]))

        // curl hands over a real archive with a softnet in it, and the run takes the archive's own SHA-256 or another one.
        func install(sha: String, installed: String = ":") async throws -> FunctionRun {
            try await Self.runFunctions(["require_match", "fetch", "install_softnet"], setup: """
                softnet_version=0.26.0 bin_dir=$dir/bin state_dir=$dir/state
                mkdir -p $dir/state $dir/release $work && print -r -- softnet-0.26.0 >$dir/release/softnet
                command tar -czf $dir/softnet.tar.gz -C $dir/release softnet
                softnet_sha256=\(sha)
                curl() { print -r -- "curl ${argv[-1]}" >>$dir/calls; command cp $dir/softnet.tar.gz ${argv[-2]}; }
                install() { print -r -- "install $*" >>$dir/calls; command mkdir -p ${argv[-1]}; }
                install_root_file() { print -r -- "install_root_file $*" >>$dir/calls; command cp $2 $3; }
                chmod() { print -r -- "chmod $*" >>$dir/calls; }
                \(installed)
                """, call: "install_softnet")
        }
        func calls(_ run: FunctionRun) -> String {
            (try? String(contentsOf: run.folder.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        }
        let url = "https://github.com/openai/softnet/releases/download/0.26.0/softnet.tar.gz"

        let fresh = try await install(sha: "$(shasum -a 256 <$dir/softnet.tar.gz | cut -c1-64)")
        let path = fresh.folder.path
        #expect(fresh.status == 0 && fresh.output == "note: installing softnet 0.26.0\n", "\(fresh.output)")
        #expect(calls(fresh) == "curl \(url)\ninstall -d -m 755 -o root -g wheel \(path)/bin\ninstall_root_file 4755 \(path)/work/softnet/softnet \(path)/bin/softnet\nchmod 4755 \(path)/bin/softnet\n", "\(calls(fresh))")
        #expect(try String(contentsOf: fresh.folder.appendingPathComponent("bin/softnet"), encoding: .utf8) == "softnet-0.26.0\n")
        #expect(try String(contentsOf: fresh.folder.appendingPathComponent("state/softnet-version"), encoding: .utf8) == "0.26.0\n")

        let mismatch = try await install(sha: String(repeating: "0", count: 64))
        #expect(mismatch.status == 1 && mismatch.output.hasSuffix("die: checksum mismatch for \(url)\n"), "\(mismatch.output)")
        #expect(calls(mismatch) == "curl \(url)\n")
        #expect(!FileManager.default.fileExists(atPath: mismatch.folder.appendingPathComponent("bin/softnet").path))
        #expect(!FileManager.default.fileExists(atPath: mismatch.folder.appendingPathComponent("state/softnet-version").path))

        let already = try await install(sha: "unused", installed: "mkdir -p $bin_dir && : >$bin_dir/softnet && print -r -- 0.26.0 >$state_dir/softnet-version\nstat() { print -r -- '0 4755'; }")
        #expect(already.status == 0 && already.output == "note: softnet 0.26.0 already installed\n" && calls(already).isEmpty, "\(already.output)")
        let notRoot = try await install(sha: "$(shasum -a 256 <$dir/softnet.tar.gz | cut -c1-64)",
                                        installed: "mkdir -p $bin_dir && : >$bin_dir/softnet && print -r -- 0.26.0 >$state_dir/softnet-version\nstat() { print -r -- '501 0755'; }")
        #expect(notRoot.status == 0 && notRoot.output == "note: installing softnet 0.26.0\n", "\(notRoot.output)")
    }

    // The variables of the script whose value names a place in Homebrew's folder, starting from brew_prefix and every
    // variable assigned or looped over from one of them.
    static func homebrewVariables(_ code: [String]) -> Set<String> {
        var names: Set<String> = ["brew_prefix"]
        func mentions(_ text: String) -> Bool {
            text.contains("/opt/homebrew") || names.contains { text.range(of: "\\$\\{?\(NSRegularExpression.escapedPattern(for: $0))\\b", options: .regularExpression) != nil }
        }
        var grew = true
        while grew {
            grew = false
            for line in code {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                var found: [String] = []
                if let loop = trimmed.firstMatch(of: /^for ([A-Za-z_][A-Za-z0-9_]*) in (.*)$/), mentions(String(loop.2)) {
                    found.append(String(loop.1))
                }
                let statement = trimmed.replacing(#/^(local|readonly|typeset|export)( -[a-zA-Z]+)? /#, with: "")
                if statement.firstMatch(of: /^[A-Za-z_][A-Za-z0-9_]*=/) != nil {
                    for word in statement.split(separator: " ") {
                        guard let assignment = word.firstMatch(of: /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/), mentions(String(assignment.2)) else { continue }
                        found.append(String(assignment.1))
                    }
                }
                for name in found where !names.contains(name) {
                    names.insert(name)
                    grew = true
                }
            }
        }
        return names
    }

    // The statements that copy, change or remove something in Homebrew's folder, enter it, or read from it into a file of
    // root's, with a line that ends in a backslash joined to the next. The one line allowed names Homebrew's sand as
    // the target of a link that it makes in the work directory.
    static func linesThatTouchHomebrew(_ code: [String]) -> [String] {
        let names = homebrewVariables(code)
        let path = "(/opt/homebrew|\\$\\{?(\(names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")))\\b)"
        let command = #"(^|[\s;&|(!{'"])(cp|mv|chmod|chown|chgrp|chflags|rm|ln|install|install_root_file|touch|tee|ditto|rsync|xattr|cat|dd|tar|mkdir|rmdir|cd|pushd|sed|find|xargs|defaults|plutil)\s"#
        let allowed = ["    ln -s \"$brew_sand\" \"$work/sand-link\""]
        var statements: [String] = []
        var pending: String?
        for line in code {
            let joined = pending.map { $0 + " " + line.trimmingCharacters(in: .whitespaces) } ?? line
            if joined.hasSuffix("\\") {
                pending = String(joined.dropLast())
            } else {
                statements.append(joined)
                pending = nil
            }
        }
        return statements.filter { line in
            guard !allowed.contains(line) else { return false }
            let statement = line.replacing(/(die|note) ".*$/, with: "")
            return (statement.range(of: command, options: .regularExpression) != nil && statement.range(of: path, options: .regularExpression) != nil)
                || statement.range(of: ">>?\\s*\"?\(path)", options: .regularExpression) != nil
        }
    }

    // Root never gives ownership or a setuid bit to anything from a folder a user can write, and never changes a file in
    // Homebrew's folder, whose owner could otherwise choose what root runs or installs.
    @Test func nothingInTheScriptCopiesChangesOrRemovesAFileInHomebrewsFolder() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")

        #expect(Self.homebrewVariables(bootstrap.code).isSuperset(of: ["brew_prefix", "brew", "brew_sand", "sand_program"]))
        #expect(Self.linesThatTouchHomebrew(bootstrap.code).isEmpty, "\(Self.linesThatTouchHomebrew(bootstrap.code))")
        #expect(!bootstrap.contains("Cellar"))
        for (lines, offenders) in [
            (["  local real=$brew_prefix/opt/softnet/bin/softnet old", "  as_user cat \"$real\" >\"$work/softnet\"", "  mv -f \"$work/softnet\" \"$real\""], 2),
            (["  for old in $brew_prefix/Cellar/softnet/*/bin/softnet(N.); do", "    as_user zsh -f -c 'cp \"$1\" \"$1.new\"' _ \"$old\""], 1),
            (["  chmod 4755 /opt/homebrew/bin/softnet"], 1), (["  print -r -- x >\"$brew_prefix/opt/softnet/bin/softnet\""], 1),
            (["  install_root_file 4755 \"$work/softnet\" \"$sand_program\""], 1), (["  ln -sf \"$work/x\" \"$brew_sand\""], 1),
            (["  chown root:wheel \"$brew_prefix/bin/softnet\""], 1), (["  install -m 4755 \"$work/softnet\" /opt/homebrew/bin/softnet"], 1),
            (["  rm -f \"$brew\""], 1), (["  cd \"$brew_prefix/bin\"", "  chmod u+s softnet"], 1),
            (["  cp \"$work/softnet\" \\", "    \"$brew_prefix/bin/softnet\""], 1), (["  sed -i '' s/a/b/ \"$brew_prefix/etc/x\""], 1),
            (["  find \"$brew_prefix/bin\" -name softnet -print0 | xargs -0 ls"], 1),
        ] {
            #expect(Self.linesThatTouchHomebrew(bootstrap.code + lines).count == offenders, "\(lines)")
        }
    }

    // The job's PATH and the run user's put /usr/local/bin first, so Tart, which runs the first softnet on PATH, takes
    // root's and not Homebrew's. A tart there would then win over Homebrew's too, so install refuses one that is not the
    // wrapper from before Homebrew, and refuses while a job is loaded on a host that still has that Tart: its sand would
    // take up Homebrew's tart on the old PATH, and the new plist would find the old wrapper. So the wrapper goes with no
    // job loaded, before the new plist is in place.
    @Test func theJobFindsRootsSoftnetFirstAndNoStaleTartBeforeHomebrews() async throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let plist = try #require(NSDictionary(contentsOf: Self.directory.appendingPathComponent("dev.sand.runner.plist")) as? [String: Any])
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])

        #expect(environment["PATH"] == "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(try Self.readonlyValue("user_path", in: bootstrap) == "/usr/local/bin:$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(try Self.readonlyValue("old_tart_wrapper", in: bootstrap) == #"'#!/bin/sh'$'\n''exec /Applications/tart.app/Contents/MacOS/tart "$@"'"#)
        #expect(Self.inOrder(bootstrap.body(of: "phase_install"), ["check_install_options", "install_with_brew", "remove_tart_wrapper", "install_runner_job"]))
        #expect(Self.inOrder(bootstrap.body(of: "phase_start"), ["remove_tart_wrapper", "launchctl bootstrap system \"$runner_plist\""]))
        let guide = try Self.guide("guest-host-isolation.md")
        #expect(guide.contains("Tart runs the first `softnet` it finds on `PATH`, so `/usr/local/bin` has to come before `/opt/homebrew/bin`"))

        let wrapper = try #require(bootstrap.lines.first { $0.hasPrefix("readonly old_tart_wrapper=") }).dropFirst("readonly ".count)
        func remove(tart: String, brewTart: Bool = true) async throws -> FunctionRun {
            try await Self.runFunctions(["is_old_tart_wrapper", "remove_tart_wrapper"], setup: """
                bin_dir=$dir/bin brew_prefix=$dir/homebrew \(wrapper)
                mkdir -p $bin_dir $brew_prefix/bin
                \(tart)
                \(brewTart ? "print -r -- '#!/bin/sh' >$brew_prefix/bin/tart && chmod 755 $brew_prefix/bin/tart" : ":")
                """, call: "remove_tart_wrapper")
        }
        let old = "print -rl -- '#!/bin/sh' 'exec /Applications/tart.app/Contents/MacOS/tart \"$@\"' >$bin_dir/tart"
        func tartLeft(_ run: FunctionRun) -> Bool {
            FileManager.default.fileExists(atPath: run.folder.appendingPathComponent("bin/tart").path)
        }

        let removed = try await remove(tart: old)
        #expect(removed.status == 0 && removed.output == "note: removing \(removed.folder.path)/bin/tart, which runs the Tart from before Homebrew\n" && !tartLeft(removed), "\(removed.output)")
        let noBrewTart = try await remove(tart: old, brewTart: false)
        #expect(noBrewTart.status == 0 && noBrewTart.output.isEmpty && tartLeft(noBrewTart), "\(noBrewTart.output)")
        let other = try await remove(tart: "print -rl -- '#!/bin/sh' 'exec /somewhere/tart \"$@\"' >$bin_dir/tart")
        #expect(other.status == 0 && other.output.isEmpty && tartLeft(other), "\(other.output)")

        let refusal = "die: $dir/bin/tart would come before Homebrew's tart in the job's PATH, and it is not the wrapper this script installed before it used Homebrew; remove it\n"
        for (tart, expected) in [
            (old, "passed\n"), (":", "passed\n"), ("print -r -- '#!/bin/sh' >$dir/bin/tart", refusal), ("command ln -s /opt/homebrew/bin/tart $dir/bin/tart", refusal),
            ("command ln -s /nowhere $dir/bin/tart", refusal),
        ] {
            let run = try await Self.runFunctions(Self.optionFunctions, setup: try Self.installOptions + "\n" + tart.replacingOccurrences(of: "$bin_dir", with: "$dir/bin"),
                                                  call: "check_install_options; print -r -- passed")
            #expect(run.output == expected.replacingOccurrences(of: "$dir", with: run.folder.path), "\(tart): \(run.output)")
        }

        let stopFirst = "die: dev.sand.runner is loaded and this host still has the Tart from before Homebrew; run --phase stop first, then install and start\n"
        for (host, loaded, expected) in [
            ("print -r -- 2.42.0 >$dir/state/tart-version", true, stopFirst), (old, true, stopFirst),
            ("print -r -- 2.42.0 >$dir/state/tart-version", false, "passed\n"), (old, false, "passed\n"), (":", true, "passed\n"),
        ] {
            let run = try await Self.runFunctions(Self.optionFunctions, setup: try Self.installOptions + "\n" + host.replacingOccurrences(of: "$bin_dir", with: "$dir/bin")
                                                  + (loaded ? "\n: >$dir/loaded" : ""), call: "check_install_options; print -r -- passed")
            #expect(run.output == expected, "\(host), loaded \(loaded): \(run.output)")
        }
    }

    // The fake host keeps the old layout's folders, which the script names by variable, under $dir. A line of the
    // functions that named a real folder would act on this Mac, so the run stops before it starts.
    static func retireOldInstall(markers: Bool = true, link: String, loaded: Bool, running: String?, wrapper: Bool = true) async throws -> FunctionRun {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let real = (bootstrap.body(of: "retire_old_install") + bootstrap.body(of: "is_old_tart_wrapper")).filter { $0.contains("/Applications") || $0.contains("/usr/local") }
        try #require(real.isEmpty, "\(real)")
        let wrapperText = try #require(bootstrap.lines.first { $0.hasPrefix("readonly old_tart_wrapper=") }).dropFirst("readonly ".count)
        let setup = """
            libexec_dir=$dir/libexec state_dir=$dir/state bin_dir=$dir/bin tart_app=$dir/Applications/tart.app
            \(wrapperText)
            mkdir -p $dir/libexec/v1.0.0 $dir/libexec/v1.1.0 $dir/libexec/other $dir/state $dir/work $dir/bin $dir/Applications/tart.app
            for tag in v1.0.0 v1.1.0; do print -r -- sand >$dir/libexec/$tag/sand; print -r -- sha >$dir/libexec/$tag/.sha256; done
            : >$dir/libexec/sand-launch.sh; : >$dir/libexec/sand-pf-load.sh; : >$dir/libexec/other/sand
            print -rl -- '#!/bin/sh' 'exec \(wrapper ? "/Applications/tart.app/Contents/MacOS/tart" : "/opt/homebrew/bin/tart") "$@"' >$dir/bin/tart
            : >$dir/bin/softnet
            command ln -s \(link) $dir/bin/sand
            \(markers ? "print -r -- 2.42.0 >$dir/state/tart-version; print -r -- 0.26.0 >$dir/state/softnet-version" : ":")
            job_loaded() { \(loaded ? "return 0" : "return 1"); }
            running_sand() { \(running.map { "print -r -- \"sha \($0)\"" } ?? "return 1"); }
            """
        return try await runFunctions(["is_old_tart_wrapper", "retire_old_install"], setup: setup, call: "retire_old_install")
    }

    static func remaining(_ folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix("run.zsh") && !$0.hasPrefix("work/") }.sorted()
    }

    // The old layout's files go only where the records show the script put them there, and only once the link points away
    // from a tag folder and no sand runs from one. Softnet in /usr/local/bin stays, since --softnet installs it there still.
    @Test func theOldLayoutGoesOnlyByItsRecordsAndOnlyOnceSandRunsFromTheNewInstall() async throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let homebrew = "/opt/homebrew/opt/sand/bin/sand"
        let tagged = "$dir/libexec/v1.1.0/sand"
        let everything = ["Applications", "Applications/tart.app", "bin", "bin/sand", "bin/softnet", "bin/tart", "libexec", "libexec/other", "libexec/other/sand",
                          "libexec/sand-launch.sh", "libexec/sand-pf-load.sh", "libexec/v1.0.0", "libexec/v1.0.0/.sha256", "libexec/v1.0.0/sand",
                          "libexec/v1.1.0", "libexec/v1.1.0/.sha256", "libexec/v1.1.0/sand", "state", "state/softnet-version", "state/tart-version", "work"]
        let kept = ["Applications", "bin", "bin/sand", "bin/softnet", "libexec", "libexec/other", "libexec/other/sand", "libexec/sand-launch.sh", "libexec/sand-pf-load.sh", "state",
                    "state/softnet-version", "work"]

        #expect(try Self.readonlyValue("tart_app", in: bootstrap) == "/Applications/tart.app")
        #expect(try Self.readonlyValue("bin_dir", in: bootstrap) == "/usr/local/bin")
        #expect(!bootstrap.matches(#"rm +-[a-zA-Z]*r[a-zA-Z]* +"?/Applications/tart\.app"#))
        for phase in ["phase_install", "phase_start", "phase_verify"] {
            #expect(bootstrap.body(of: phase).contains("  retire_old_install"), "\(phase)")
        }

        for running in [tagged, nil] {
            let run = try await Self.retireOldInstall(link: homebrew, loaded: true, running: running)
            #expect(run.status == 0 && run.output.contains("note: keeping the install from before Homebrew until Homebrew's sand runs; a later start or verify removes it"), "\(running ?? "unknown"): \(run.output)")
            #expect(try Self.remaining(run.folder) == everything, "\(running ?? "unknown")")
        }

        let linked = try await Self.retireOldInstall(link: tagged, loaded: false, running: tagged)
        #expect(linked.status == 0 && linked.output.isEmpty, "\(linked.output)")
        #expect(try Self.remaining(linked.folder) == everything)

        for loaded in [false, true] {
            let moved = try await Self.retireOldInstall(link: homebrew, loaded: loaded, running: homebrew)
            #expect(moved.status == 0 && moved.output.contains("note: removing the install from before Homebrew"), "\(moved.output)")
            #expect(try Self.remaining(moved.folder) == kept, "loaded \(loaded)")
            #expect(FileManager.default.fileExists(atPath: moved.folder.appendingPathComponent("work/tart-old.app").path))
        }

        let otherTart = try await Self.retireOldInstall(link: homebrew, loaded: false, running: homebrew, wrapper: false)
        #expect(otherTart.status == 0, "\(otherTart.output)")
        #expect(try Self.remaining(otherTart.folder) == (kept + ["bin/tart"]).sorted())

        let unmarked = try await Self.retireOldInstall(markers: false, link: homebrew, loaded: false, running: homebrew)
        #expect(unmarked.status == 0, "\(unmarked.output)")
        #expect(try Self.remaining(unmarked.folder) == ["Applications", "Applications/tart.app", "bin", "bin/sand", "bin/softnet", "bin/tart", "libexec",
                                                        "libexec/other", "libexec/other/sand", "libexec/sand-launch.sh", "libexec/sand-pf-load.sh", "state", "work"])
        #expect(!bootstrap.body(of: "retire_old_install").contains { $0.contains("softnet") })
    }

    // An upgrade can change sand, so phase all asks for --reload or --restart before it installs while sand runs. A
    // plain re-run plans the content of the chosen formula's sand, which install makes the one the wrapper starts, and a
    // formula not installed yet plans a sand that is new.
    @Test func phaseAllPlansTheChosenSandsContentUnlessAskedToUpgradeIt() async throws {
        for (upgrade, installed, planned) in [(0, true, "chosen-sha"), (1, true, "new"), (0, false, "new")] {
            let run = try await Self.runFunctions(["planned_runner_state", "job_config"], setup: """
                upgrade=\(upgrade) sand_program=$dir/homebrew/opt/sand@1.2.3/bin/sand files_dir=$dir
                mkdir -p $dir/homebrew/opt/sand@1.2.3/bin $work
                \(installed ? ": >$sand_program" : ":")
                render_runner_plist() { :; }
                plist_sha() { print -r -- sha; }
                file_sha() { print -r -- sha; }
                user_file_sha() { [[ $2 == $sand_program ]] && print -r -- chosen-sha || print -r -- other-sha; }
                planned_config_sets() { return 1; }
                """, call: "planned_runner_state")
            let sand = run.output.split(separator: "\n").first { $0.hasPrefix("sand ") }
            #expect(run.status == 0 && sand == "sand \(planned)", "upgrade \(upgrade), installed \(installed): \(run.output)")
        }
    }

    // A record holds the SHA-256 of the sand the wrapper starts, so the same program reached through another path is no
    // change: /usr/local/bin/sand when the run user can run it, as after the install by hand, and otherwise Homebrew's.
    @Test func theRecordedSandIsTheContentOfTheOneTheWrapperStarts() async throws {
        for (host, started) in [
            (":", "homebrew/bin/sand"), ("print -r -- '#!/bin/sh' >$bin_dir/sand && chmod 755 $bin_dir/sand", "bin/sand"),
            ("command ln -s $dir/homebrew/bin/sand $bin_dir/sand", "bin/sand"), ("print -r -- '#!/bin/sh' >$bin_dir/sand", "homebrew/bin/sand"),
            ("command ln -s $dir/gone/sand $bin_dir/sand", "homebrew/bin/sand"),
        ] {
            let run = try await Self.runFunctions(["installed_sand"], setup: Self.sandLinkHost + "\n\(host)\nuser_file_sha() { print -r -- \"sha of $2\"; }", call: "installed_sand")
            #expect(run.status == 0 && run.output == "sha of \(run.folder.path)/\(started)\n", "\(host): \(run.output)")
        }
        let denied = try await Self.runFunctions(["installed_sand"], setup: Self.sandLinkHost + """

            print -r -- '#!/bin/sh' >$bin_dir/sand && chmod 755 $bin_dir/sand
            as_user() { [[ $1 != test ]] || return 1; "$@"; }
            user_file_sha() { print -r -- "sha of $2"; }
            """, call: "installed_sand")
        #expect(denied.status == 0 && denied.output == "sha of \(denied.folder.path)/homebrew/bin/sand\n", "\(denied.output)")
        #expect(try Script("sand-host-bootstrap.sh").body(of: "runner_state").contains("  print -r -- \"sand $(installed_sand)\""))
        #expect(try Script("sand-host-bootstrap.sh").body(of: "running_state").contains("      sand) lines+=(\"sand $sand_sha\") ;;"))
    }

    // A record written by an older script has the program's path before its SHA-256, and the same SHA-256 is no change.
    @Test func aRecordFromAnOlderScriptComparesBySandsSHA256Alone() async throws {
        for (now, changed) in [("sand abc", ""), ("sand def", "sand"), ("sand none", "sand")] {
            let run = try await Self.runFunctions(["changed_parts"], setup: ":", call: "changed_parts $'plist p\\nsand /opt/homebrew/opt/sand/bin/sand abc' $'plist p\\n\(now)'")
            #expect(run.status == 0 && run.output == "\(changed)\n", "\(now): \(run.output)")
        }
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
        let run = try await Self.runFunctions(["phase_configure", "job_config"], setup: """
            key_source=key config_source=config
            read_store() { :; }
            place_file() { print -r -- "place_file $*" >>$dir/calls; }
            as_user() { print -r -- "as_user $*" >>$dir/calls; }
            """, call: "phase_configure")
        let calls = try String(contentsOf: run.folder.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").map(String.init)

        #expect(run.status == 0, "\(run.output)")
        #expect(calls.filter { $0.hasPrefix("as_user") && !$0.hasPrefix("as_user zsh -f -c") } == ["as_user sand validate --config \(run.folder.path)/.config/sand/config.yml"], "\(calls)")
        #expect(!calls.contains { $0.contains("prepare") || $0.contains("sand-launch") || $0.contains("--dry-run") || $0.contains("tart") }, "\(calls)")
        #expect(run.output.hasSuffix("note: configure done\n"), "\(run.output)")
    }

    // job_config names the file that sand finds from the home, where the job runs, and on a new host the config folder's,
    // which configure writes.
    @Test(arguments: [
        [String](), ["sand.yml"], [".config/sand/config.yml"], ["sand.yml", ".config/sand/config.yml"], ["sand.yml/", ".config/sand/config.yml"],
    ])
    func jobConfigNamesTheFileSandFindsFromTheHome(_ files: [String]) async throws {
        let setup = (["mkdir -p $dir/.config/sand"] + files.map { $0.hasSuffix("/") ? "mkdir -p $dir/\($0)" : ": >$dir/\($0)" }).joined(separator: "\n")

        let run = try await Self.runFunctions(["job_config"], setup: setup, call: "job_config")

        let home = run.folder.path
        let found: String
        switch ConfigLocation.lookup(nil, in: ConfigLookup(currentDirectory: home, accountHome: home, environment: ["HOME": home])) {
        case .found(let path, _):
            found = path
        case .given, .notFound:
            found = "\(home)/.config/sand/config.yml"
        }
        #expect(run.status == 0 && run.output == "\(found)\n", "\(files): \(run.output)")
    }

    // configure, start and verify take the config that the job runs: ~/sand.yml while it is there, as on a host set up
    // before, and otherwise ~/.config/sand/config.yml, which configure writes on a new host.
    @Test(arguments: [
        ("neither", [String](), ".config/sand/config.yml"),
        ("only config.yml", [".config/sand/config.yml"], ".config/sand/config.yml"),
        ("only sand.yml", ["sand.yml"], "sand.yml"),
        ("both", ["sand.yml", ".config/sand/config.yml"], "sand.yml"),
    ])
    func configureStartAndVerifyTakeTheConfigTheJobRuns(_ name: String, files: [String], expected: String) async throws {
        let setup = (["mkdir -p $dir/.config/sand", "runner_plist=$dir/none.plist"] + files.map { ": >$dir/\($0)" }).joined(separator: "\n")

        let configure = try await Self.runFunctions(["job_config", "phase_configure"], setup: setup + """

            key_source= config_source=config
            read_store() { :; }
            place_file() { print -r -- "place_file $*"; }
            as_user() { [[ $1 == zsh ]] || print -r -- "as_user $*"; }
            """, call: "phase_configure")
        let written = "\(configure.folder.path)/\(expected)"
        #expect(configure.status == 0, "\(name): \(configure.output)")
        #expect(configure.output.contains("place_file \(configure.folder.path)/work/sand.yml \(written) 600\n"), "\(name): \(configure.output)")
        #expect(configure.output.contains("as_user sand validate --config \(written)\n"), "\(name): \(configure.output)")

        let start = try await Self.runFunctions(["job_config", "phase_start"], setup: setup, call: "phase_start")
        let started = "\(start.folder.path)/\(expected)"
        #expect(start.status == 1, "\(name): \(start.output)")
        #expect(start.output == (files.isEmpty
            ? "die: \(started) does not exist; run the configure phase first\n"
            : "die: \(start.folder.path)/none.plist does not exist; run the install phase first\n"), "\(name): \(start.output)")

        let verify = try await Self.runFunctions(["job_config", "require_match", "phase_verify"], setup: setup + """

            config_sets() { return 1; }
            as_user() { print -r -- "as_user $*"; exit 0; }
            """, call: "phase_verify")
        #expect(verify.status == 0 && verify.output == "note: sand doctor\nas_user sand doctor --config \(verify.folder.path)/\(expected)\n", "\(name): \(verify.output)")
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

    // As sand logs it when the wrapper starts Homebrew's sand, under a folder that does not exist, so no run reads a real one.
    static let program = "/nonexistent/homebrew/bin/sand -> /nonexistent/homebrew/Cellar/sand/1.0.0/bin/sand"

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
        let functions = Self.runningStateFunctions
        let first = ConfigSnapshot(path: "", data: Data("first".utf8)).sha256
        let second = ConfigSnapshot(path: "", data: Data("second".utf8)).sha256

        let running = try await Self.runFunctions(functions, setup: setup, call: "running_sand")
        #expect(running.status == 0 && running.output == "\(second) /nonexistent/homebrew/Cellar/sand/1.0.0/bin/sand\n", "\(running.output)")

        let state = try await Self.runFunctions(functions, setup: setup, call: "running_state $'sand recorded\\nsand.yml \(first)'")
        #expect(state.status == 0, "\(state.output)")
        #expect(state.output == "sand none\nsand.yml \(second)\ngithub-app.pem pem-sha\n", "\(state.output)")
    }

    static let runningStateFunctions = [
        "job_pid", "process_started", "utc_time", "job_started_at", "sand_log", "running_sand", "loaded_since", "run_started_since",
        "changed_before", "user_file_sha", "running_state",
    ]

    // A file that sand logged as its program tells what runs only when it is older than the sand's last start, as one
    // that a reinstall put at the same path is not. A newer file is a sand that the running one does not run yet, and its
    // SHA-256 is unknown. The run user owns that file, so it is read as the run user, which sudo here leaves the user
    // that runs the tests.
    @Test(arguments: [true, false])
    func theRunningSandsSHA256IsTheFileAtItsPathOnlyWhenThatFileIsOlderThanItsStart(_ olderThanTheStart: Bool) async throws {
        let start = olderThanTheStart ? "$(command date -u -v+1d +%Y-%m-%dT%H:%M:%S).000Z" : "2026-02-01T00:00:00.000Z"
        let line = Run.runningConfigLine(ConfigSnapshot(path: "/Users/ec2-user/sand.yml", data: Data("first".utf8)), program: "$dir/homebrew/bin/sand -> $dir/sand")
        let setup = """
            log_file=$dir/Library/Logs/sand.log
            mkdir -p $dir/Library/Logs
            print -r -- installed >$dir/sand
            sudo() { shift 3; "$@"; }
            logline \(start) '[info] sand === sand run start ==='
            logline \(start) "[info] sand \(line)"
            """
        let sha = try await Self.run("/bin/zsh", ["-c", "print -r -- installed | shasum -a 256 | cut -c1-64"])
        let first = ConfigSnapshot(path: "", data: Data("first".utf8)).sha256

        let state = try await Self.runFunctions(Self.runningStateFunctions, setup: setup, call: "running_state $'sand recorded\\nsand.yml \(first)'")

        let expected = olderThanTheStart ? sha.output.trimmingCharacters(in: .whitespacesAndNewlines) : "none"
        #expect(state.status == 0, "\(state.output)")
        #expect(state.output == "sand \(expected)\nsand.yml \(first)\n", "\(state.output)")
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
            "config_sets \"$run_user\" \"$(job_config)\" \"$1\"",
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
            "config=$(job_config \"$home\")",
            "if config_sets \"$user\" \"$config\" privateKeyPath; then",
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
        for guide in ["headless-mac.md", "unattended-install.md", "signed-in-mac.md"] {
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
        let guide = try Self.guide("unattended-install.md")
        let rules = try String(contentsOf: Self.directory.appendingPathComponent("sand-guest-imds.pf"), encoding: .utf8)
        let plist = try String(contentsOf: Self.directory.appendingPathComponent("dev.sand.pf-guest-imds.plist"), encoding: .utf8)

        #expect(guide.contains("```text\n\(rules)```\n"))
        #expect(guide.contains("```xml\n\(plist)```\n"))
    }

    @Test func theEC2GuidesChecksumCommandListsEveryFileThatUserDataChecks() throws {
        let sums = try String(contentsOf: Self.directory.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let listed = Set(sums.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) })
        let block = try #require(Self.codeBlocks(try Self.guide("unattended-install.md")).first { $0.contains("> SHA256SUMS") })
        let command = try #require(block.replacingOccurrences(of: "\\\n", with: " ").components(separatedBy: "\n").first { $0.contains("> SHA256SUMS") })
        let words = command.split(separator: " ").map(String.init)
        let named = words.dropFirst(3).dropLast(2)

        #expect(words.prefix(3) == ["shasum", "-a", "256"] && words.suffix(2) == [">", "SHA256SUMS"], "\(command)")
        #expect(named.count == listed.count && Set(named) == listed, "\(command)")
    }

    // A pasted block runs every line even after one fails, so a failed check must leave the script unrunnable.
    @Test func theEC2GuideMakesTheBootstrapRunnableOnlyAfterItsFilesPassTheirChecksums() throws {
        let blocks = Self.codeBlocks(try Self.guide("unattended-install.md"))
        let download = try #require(blocks.first { $0.contains("shasum -a 256 -c SHA256SUMS") })

        #expect(download.contains("\nFILES_SHA256=<"))
        #expect(download.contains("\necho \"$FILES_SHA256  SHA256SUMS\" | shasum -a 256 -c - && shasum -a 256 -c SHA256SUMS && chmod 755 sand-host-bootstrap.sh\n"))
    }

    static func readme() throws -> String {
        try String(contentsOf: directory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("README.md"), encoding: .utf8)
    }

    // A route of the README's Setup guides, up to the next route.
    static func readmeRoute(_ heading: String) throws -> String {
        let setup = try #require(try readme().components(separatedBy: "\n## Setup guides\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        return try #require(setup.components(separatedBy: "\n### \(heading)\n").dropFirst().first?.components(separatedBy: "\n### ").first, "no \(heading)")
    }

    static func commands(_ text: String) -> [String] {
        codeBlocks(text).filter { $0.hasPrefix("sh\n") }.flatMap { $0.components(separatedBy: "\n").dropFirst().filter { !$0.isEmpty } }
    }

    // The key and the config go straight into the run user's home: the key moves out of the admin's home in one line
    // that deletes the admin's copy only once the run user has it, and the config is written and checked as the run
    // user, in the folder that only the run user can read. Nothing is downloaded with a checksum to type.
    @Test func theREADMEPutsTheKeyAndConfigStraightIntoTheRunUsersHome() throws {
        let route = try Self.readmeRoute("A user of its own")
        let lines = Self.commands(route)

        #expect(!lines.contains { $0.contains("shasum") })
        #expect(!Self.codeBlocks(try Self.guide("headless-mac.md")).contains { $0.contains("shasum -a 256 -c") })
        #expect(lines == [
            "sudo sysadminctl -addUser sand -password -",
            "sudo createhomedir -c -u sand",
            "sudo -u sand mkdir -p /Users/sand/.config/sand /Users/sand/Library/Logs",
            "sudo chmod 700 /Users/sand/.config/sand",
            "sudo install -m 400 -o sand ~/github-app.pem /Users/sand/.config/sand/ && rm -f ~/github-app.pem",
            "sudo -u sand -H sand validate --config /Users/sand/.config/sand/config.yml",
        ], "\(lines)")
        #expect(route.contains("Go on only when the first line that `sand validate` prints starts with `Config is valid`, and no line starts with `- [error]`."))
        #expect(route.contains("put in your own `clientId` and `organizations`, leave out `serverUrl` for github.com, and create the group that `runnerGroup` names first, under the organization's **Settings** > **Actions** > **Runner groups**, or leave out `runnerGroup`."))
        #expect(route.contains("[Replacing a self-hosted runner](docs/headless-mac.md#replacing-a-self-hosted-runner)"))
        #expect(try #require(route.range(of: "Replacing a self-hosted runner")).lowerBound < (try #require(route.range(of: "```sh\n"))).lowerBound)
    }

    // The job's file is checked before it is installed, installed as root's, and checked once it has started.
    @Test func theREADMEChecksTheJobsFileBeforeItInstallsItAndTheJobOnceItStarted() throws {
        let lines = Self.commands(try Self.readmeRoute("Start at boot"))

        #expect(Self.inOrder(lines, [
            "curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/ec2-mac/sand-launch.sh",
            "curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/ec2-mac/dev.sand.runner.plist",
            "sudo install -m 755 -o root -g wheel ~/sand-launch.sh /usr/local/libexec/sand/",
            "grep -c @USER@ ~/dev.sand.runner.plist",
            "plutil -extract UserName raw ~/dev.sand.runner.plist",
            "plutil -lint ~/dev.sand.runner.plist",
            "sudo install -m 644 -o root -g wheel ~/dev.sand.runner.plist /Library/LaunchDaemons/",
            "sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist",
            "sudo launchctl print system/dev.sand.runner | grep -E 'state =|last exit code'",
            "sudo grep 'running config' /Users/sand/Library/Logs/sand.log",
            "sudo -u sand -H sand doctor --config /Users/sand/.config/sand/config.yml",
            "rm ~/sand-launch.sh ~/dev.sand.runner.plist",
        ]), "\(lines)")
    }

    // How a reader edits a file is theirs, so the routes and the headless page say which file to edit, as whom and what
    // goes in it, and name no editor. A keychain that the launch script did not make cannot be fixed in place, so the way
    // out takes the job out and starts over with a new name. A Mac nobody sits at has to stay awake, which the route
    // says without sending the reader to another page.
    @Test func theREADMEsBootRouteSaysHowToFillTheJobRecoverAndStayAwake() throws {
        let route = try Self.readmeRoute("Start at boot")
        let user = try Self.readmeRoute("A user of its own")
        let keychain = try #require(route.components(separatedBy: "\n").first { $0.contains("while unlocking the login keychain") })

        #expect(route.contains("Edit the job's file, `~/dev.sand.runner.plist`, as yourself, and put the run user's name, `sand`, in place of every `@USER@`, the one in its first comment too. Then check it."))
        #expect(user.contains("As the run user, write the config to `/Users/sand/.config/sand/config.yml`: put `sudo -u sand -H` in front of your editor's command. Put in the Quick start's config,"))
        for text in [route, user, try Self.guide("headless-mac.md")] {
            #expect(text.firstMatch(of: #/\b(nano|vi|vim|emacs) /#) == nil)
        }
        #expect(!route.contains("Control-"))
        #expect(Self.inOrder([keychain], ["`sudo launchctl bootout system/dev.sand.runner`", "[A user of its own](#a-user-of-its-own) and Start at boot again with another name"]), "\(keychain)")
        #expect(route.contains("`sudo pmset -a sleep 0 autorestart 1` keeps it awake and starts it again when power comes back"))
    }

    // Setup guides follows the Quick start, which still ends with its two commands, and holds the ways to run sand in
    // the order a reader takes them: the user before the job that runs as it, then the other two routes.
    @Test func theREADMEsRoutesComeInTheOrderAReaderTakesThem() throws {
        let readme = try Self.readme()
        let quickStart = try #require(readme.range(of: "\n## Quick start\n"))
        let setup = try #require(readme.range(of: "\n## Setup guides\n"))
        let usage = try #require(readme.range(of: "\n## Usage\n"))
        let section = String(readme[setup.upperBound..<usage.lowerBound])

        #expect(quickStart.upperBound < setup.lowerBound)
        #expect(section.components(separatedBy: "\n").filter { $0.hasPrefix("#") } == [
            "### A user of its own", "### Start at boot", "### Start when you sign in", "### Unattended install",
        ])
        #expect(section.components(separatedBy: "\n").filter { $0.hasPrefix("- [") }.map { String($0.prefix { $0 != ":" }) } == [
            "- [A user of its own](#a-user-of-its-own), then [Start at boot](#start-at-boot)",
            "- [Start when you sign in](#start-when-you-sign-in)", "- [Unattended install](#unattended-install)",
        ])
        #expect(section.components(separatedBy: "\n").filter { $0.hasPrefix("- [") }.map { $0.components(separatedBy: "](docs/").dropFirst().first.map { String($0.prefix { $0 != ")" }) } } == [
            "headless-mac.md", "signed-in-mac.md", "unattended-install.md",
        ])
    }

    // A reader types these commands by hand, so each is one short command, nothing depends on a variable that a new
    // shell would have lost, also in the commands the prose gives, and the two files come from main without a clone.
    @Test func theREADMEsBootRouteHasNoShellVariableAndNoClone() throws {
        let readme = try Self.readme()
        let routes = try ["A user of its own", "Start at boot"].map { try Self.readmeRoute($0) }
        let lines = routes.flatMap(Self.commands)
        let spans = routes.flatMap { route in
            route.components(separatedBy: "```").enumerated().filter { $0.offset % 2 == 0 }.flatMap { $0.element.matches(of: /`([^`\n]+)`/).map { String($0.1) } }
        }

        #expect(lines.count > 10)
        #expect(spans.contains("sudo pmset -a sleep 0 autorestart 1"), "\(spans)")
        for line in lines + spans {
            #expect(!line.contains("$") && !line.contains("<<") && line.firstMatch(of: /^[A-Za-z_][A-Za-z0-9_]*=/) == nil, "\(line)")
        }
        for line in lines {
            #expect(line.count <= 100, "\(line)")
        }
        #expect(!readme.contains("git clone"))
    }

    @Test func theREADMEsBootRouteDownloadsOnlyHostFilesThatExist() throws {
        let lines = Self.commands(try Self.readmeRoute("Start at boot"))
        let named = lines.flatMap { $0.matches(of: #/docs/ec2-mac/([^\s/]+)/#).map { String($0.1) } }

        #expect(named.sorted() == ["dev.sand.runner.plist", "sand-launch.sh"], "\(named)")
        for name in named {
            #expect(FileManager.default.fileExists(atPath: Self.directory.appendingPathComponent(name).path), "\(name)")
        }
        #expect(lines.filter { $0.contains("docs/ec2-mac/") }.allSatisfy { $0.hasPrefix("curl -fO https://raw.githubusercontent.com/sebdroid/sand/main/docs/ec2-mac/") })
    }

    // The headless page's checks are the README's, word for word, so a reader who checks the host later types the same
    // and reads the same healthy output.
    @Test func theREADMEsChecksAreTheHeadlessGuidesChecks() throws {
        let route = try Self.readmeRoute("Start at boot")
        let readme = Self.commands(route).filter {
            $0.contains("launchctl print") || $0.contains("sand-launchd.log") || $0.contains("running config") || $0.contains("sand doctor")
        }
        let checking = try #require(try Self.guide("headless-mac.md").components(separatedBy: "\n## Checking the host\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        let healthy = "A healthy job shows `state = running` and `last exit code = (never exited)`, its `sand-launchd.log` is empty or repeats no line, and `sand.log` names the config that sand runs."

        #expect(readme.count == 4, "\(readme)")
        #expect(readme == Self.commands(checking), "\(Self.commands(checking))")
        #expect(route.contains(healthy) && checking.contains(healthy))
    }

    // The fetch by hand reads the store as fetch_parameter and fetch_secret do, fills @RUNNER_PREFIX@ as
    // fill_runner_prefix does, and gives the files the modes phase_configure gives them, all before sand validate.
    @Test func theEC2GuideFetchesFromAStoreAsTheConfigurePhaseDoes() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let page = try Self.guide("unattended-install.md")
        let guide = try #require(page.components(separatedBy: "\n### Fetching the config and key by hand\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        #expect(Self.codeBlocks(guide).first?.contains("\nSAND_GROUP=$(id -gn \"$SAND_USER\")\n") == true)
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
            "sudo install -m 600 -o \"$SAND_USER\" -g \"$SAND_GROUP\" sand.yml \"$CONFIG\" &&",
            "sudo install -m 400 -o \"$SAND_USER\" -g \"$SAND_GROUP\" github-app.pem \"$SAND_HOME/.config/sand/github-app.pem\" &&",
            "sand validate --config \"$CONFIG\"",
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
        let guide = try Self.guide("unattended-install.md")
        let section = try #require(guide.components(separatedBy: "\n## What the scripts do, step by step\n").dropFirst().first?.components(separatedBy: "\n## ").first)
        return section.components(separatedBy: "\n").filter { $0.hasPrefix("| ") }.dropFirst(2).map { $0 }
    }

    // A reader who takes only some of the setup script finds each of its steps as a section to do by hand. Every
    // function a phase calls is named in the table, except the ones that only log, compare recorded state or wrap a
    // command, so a step added to a phase fails here until the table has a row for it.
    @Test func theUnattendedPageMapsEveryStepOfTheSetupScriptsToASectionByHand() throws {
        let bootstrap = try Script("sand-host-bootstrap.sh")
        let rows = try Self.firstBootTable()
        let named = Set(rows.flatMap { row in row.components(separatedBy: " | ")[0].matches(of: /`([^`]+)`/).map { String($0.1) } })
        let functions = bootstrap.lines.compactMap { $0.firstMatch(of: /^([a-z_]+)\(\) \{$/).map { String($0.1) } }
        let bookkeeping: Set<String> = [
            "note", "die", "require_match", "as_user", "job_loaded", "loaded_state", "record_loaded", "runner_state", "pf_state",
            "running_state", "changed_parts", "drop_parts", "restart_only", "restart_refusal", "require_watching",
            "runner_watches_config", "config_note", "user_file_sha", "config_sets", "job_config", "running_sand", "has_warm_runner", "longest_poll",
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

        #expect(called.contains("install_with_brew") && called.contains("retire_old_install") && called.contains("fill_runner_prefix") && called.contains("wait_for_polls") && called.contains("send_drain_request"), "\(called)")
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

    // The README's route names each numbered step of the unattended page in its order, in one sentence that links the
    // section with its commands, so a step added to the page fails here until the route names it. The commands take
    // values from the reader's own AWS account, so they stay on the page.
    @Test func theREADMEsUnattendedStepsLinkEveryStepOfItsPage() throws {
        let route = try Self.readmeRoute("Unattended install")
        let page = try Self.guide("unattended-install.md")
        let prose = page.components(separatedBy: "```").enumerated().filter { $0.offset % 2 == 0 }.map(\.element).joined(separator: "\n")
        func anchor(_ title: String) -> String {
            title.lowercased().compactMap { $0 == " " ? "-" : ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? String($0) : nil }.joined()
        }
        let anchors = Set(prose.components(separatedBy: "\n").filter { $0.hasPrefix("#") }.map { anchor(String($0.drop { $0 == "#" }.dropFirst())) })
        let titles = prose.components(separatedBy: "\n").filter { $0.range(of: "^## [0-9]+\\. ", options: .regularExpression) != nil }.map { String($0.dropFirst(3)) }
        let steps = route.components(separatedBy: "\n").filter { $0.range(of: "^[0-9]+\\. ", options: .regularExpression) != nil }
        let links = steps.flatMap { $0.components(separatedBy: "](docs/unattended-install.md#").dropFirst().map { String($0.prefix { $0 != ")" }) } }

        #expect(titles.count == 5, "\(titles)")
        #expect(steps.count == titles.count, "\(steps)")
        for (index, (step, title)) in zip(steps, titles).enumerated() {
            let name = String(title.drop { $0 != " " }.dropFirst())
            #expect(step.hasPrefix("\(index + 1). "), "\(step)")
            #expect(step.contains("[\(name)](docs/unattended-install.md#\(anchor(title)))"), "\(step)")
            #expect(step.hasSuffix(".") && !step.drop { $0 != " " }.dropLast().contains(". "), "\(step)")
        }
        #expect(links.count >= steps.count && links.allSatisfy { anchors.contains($0) }, "\(links)")
        #expect(Self.codeBlocks(route).isEmpty)
        #expect(route.contains("sand runs as `ec2-user`, so never sign in to that user's desktop, at the screen or through Screen Sharing, for the keychain reason under [A user of its own](#a-user-of-its-own)."))
    }

    // The headless page no longer holds the setup scripts' table, and sends a reader who takes some steps by hand to it.
    @Test func theHeadlessGuideSendsTheReaderToTheScriptsTable() throws {
        let headless = try Self.guide("headless-mac.md")
        let nobody = try #require(headless.components(separatedBy: "\n## When nobody signs in\n").dropFirst().first?.components(separatedBy: "\n## ").first)

        #expect(!headless.contains("| Script step |"))
        #expect(nobody.contains("is under [What the scripts do, step by step](unattended-install.md#what-the-scripts-do-step-by-step)."))
        #expect(try Self.firstBootTable().count > 30)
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
        #expect(wrapper.contains("exec \"$sand\" run $watch "))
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

    // The reader puts one name in place of every placeholder, the one in the first comment too, which then still says
    // what to do when the run user changes. No comment holds /Users/@USER@, which the setup script replaces with the
    // home first, or "--", and no comment sits between a key and its value, which other checks read from the next line.
    @Test func theJobTemplateNamesOnlyTheRunUser() throws {
        let template = try String(contentsOf: Self.directory.appendingPathComponent("dev.sand.runner.plist"), encoding: .utf8)
        let lines = template.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let comments = template.matches(of: /<!--(.*?)-->/.dotMatchesNewlines()).map { String($0.1) }
        let values = template.replacing(/<!--.*?-->/.dotMatchesNewlines(), with: "").components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let imds = try #require(lines.firstIndex(of: "<key>SAND_REQUIRE_GUEST_IMDS_BLOCK</key>"))

        #expect(template.matches(of: /@[A-Z_]+@/).allSatisfy { $0.0 == "@USER@" })
        #expect(values.filter { $0.contains("@USER@") }.count == 6)
        for index in values.indices where values[index].contains("@USER@") {
            let userName = values[index] == "<string>@USER@</string>" && values[index - 1] == "<key>UserName</key>"
            #expect(userName || values[index].hasPrefix("<string>/Users/@USER@"), "\(values[index])")
        }
        #expect(comments.first?.contains("Replace @USER@ with the short name of the user that runs sand, everywhere in this file.") == true, "\(comments)")
        #expect(comments.first?.contains(where: \.isNumber) == false, "\(comments)")
        #expect(comments.allSatisfy { !$0.contains("/Users/@USER@") && !$0.contains("--") }, "\(comments)")
        #expect(lines.indices.dropLast().allSatisfy { !lines[$0].hasPrefix("<key>") || !lines[$0 + 1].hasPrefix("<!--") })
        #expect(lines[imds + 1] == "<string>0</string>")
    }

    // A home outside /Users gets the whole home, and --block-imds sets the one value that the template leaves at 0.
    @Test(arguments: ["/Users/runner", "/Volumes/Data/home/runner"], [0, 1])
    func theSetupScriptRendersTheTemplateForAnyHome(_ home: String, _ blockIMDS: Int) async throws {
        let run = try await Self.runFunctions(["render", "render_runner_plist"], setup: """
            files_dir='\(Self.directory.path)' run_user=runner run_home=\(home) block_imds=\(blockIMDS)
            """, call: "render_runner_plist >$dir/runner.plist && plutil -lint $dir/runner.plist >/dev/null")
        #expect(run.status == 0, "\(run.output)")

        let data = try Data(contentsOf: run.folder.appendingPathComponent("runner.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])
        #expect(String(decoding: data, as: UTF8.self).range(of: "@[A-Z_]+@", options: .regularExpression) == nil)
        #expect(plist["UserName"] as? String == "runner")
        #expect(plist["WorkingDirectory"] as? String == home)
        #expect(environment["HOME"] == home)
        #expect(environment["SAND_LOG_FILE"] == "\(home)/Library/Logs/sand.log")
        #expect(environment["SAND_REQUIRE_GUEST_IMDS_BLOCK"] == "\(blockIMDS)")
        #expect(plist["StandardOutPath"] as? String == "\(home)/Library/Logs/sand-launchd.log")
        #expect(plist["StandardErrorPath"] as? String == "\(home)/Library/Logs/sand-launchd.log")
    }

    // The headless guide's one-line sed fills the downloaded copy in as the setup script does, also for a home outside
    // /Users.
    @Test func theHeadlessGuidesSedFillsTheTemplateForAnyHome() async throws {
        let guide = try Self.guide("headless-mac.md")
        let line = try #require(guide.firstMatch(of: #/`(sed -i '' [^`]* ~/dev\.sand\.runner\.plist)`/#)).1
        let folder = try TemporaryFolders.make("guide-sed")
        try FileManager.default.copyItem(at: Self.directory.appendingPathComponent("dev.sand.runner.plist"), to: folder.appendingPathComponent("filled.plist"))
        let home = "/Volumes/Data/home/runner"

        let run = try await Self.run("/bin/zsh", ["-fc", line.replacingOccurrences(of: "~/dev.sand.runner.plist", with: "filled.plist")], in: folder,
                                     environment: ["PATH": "/usr/bin:/bin", "SAND_USER": "runner", "SAND_HOME": home])

        #expect(run.status == 0, "\(run.output)")
        let data = try Data(contentsOf: folder.appendingPathComponent("filled.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])
        #expect(!String(decoding: data, as: UTF8.self).contains("@USER@"))
        #expect(plist["UserName"] as? String == "runner")
        #expect(plist["WorkingDirectory"] as? String == home)
        #expect(environment["HOME"] == home)
        #expect(environment["SAND_LOG_FILE"] == "\(home)/Library/Logs/sand.log")
        #expect(plist["StandardOutPath"] as? String == "\(home)/Library/Logs/sand-launchd.log")
    }

    // The plist's line holds its values, so neither a comment nor plutil writing the same values otherwise is a change,
    // and a record that an older script made of the installed file's bytes still matches that file.
    @Test func thePlistCountsAsChangedOnlyWhenItsValuesChange() async throws {
        let run = try await Self.runFunctions(["render", "render_runner_plist", "file_sha", "plist_sha", "loaded_state"], setup: """
            files_dir='\(Self.directory.path)' run_user=runner run_home=/Users/runner block_imds=0 state_dir=$dir runner_plist=$dir/installed.plist
            boot_session() { print -r -- this-boot; }
            render_runner_plist >$runner_plist
            plutil -convert xml1 -o $dir/converted.plist $runner_plist
            record() { print -r -- "boot this-boot"$'\\n'"plist $1"$'\\n'"sand abc" >$state_dir/loaded-$runner_label; }
            """, call: """
            [[ $(file_sha $runner_plist) != $(file_sha $dir/converted.plist) ]] || print -r -- 'same bytes'
            [[ $(plist_sha $runner_plist) == $(plist_sha $dir/converted.plist) ]] || print -r -- 'other values'
            record $(file_sha $runner_plist)
            [[ $(loaded_state $runner_label) == "plist $(plist_sha $runner_plist)"$'\\n'"sand abc" ]] || print -r -- 'older record not matched'
            record other
            [[ $(loaded_state $runner_label) == "plist other"$'\\n'"sand abc" ]] || print -r -- 'another file matched'
            print -r -- done
            """)

        #expect(run.status == 0 && run.output == "done\n", "\(run.output)")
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

        #expect(Self.inOrder(bootstrap.body(of: "runner_drains_to_stop"), [
            "line=$(running_sand) || return 1", "program=${line#* }", "[[ -e $program ]] || program=$brew_sand", "as_user \"$program\" run --help", "*SIGUSR1*",
        ]))
        #expect(check.filter { $0.contains("SIGUSR1 would end it at once, as a kill does") }.count == 3)
    }

    // sand logs the keg it runs from, which a brew upgrade by hand can remove while it runs, and then Homebrew's sand
    // answers. While the keg is there, it answers, whatever Homebrew's sand would say.
    @Test func theDrainCheckAsksHomebrewsSandOnceTheKegThatRunsIsGone() async throws {
        let knows = "print -rl -- '#!/bin/sh' 'echo SIGUSR1'"
        let old = "print -rl -- '#!/bin/sh' 'echo usage'"
        for (keg, expected) in [(nil, 0), (old, 1), (knows, 0)] as [(String?, Int32)] {
            let run = try await Self.runFunctions(["runner_drains_to_stop"], setup: """
                brew_sand=$dir/homebrew/bin/sand
                mkdir -p $dir/homebrew/bin $dir/keg
                \(knows) >$brew_sand && chmod 755 $brew_sand
                \(keg.map { "\($0) >$dir/keg/sand && chmod 755 $dir/keg/sand" } ?? ":")
                running_sand() { print -r -- "sha $dir/keg/sand"; }
                """, call: "runner_drains_to_stop")
            #expect(run.status == expected, "\(keg ?? "gone"): \(run.output)")
        }
    }

    // start restarts a sand only when a file it runs from changed, so an old sand on a host where nothing changed has to
    // be replaced before --reload or --restart does anything, and only a new sand can drain.
    @Test func theRefusalOfAnOldSandNamesOnlyCommandsThatReplaceIt() throws {
        let check = try Script("sand-host-bootstrap.sh").body(of: "require_drain_stop")

        #expect(Self.inOrder(check, [
            "runner_drains_to_stop && return 0",
            "if runner_watches_config; then",
            "install a newer sand with --phase install --upgrade, apply it with --phase start --reload, which waits for its running jobs, or with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again\"",
            "fi",
            "install a newer sand with --phase install --upgrade, apply it with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again\"",
        ]))
        #expect(!check.contains { $0.contains("stop it now") })
    }

    // On a host that still has the Tart from before Homebrew, install refuses while the job is loaded, so the refusal of
    // an old sand cannot send it there; the job goes out by hand once no job runs.
    @Test func theRefusalOfAnOldSandOnTheLayoutFromBeforeHomebrewTakesTheJobOutByHand() async throws {
        let wrapper = try #require(try Script("sand-host-bootstrap.sh").lines.first { $0.hasPrefix("readonly old_tart_wrapper=") }).dropFirst("readonly ".count)
        for (host, expected) in [
            ("print -r -- 2.42.0 >$dir/state/tart-version", "die: the running sand is too old to drain to a stop: SIGUSR1 would end it at once, as a kill does, and launchd would start it again; this host still has the Tart from before Homebrew, which install replaces only while the job is out, so once no job runs, take it out with launchctl bootout system/dev.sand.runner, then run --phase install and --phase start\n"),
            (":", "die: the running sand is too old to drain to a stop: SIGUSR1 would end it at once, as a kill does, and launchd would start it again; install a newer sand with --phase install --upgrade, apply it with --phase start --restart, which stops its VMs and any job in them, and then run --phase stop again\n"),
        ] {
            let run = try await Self.runFunctions(["is_old_tart_wrapper", "has_old_tart", "require_drain_stop"], setup: """
                state_dir=$dir/state bin_dir=$dir/bin \(wrapper)
                mkdir -p $dir/state $dir/bin
                \(host)
                runner_drains_to_stop() { return 1; }
                runner_watches_config() { return 1; }
                """, call: "require_drain_stop")
            #expect(run.status == 1 && run.output == expected, "\(host): \(run.output)")
        }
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
        let note = try await Self.runFunctions(["config_note", "job_config"], stubs: stubs, call: "config_note")

        #expect(note.status == 0)
        #expect(note.output == "the config changed; sand applies it by itself, at once if it serves the same and otherwise once its running jobs finish\n")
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

        let row = try #require(try Self.guide("unattended-install.md").components(separatedBy: "\n").first { $0.hasPrefix("| `stop`: `stop_unloaded` |") })
        #expect(row.contains("With the job not loaded, or loaded with no process and no request, which it takes out first,"))
        #expect(try Self.guide("unattended-install.md").contains("A stop that finds the job loaded with no process and no request has no sand to drain, so it takes the job out and fails when a VM still runs."))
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
        #expect(try Self.guide("unattended-install.md").contains("With the request there, it waits instead for the sand that launchd starts again, which drains at once, to finish the drain."))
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
        let functions = [phase, "refuse_vms_after_drain", "job_config"]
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
        let blocks = Self.codeBlocks(try Self.guide("unattended-install.md"))
        let install = try #require(blocks.first { $0.contains("pfctl -n -a ") }).components(separatedBy: "\n")
        let runner = try #require(blocks.first { $0.contains("plutil -replace ") }).components(separatedBy: "\n")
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
            "sudo plutil -replace EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK -string 1 /Library/LaunchDaemons/dev.sand.runner.plist",
            "sudo launchctl bootout system/dev.sand.runner",
            "while sudo launchctl print system/dev.sand.runner >/dev/null 2>&1; do sleep 2; done",
            "sudo launchctl bootstrap system /Library/LaunchDaemons/dev.sand.runner.plist",
        ]), "\(runner)")
        #expect(Self.inOrder(bootstrap.body(of: "render_runner_plist"), ["if (( block_imds )); then", "plutil -replace EnvironmentVariables.SAND_REQUIRE_GUEST_IMDS_BLOCK -string 1 -o - -"]))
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
        "REPO", "FILES_REF", "FILES_SHA256", "TAP", "SAND_VERSION", "REGION", "RUNNER_PREFIX",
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
        [("FILES_REF", filesRef), ("FILES_SHA256", filesSHA256), ("REGION", "xx-example-1"), ("RUNNER_PREFIX", "ec2-example")]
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
            ["--phase", "all", "--files-dir", folder.appendingPathComponent("files").path, "--tap", "sebdroid/tap",
             "--region", "xx-example-1", "--runner-prefix", "ec2-example"]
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
                              ("REGION", "yy-edited-1"), ("RUNNER_PREFIX", "edited")] {
            try edited.fill(name, value)
        }
        try edited.change("TAP=${TAP-sebdroid/tap}", to: "TAP=${TAP-edited/tap}")
        try edited.change("#SAND_VERSION=${SAND_VERSION-1.2.3}", to: "SAND_VERSION=${SAND_VERSION-9.9.9}")
        try edited.change("#SOFTNET=${SOFTNET-1}", to: "SOFTNET=${SOFTNET-1}")
        let assignments = ["REPO=example-org/sand-fork", "TAP=example-org/tap", "SAND_VERSION="] + Self.requiredAssignments(stubs.filesSHA256)
            + ["SECRETS_PREFIX=team/sand", "KEY_COMMAND=1", "SOFTNET=", "BLOCK_IMDS=0"]
        let run = try await stubs.run(edited.withAssignments(assignments))
        var expected = stubs.expectedArgs
        expected[5] = "example-org/tap"

        #expect(run.args == expected + ["--secrets-prefix", "team/sand", "--key-route", "command"], "\(run.log)")
        #expect(run.urls.first == "https://raw.githubusercontent.com/example-org/sand-fork/\(Self.filesRef)/docs/ec2-mac/SHA256SUMS")
    }

    // An exact release goes to the setup script, which installs the tap's formula named after it; without one, the
    // newest release.
    @Test func userDataPassesSandVersionOnlyWhenOneIsSet() async throws {
        let stubs = try await UserDataStubs()
        var edited = try Self.filledUserData(stubs.filesSHA256)
        try edited.change("#SAND_VERSION=${SAND_VERSION-1.2.3}", to: "SAND_VERSION=${SAND_VERSION-1.2.3}")
        let byHand = try await stubs.run(edited.text)
        let assigned = try await stubs.run(try UserDataText().withAssignments(Self.requiredAssignments(stubs.filesSHA256) + ["SAND_VERSION=1.2.3"]))

        for run in [byHand, assigned] {
            #expect(run.status == 0, "\(run.log)")
            #expect(run.args == stubs.expectedArgs + ["--sand-version", "1.2.3", "--ssm-prefix", "/sand/prod", "--block-imds"], "\(run.log)")
        }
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
            ["FILES_REF", "FILES_SHA256", "REGION", "RUNNER_PREFIX"].map { (name: String) in
                UserDataRefusal(testDescription: "\(name) left at REPLACE_ME", unfilled: name, message: "set \(name) before launching")
            } + [
                UserDataRefusal(testDescription: "REPO assigned empty", assignments: ["REPO="], message: "set REPO before launching"),
                UserDataRefusal(testDescription: "FILES_REF assigned empty", assignments: ["FILES_REF="], message: "set FILES_REF before launching"),
                UserDataRefusal(testDescription: "TAP assigned empty", assignments: ["TAP="], message: "set TAP before launching"),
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
            "FILES_SHA256": String(repeating: "a", count: 64), "TAP": "\(String(repeating: "o", count: 39))/\(String(repeating: "t", count: 100))",
            "SAND_VERSION": "999.999.999", "REGION": "xx-example-1", "RUNNER_PREFIX": String(repeating: "p", count: 64),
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
        #expect(userData.index(of: "#SAND_VERSION=${SAND_VERSION-1.2.3}") != nil)
        #expect(userData.index(of: "#SOFTNET=${SOFTNET-1}") != nil)
        #expect(userData.index(of: "BLOCK_IMDS=${BLOCK_IMDS-1}") != nil)
        // With set -u, a setting whose line is commented out stops the script unless it is read with a default. Only an
        // args+= line, which runs after a check that read it with one, reads it bare.
        let required = ["REPO", "FILES_REF", "FILES_SHA256", "TAP", "REGION", "RUNNER_PREFIX"]
        for name in Self.userDataSettingNames where !required.contains(name) {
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
        let guide = try Self.guide("unattended-install.md").components(separatedBy: "\n")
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
        let block = try #require(Self.codeBlocks(try Self.guide("unattended-install.md")).first { $0.hasPrefix("hcl\n") && $0.contains("aws_instance") })
        let lines = block.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.hasSuffix("sand_settings = <<-EOT") })
        let end = try #require(lines.indices.first { $0 > start && lines[$0].trimmingCharacters(in: .whitespaces) == "EOT" })
        let body = lines[(start + 1)..<end]
        let indent = body.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix { $0 == " " }.count }.min() ?? 0
        let stubs = try await UserDataStubs()
        let variables = [
            "var.sand_files_ref": Self.filesRef, "var.sand_files_sha256": stubs.filesSHA256, "var.sand_version": "1.2.3", "var.region": "xx-example-1",
        ]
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
        #expect(run.args == stubs.expectedArgs.dropLast() + ["ec2-1", "--sand-version", "1.2.3", "--ssm-prefix", "/sand/prod", "--block-imds"], "\(run.log)")
    }

    @Test func theEC2GuideSaysWhereAFirstBootThatFailedLeftItsReason() throws {
        let guide = try Self.guide("unattended-install.md")

        #expect(guide.contains("sudo tail -n 20 /var/log/sand-bootstrap.log"))
    }
}
