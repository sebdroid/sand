import Foundation
import Testing
@testable import sand

/// The clock texts sand sends after a resume, run under /bin/zsh and /bin/sh with stand-ins that set nothing: sudo runs
/// its command (after a wait, or refuses) and records this Mac's time when it does, date records the value it would set
/// and this Mac's time when it would set it, and sleep records how long it would wait. The guest's own clock is this
/// Mac's, which the texts only read. Every check compares the value with moments the stand-ins recorded, so a busy Mac
/// that starts a process late changes nothing.
private struct ClockRig {
    let folder: URL
    let bin: URL

    init() throws {
        folder = try TemporaryFolders.make("clock")
        bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try tool("sudo", """
            #!/bin/sh
            [ -n "${SUDO_WAIT:-}" ] && /bin/sleep "$SUDO_WAIT"
            [ "${SUDO_REFUSE:-}" = 1 ] && exit 1
            /usr/bin/perl -MTime::HiRes=time -e 'printf "%.6f\\n", time' >> "\(folder.path)/root"
            shift
            exec "$@"
            """)
        try tool("sleep", """
            #!/bin/sh
            printf '%s\\n' "$1" >> "\(folder.path)/slept"
            """)
        try tool("date", """
            #!/bin/sh
            for a in "$@"; do
              case $a in
                -s) set=1 ;;
                -f) whole=1 ;;
              esac
            done
            at=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.6f", time')
            if [ -n "${set:-}" ]; then printf '%s %s\\n' "${3#@}" "$at" >> "\(folder.path)/set"; exit 0; fi
            if [ -n "${whole:-}" ]; then printf '%s %s\\n' "$4" "$at" >> "\(folder.path)/set"; exit 0; fi
            case "$*" in *%N*) exec /usr/bin/perl -MTime::HiRes=time -e 'printf "%.9f\\n", time' ;; esac
            exec /bin/date "$@"
            """)
    }

    private func tool(_ name: String, _ text: String) throws {
        let url = bin.appendingPathComponent(name)
        try Data((text + "\n").utf8).writeUnsynced(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    // The text on standard input, as sand sends it over SSH.
    func run(_ platform: GuestOS, _ form: String, _ value: String, environment: [String: String] = [:]) async throws -> ChildRun {
        let text = folder.appendingPathComponent("clock.txt")
        try Data(ToolCacheSuspension.Scripts.clock(platform).utf8).writeUnsynced(to: text)
        let shell = platform == .linux ? "/bin/sh" : "/bin/zsh"
        return try await runChild("/bin/sh", ["-c", "\(shell) -s \(form) \(value) < \"\(text.path)\""], environment: ["PATH": "\(bin.path):/usr/bin:/bin"].merging(environment) { $1 })
    }

    // Each value set, with this Mac's time at the set.
    var set: [(value: Double, at: Double)] {
        lines("set").compactMap { line in
            let parts = line.split(separator: " ").compactMap { Double($0) }
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
    }

    var slept: [Double] {
        lines("slept").compactMap(Double.init)
    }

    // This Mac's time when sudo started the root part, which reads the guest's clock after it.
    var rootStarted: [Double] {
        lines("root").compactMap(Double.init)
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheClockScriptTests {
    private static func now() -> Double {
        Date().timeIntervalSince1970
    }

    // The root part adds the time that passed on the guest's clock since the command started, so a wait in sudo does
    // not leave the clock behind. Without that the set would be the next whole second after the Mac's value.
    @Test(arguments: [GuestOS.macos, .linux])
    func aSudoThatWaitsStillSetsTheMacsTime(platform: GuestOS) async throws {
        let rig = try ClockRig()
        let mac = 1_000_000.0
        let started = Self.now()

        let run = try await rig.run(platform, "at", String(format: "%.3f", mac), environment: ["SUDO_WAIT": "2"])

        #expect(run.status == 0)
        let set = try #require(rig.set.first)
        #expect(set.value >= mac + 2 && set.value <= mac + (set.at - started) + 1)
        if platform == .macos {
            #expect(set.value >= mac + 3)
            #expect(set.value == set.value.rounded())
        }
    }

    // macOS date sets whole seconds, so the root part waits for the next whole second and sets that one.
    @Test func theMacOSRootPartWaitsForTheNextWholeSecondAndSetsIt() async throws {
        let rig = try ClockRig()
        let mac = 1_000_000.25
        let started = Self.now()

        let run = try await rig.run(.macos, "at", String(format: "%.3f", mac))

        #expect(run.status == 0)
        let set = try #require(rig.set.first)
        let slept = try #require(rig.slept.first)
        #expect(set.value == set.value.rounded() && set.value > mac && set.value <= mac + (set.at - started) + 1)
        #expect(slept > 0 && slept <= 1)
        let printed = try #require(run.stdout.split(whereSeparator: \.isNewline).last.flatMap { Double($0) })
        #expect(abs(printed - Self.now()) < 60)
    }

    // A command that starts 5 s after the Mac's clock was read sets the clock 5 s behind in the at form; add works out
    // its difference in the guest at the moment of the set, so it is never late. The guest's clock is read between the
    // start of the root part and the set, and macOS sets the next whole second after it.
    @Test(arguments: [GuestOS.macos, .linux])
    func atStartedLateSetsTheClockBehindAndAddSetsTheRightTime(platform: GuestOS) async throws {
        let late = try ClockRig()
        let before = Self.now()
        _ = try await late.run(platform, "at", String(format: "%.3f", before - 5))
        let behind = try #require(late.set.first)
        #expect(behind.value - behind.at <= -3.9 && behind.value - behind.at >= -5 - (behind.at - before) - 1)

        let rounding = platform == .macos ? 1 : 0.001
        let added = try ClockRig()
        _ = try await added.run(platform, "add", "0.000")
        let right = try #require(added.set.first)
        let rightRead = try #require(added.rootStarted.first)
        #expect(right.value >= rightRead - 0.001 && right.value <= right.at + rounding)

        let back = try ClockRig()
        _ = try await back.run(platform, "add", "-10.000")
        let moved = try #require(back.set.first)
        let movedRead = try #require(back.rootStarted.first)
        #expect(moved.value + 10 >= movedRead - 0.001 && moved.value + 10 <= moved.at + rounding)
    }

    @Test(arguments: [GuestOS.macos, .linux])
    func aRefusedSudoGivesExitNine(platform: GuestOS) async throws {
        let rig = try ClockRig()

        let run = try await rig.run(platform, "at", "1000000.000", environment: ["SUDO_REFUSE": "1"])

        #expect(run.status == ToolCacheSuspension.Scripts.clockRefused)
        #expect(rig.set.isEmpty)
    }

    // The read-back is the command's own output, printed right after the set; on Linux the clock device's value follows.
    @Test func theLinuxTextPrintsTheReadBackThenTheClockDevice() async throws {
        let rig = try ClockRig()

        let run = try await rig.run(.linux, "add", "0.000")

        let lines = run.stdout.split(whereSeparator: \.isNewline)
        #expect(lines.count == 1)
        let readBack = try #require(lines.first.flatMap { Double($0) })
        #expect(abs(readBack - Self.now()) < 60)
    }
}
