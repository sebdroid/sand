import Foundation
import Testing
@testable import sand

/// The check for the network connections of a stopped step's process group, run under /bin/sh with stand-ins: sudo
/// runs its command or refuses, and lsof, ss and ps print what the test gives them and record their arguments.
private struct ConnectionRig {
    let folder: URL
    let bin: URL

    init(sudoRefuses: Bool = false) throws {
        folder = try TemporaryFolders.make("connections")
        bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try tool("sudo", sudoRefuses ? "echo 'sudo: a password is required' >&2\nexit 1" : "[ \"$1\" = -n ] || exit 2\nshift\nexec \"$@\"")
    }

    /// A stand-in that records its arguments, prints the text and exits with the status.
    func standIn(_ name: String, prints text: String, status: Int32 = 0, errors: String = "") throws {
        try Data(text.utf8).writeUnsynced(to: folder.appendingPathComponent("\(name).out"))
        try tool(name, """
            printf '%s\\n' "$*" >> "\(folder.path)/\(name).args"
            cat "\(folder.path)/\(name).out"
            [ -z '\(errors)' ] || echo '\(errors)' >&2
            exit \(status)
            """)
    }

    private func tool(_ name: String, _ body: String) throws {
        let url = bin.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).writeUnsynced(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func run(_ platform: GuestOS, pgid: Int32 = 812) async throws -> ChildRun {
        try await runChild("/bin/sh", ["-c", ToolCacheSuspension.Scripts.connections(pgid, platform: platform)], environment: ["PATH": "\(bin.path):/usr/bin:/bin"])
    }

    func arguments(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("\(name).args"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}

private let lsofListing = """
    COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
    curl      901 admin    5u  IPv4 0x1234567890abcdef      0t0  TCP 192.168.64.5:50211->140.82.112.3:443 (ESTABLISHED)
    node      903 admin   21u  IPv6 0x1234567890abcdf0      0t0  TCP [::1]:3000 (LISTEN)
    node      903 admin   22u  IPv4 0x1234567890abcdf1      0t0  TCP 192.168.64.5:50213->151.101.1.6:443 (ESTABLISHED)
    node      903 admin   23u  IPv4 0x1234567890abcdf2      0t0  TCP 192.168.64.5:50214->151.101.1.6:443 (CLOSE_WAIT)

    """

private let ssListing = """
    Recv-Q Send-Q Local Address:Port  Peer Address:Port Process
    0      0      10.0.2.15:43210     140.82.112.3:443  users:(("curl",pid=901,fd=5))
    0      0      10.0.2.15:43212     151.101.1.6:443   users:(("node",pid=903,fd=21),("node",pid=904,fd=21))
    0      0      10.0.2.15:43214     151.101.1.6:443   users:(("node",pid=9010,fd=7))
    0      0      10.0.2.15:22        10.0.2.2:52000    users:(("sshd",pid=700,fd=4))

    """

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheConnectionScriptTests {
    @Test func theCheckIsLsofOnMacOSAndSsOnLinuxWordForWord() {
        #expect(ToolCacheSuspension.Scripts.connections(812, platform: .macos) == #"""
            o=$(sudo -n lsof -nP -a -g 812 -iTCP 2>&1); s=$?; [ $s -eq 0 ] || { [ $s -eq 1 ] && [ -z "$o" ]; } || { printf '%s\n' "${o:-lsof exited with $s}" >&2; exit 1; }; printf '%s\n' "$o" | awk '/\(ESTABLISHED\)/ { c++ } END { print c + 0 }'
            """#)
        #expect(ToolCacheSuspension.Scripts.connections(812, platform: .linux) == #"""
            l=$(ps -A -o pid=,pgid=) || { echo 'ps failed' >&2; exit 1; }; p=$(printf '%s\n' "$l" | awk -v g=812 '$2 == g { printf "%s ", $1 }'); [ -n "$p" ] || { echo 'ps listed no process in group 812' >&2; exit 1; }; o=$(sudo -n ss -tnp state established 2>&1) || { printf '%s\n' "$o" >&2; exit 1; }; printf '%s\n' "$o" | awk -v p="$p" 'BEGIN { n = split(p, a, " "); for (i = 1; i <= n; i++) w["pid=" a[i] ","] = 1 } { for (k in w) if (index($0, k)) { c++; break } } END { print c + 0 }'
            """#)
    }

    @Test func onMacOSOnlyTheEstablishedConnectionsOfTheGroupAreCounted() async throws {
        let rig = try ConnectionRig()
        try rig.standIn("lsof", prints: lsofListing)

        let run = try await rig.run(.macos)

        #expect(run.status == 0)
        #expect(run.stdout == "2\n")
        #expect(rig.arguments("lsof") == ["-nP -a -g 812 -iTCP"])
    }

    // lsof exits 1 when the group holds no TCP file at all, and prints nothing.
    @Test func onMacOSAnLsofThatFindsNothingCountsNone() async throws {
        let rig = try ConnectionRig()
        try rig.standIn("lsof", prints: "", status: 1)

        let run = try await rig.run(.macos)

        #expect(run.status == 0)
        #expect(run.stdout == "0\n")
    }

    enum Failing: String, CaseIterable, Sendable {
        case lsofFails
        case lsofFailsSilently
        case lsofMissing
        case sudoRefuses
    }

    @Test(arguments: Failing.allCases)
    func onMacOSACheckThatCannotRunFails(failing: Failing) async throws {
        let rig = try ConnectionRig(sudoRefuses: failing == .sudoRefuses)
        switch failing {
        case .lsofFails:
            try rig.standIn("lsof", prints: "", status: 1, errors: "lsof: status error on 812: No such process")
        case .lsofFailsSilently:
            try rig.standIn("lsof", prints: "", status: 2)
        case .sudoRefuses:
            try rig.standIn("lsof", prints: lsofListing)
        case .lsofMissing:
            break
        }

        let run = try await rig.run(.macos)

        #expect(run.status != 0)
        #expect(run.stdout.isEmpty)
        if failing == .lsofFailsSilently {
            #expect(run.stderr == "lsof exited with 2\n")
        }
    }

    @Test func onLinuxOnlyTheConnectionsOfTheGroupsProcessesAreCounted() async throws {
        let rig = try ConnectionRig()
        try rig.standIn("ps", prints: "  901   812\n  903   812\n  904   812\n  700   700\n 9010   900\n")
        try rig.standIn("ss", prints: ssListing)

        let run = try await rig.run(.linux)

        #expect(run.status == 0)
        #expect(run.stdout == "2\n")
        #expect(rig.arguments("ps") == ["-A -o pid=,pgid="])
        #expect(rig.arguments("ss") == ["-tnp state established"])
    }

    @Test func onLinuxAGroupWithNoConnectionCountsNone() async throws {
        let rig = try ConnectionRig()
        try rig.standIn("ps", prints: "  950   812\n")
        try rig.standIn("ss", prints: ssListing)

        #expect(try await rig.run(.linux).stdout == "0\n")
    }

    enum LinuxFailing: String, CaseIterable, Sendable {
        case ssFails
        case sudoRefuses
        case psFails
        case groupNotListed
    }

    // The stand-in ss lists a connection of process 901 of the group, which only a check that goes on past a failure misses.
    @Test(arguments: LinuxFailing.allCases)
    func onLinuxACheckThatCannotRunFails(failing: LinuxFailing) async throws {
        let rig = try ConnectionRig(sudoRefuses: failing == .sudoRefuses)
        switch failing {
        case .psFails:
            try rig.standIn("ps", prints: "", status: 1, errors: "ps: failure")
        case .groupNotListed:
            try rig.standIn("ps", prints: "  700   700\n")
        case .ssFails, .sudoRefuses:
            try rig.standIn("ps", prints: "  901   812\n")
        }
        if failing == .ssFails {
            try rig.standIn("ss", prints: "", status: 1, errors: "Cannot open netlink socket: Permission denied")
        } else {
            try rig.standIn("ss", prints: ssListing)
        }

        let run = try await rig.run(.linux)

        #expect(run.status != 0)
        #expect(run.stdout.isEmpty)
    }
}
