import Foundation
import Testing

// The EC2 Mac setup files set up a real host, so these checks only read them. Each one pins the statements a fix added
// and their order, and some pin message text, so a comment can change freely but a renamed function, a reworded
// message or a reshaped statement means updating the check.
struct HostSetupFilesTests {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("docs/ec2-mac")

    struct Script {
        let lines: [String]

        init(_ name: String) throws {
            let text = try String(contentsOf: HostSetupFilesTests.directory.appendingPathComponent(name), encoding: .utf8)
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

        #expect(bootstrap.code.filter { $0.range(of: #"^\s*trap .* EXIT$"#, options: .regularExpression) != nil } == ["trap 'finish $?' EXIT"])
        #expect(finish.contains { $0.contains("$1 == 0 || explained") && $0.contains("stopped with status $1 during: ${last_note") })
        #expect(bootstrap.body(of: "note").first?.contains("last_note=\"$*\"") == true)
        #expect(bootstrap.body(of: "die").first?.contains("explained=1") == true)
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
        let trap = try #require(bootstrap.index(of: "trap 'finish $?' EXIT"))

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
}
