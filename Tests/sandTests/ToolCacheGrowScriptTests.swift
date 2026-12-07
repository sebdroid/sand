import Foundation
import Testing
@testable import sand

/// The guest's grow step run with `env -i` against stand-in diskutil, plutil and sudo, which record their calls. The
/// disk has `partitions` of the sizes given, the last of them `disk0s<count>`, and the APFS store is disk0s2.
private final class GrowTree {
    struct Result {
        let exitCode: Int32
        let stdout: String

        func has(_ line: String) -> Bool {
            stdout.split(separator: "\n").contains { $0 == line }
        }
    }

    let root: URL
    private var calls: URL { root.appendingPathComponent("calls.log") }

    init() throws {
        root = try TemporaryFolders.make("grow")
    }

    var recordedCalls: [String] {
        ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func stub(_ name: String, _ body: String) throws -> String {
        let url = root.appendingPathComponent(name)
        try Data("#!/bin/bash\nprintf '\(name) %s\\n' \"$*\" >> '\(calls.path)'\n\(body)\n".utf8).writeUnsynced(to: url)
        chmod(url.path, 0o755)
        return url.path
    }

    func run(diskBytes: Int, partitions: [Int], storeOnRoot: Bool = true, sudo: Bool = true, resizeFails: Bool = false, grownTo: Int = 0) async throws -> Result {
        let resized = root.appendingPathComponent("resized").path
        let diskutil = try stub("diskutil", """
            case "$1 $2" in
              "info -plist") [ "$3" = / ] && \(storeOnRoot ? "false" : "true") && exit 0; echo store ;;
              "list -plist") echo list ;;
              "apfs resizeContainer") \(resizeFails ? "exit 1" : "touch '\(resized)'") ;;
            esac
            exit 0
            """)
        let sizes = partitions.enumerated().map { "    \($0.offset)) echo \($0.offset == partitions.count - 1 ? "$( [ -e '\(resized)' ] && echo \(grownTo) || echo \($0.element) )" : String($0.element)) ;;" }.joined(separator: "\n")
        let plutil = try stub("plutil", """
            input=$(cat)
            n=${2#AllDisksAndPartitions.0.Partitions.}
            n=${n%%.*}
            case "$2" in
              APFSPhysicalStores.0.APFSPhysicalStore) [ "$input" = store ] && echo disk0s2 ;;
              AllDisksAndPartitions.0.Size) echo \(diskBytes) ;;
              AllDisksAndPartitions.0.Partitions) echo \(partitions.count) ;;
              *.Size)
                case $n in
            \(sizes)
                esac ;;
              *.Content) echo Apple_APFS_Recovery ;;
              *.DeviceIdentifier) echo disk0s$((n + 1)) ;;
            esac
            """)
        let sudoStub = try stub("sudo", sudo ? #"[ "$1" = -n ] && shift; exec "$@""# : "exit 1")
        let script = root.appendingPathComponent("grow.sh")
        try Data(ToolCacheGuest.growScript.utf8).writeUnsynced(to: script)
        let run = try await runChild("/usr/bin/env", ["-i", "SAND_TC_DISKUTIL=\(diskutil)", "SAND_TC_PLUTIL=\(plutil)", "SAND_TC_SUDO=\(sudoStub)", "/bin/bash", script.path])
        return Result(exitCode: run.status, stdout: run.stdout)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheGrowScriptTests {
    @Test func theStoreLastWithMoreThan40960BytesUnusedIsRepairedThenGrown() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 100_000, partitions: [1_000, 50_000], grownTo: 99_000)

        #expect(result.exitCode == 0)
        #expect(result.has("SAND_TC disk grew disk0s2 from=50000 to=99000"))
        let calls = t.recordedCalls
        let repair = try #require(calls.firstIndex { $0.hasSuffix("repairDisk disk0") })
        let resize = try #require(calls.firstIndex { $0.hasSuffix("apfs resizeContainer disk0s2 0") })
        #expect(repair < resize)
        #expect(ToolCacheGuest.Grow(stdout: result.stdout) == .grew(store: "disk0s2", from: 50_000, to: 99_000))
    }

    @Test func exactly40960BytesUnusedLeavesTheDiskAsItIs() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 51_000 + 40_960, partitions: [1_000, 50_000])

        #expect(result.has("SAND_TC disk unchanged"))
        #expect(!t.recordedCalls.contains { $0.contains("resizeContainer") || $0.contains("repairDisk") })
        #expect(ToolCacheGuest.Grow(stdout: result.stdout)?.fact == "ok")
    }

    @Test func aRecoveryPartitionAfterTheStoreIsNotedAndNothingIsResized() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 200_000, partitions: [1_000, 50_000, 5_000])

        let note = "disk0s3 (Apple_APFS_Recovery) follows the APFS container disk0s2, so it cannot grow"
        #expect(result.has("SAND_TC disk note \(note)"))
        #expect(!t.recordedCalls.contains { $0.contains("resizeContainer") || $0.contains("repairDisk") })
        #expect(ToolCacheGuest.Grow(stdout: result.stdout) == .note(note))
        #expect(ToolCacheGuest.Grow(stdout: result.stdout)?.fact == note)
    }

    @Test func theStoreIsAskedOfTheDataVolumeWhenTheSystemVolumeDoesNotNameIt() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 100_000, partitions: [1_000, 50_000], storeOnRoot: false, grownTo: 99_000)

        #expect(t.recordedCalls.contains { $0.hasSuffix("info -plist /System/Volumes/Data") })
        #expect(result.has("SAND_TC disk grew disk0s2 from=50000 to=99000"))
    }

    @Test func withoutSudoTheDiskIsNotedAndNotTouched() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 100_000, partitions: [1_000, 50_000], sudo: false)

        #expect(result.has("SAND_TC disk note sudo -n does not work"))
        #expect(!t.recordedCalls.contains { $0.contains("resizeContainer") || $0.contains("repairDisk") })
    }

    @Test func aResizeThatFailsIsNotedAndTheStepStillEndsWell() async throws {
        let t = try GrowTree()

        let result = try await t.run(diskBytes: 100_000, partitions: [1_000, 50_000], resizeFails: true)

        #expect(result.exitCode == 0)
        #expect(result.has("SAND_TC disk note diskutil apfs resizeContainer disk0s2 0 failed"))
    }

    @Test func whatTheStepSaysIsReadAndNothingIsNil() {
        #expect(ToolCacheGuest.Grow(stdout: "noise\nSAND_TC disk unchanged\n") == .unchanged)
        #expect(ToolCacheGuest.Grow(stdout: "SAND_TC disk note the APFS physical store of / cannot be found\n") == .note("the APFS physical store of / cannot be found"))
        #expect(ToolCacheGuest.Grow(stdout: "") == nil)
    }
}
