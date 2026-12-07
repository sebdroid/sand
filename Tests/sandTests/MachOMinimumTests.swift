import Foundation
import Testing
@testable import sand

/// Small Mach-O files written byte by byte, packed with the system's tar into a .tar.gz as GitHub's builds are.
private enum MachOFixture {
    static func little(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xff), UInt8(value >> 8 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 24)]
    }

    static func big(_ value: UInt32) -> [UInt8] {
        little(value).reversed()
    }

    // A 64-bit binary with an LC_UUID before the command that names its minimum.
    static func thin(minimum: UInt32, versionMin: Bool = false, cpu: UInt32 = MachOMinimum.arm64) -> [UInt8] {
        let uuid = little(0x1b) + little(24) + [UInt8](repeating: 7, count: 16)
        let command = versionMin
            ? little(0x24) + little(16) + little(minimum) + little(minimum)
            : little(0x32) + little(24) + little(1) + little(minimum) + little(minimum) + little(0)
        let commands = uuid + command
        let header = little(0xfeed_facf) + little(cpu) + little(0) + little(2) + little(2) + little(UInt32(commands.count)) + little(0) + little(0)
        return header + commands + [UInt8](repeating: 0, count: 4_096)
    }

    // An x86_64 slice first, then the arm64 one.
    static func universal(intel: UInt32, arm: UInt32) -> [UInt8] {
        let x86 = thin(minimum: intel, cpu: 0x0100_0007)
        let arm64 = thin(minimum: arm)
        let first = 16_384
        let second = first + 16_384
        var bytes = big(0xcafe_babe) + big(2)
        bytes += big(0x0100_0007) + big(3) + big(UInt32(first)) + big(UInt32(x86.count)) + big(14)
        bytes += big(MachOMinimum.arm64) + big(0) + big(UInt32(second)) + big(UInt32(arm64.count)) + big(14)
        bytes += [UInt8](repeating: 0, count: first - bytes.count) + x86
        bytes += [UInt8](repeating: 0, count: second - bytes.count) + arm64
        return bytes
    }

    // The files, written under a fresh folder in the order given, packed into <folder>.tar.gz.
    static func archive(_ files: [(path: String, bytes: [UInt8])]) async throws -> URL {
        let folder = try TemporaryFolders.make("macho")
        for file in files {
            let url = folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.bytes).writeUnsynced(to: url)
        }
        let archive = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".tar.gz")
        #expect(try await runChild("/usr/bin/tar", ["-czf", archive.path, "-C", folder.path] + files.map(\.path)).status == 0)
        return archive
    }
}

@Suite(.removesTemporaryFolders)
struct MachOMinimumTests {
    @Test func theMinimumIsReadFromTheMainBinaryInsideATarGz() async throws {
        let noise = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) }
        let archive = try await MachOFixture.archive([
            ("node-v24.23.0/share/noise.bin", noise),
            ("node-v24.23.0/bin/node", MachOFixture.thin(minimum: 0x000D_0500)),
        ])
        #expect(try MachOMinimum.read(archive: archive, binary: "bin/node") == "13.5")
    }

    @Test func aUniversalBinaryGivesItsArm64SlicesMinimum() async throws {
        let archive = try await MachOFixture.archive([("bin/go", MachOFixture.universal(intel: 0x000A_0D00, arm: 0x000B_0000))])
        #expect(try MachOMinimum.read(archive: archive, binary: "bin/go") == "11.0")
    }

    @Test func anOlderBinaryNamesItsMinimumInVersionMinMacOSX() async throws {
        let archive = try await MachOFixture.archive([("arm64/bin/ruby", MachOFixture.thin(minimum: 0x000A_0F01, versionMin: true))])
        #expect(try MachOMinimum.read(archive: archive, binary: "bin/ruby") == "10.15.1")
    }

    @Test func aPathLongerThanTheTarHeaderHoldsIsFollowed() async throws {
        let deep = String(repeating: "a", count: 120) + "/" + String(repeating: "b", count: 150)
        let archive = try await MachOFixture.archive([("\(deep)/bin/node", MachOFixture.thin(minimum: 0x000F_0000))])
        #expect(try MachOMinimum.read(archive: archive, binary: "bin/node") == "15.0")
    }

    @Test func anArchiveWithoutTheBinaryOrNotGzippedSaysSo() async throws {
        let archive = try await MachOFixture.archive([("bin/nodejs", MachOFixture.thin(minimum: 0x000D_0500)), ("lib/bin/node/readme", [1, 2, 3])])
        #expect(throws: MachOMinimum.Failure(reason: "the archive holds no bin/node")) {
            try MachOMinimum.read(archive: archive, binary: "bin/node")
        }
        let plain = try TemporaryFolders.make("plain").appendingPathComponent("node.tar.gz")
        try Data("contents of node".utf8).writeUnsynced(to: plain)
        #expect(throws: MachOMinimum.Failure(reason: "the archive is not gzip-compressed")) {
            try MachOMinimum.read(archive: plain, binary: "bin/node")
        }
        let script = try await MachOFixture.archive([("bin/node", Array("#!/bin/sh\necho node\n".utf8))])
        #expect(throws: MachOMinimum.Failure(reason: "bin/node in the archive: it is not a 64-bit Mach-O binary")) {
            try MachOMinimum.read(archive: script, binary: "bin/node")
        }
    }

    @Test func versionsAreWrittenAndComparedByMajorAndMinor() {
        #expect([0x000D_0500, 0x000F_0000, 0x001A_0000, 0x000A_0F01].map { MachOMinimum.text($0) } == ["13.5", "15.0", "26.0", "10.15.1"])
        #expect(!MachOMinimum.runs("15.0", on: "14.7.2"))
        #expect(MachOMinimum.runs("15.0", on: "15.0"))
        #expect(!MachOMinimum.runs("13.5", on: "13.4.1"))
        #expect(MachOMinimum.runs("13.5", on: "26.1"))
        #expect(MachOMinimum.python("3.12.10") == "10.13" && MachOMinimum.python("3.14.2") == "10.15")
    }

    @Test func aLoadCommandCutShortByTheCommandsSizeIsRefusedAndNotRead() {
        let uuid = MachOFixture.little(0x1b) + MachOFixture.little(24) + [UInt8](repeating: 7, count: 16)
        let cut = MachOFixture.little(0x32) + MachOFixture.little(24)
        let commands = uuid + cut
        let header = MachOFixture.little(0xfeed_facf) + MachOFixture.little(MachOMinimum.arm64) + MachOFixture.little(0) + MachOFixture.little(2)
            + MachOFixture.little(2) + MachOFixture.little(UInt32(commands.count)) + MachOFixture.little(0) + MachOFixture.little(0)

        #expect(MachOMinimum.parse(header + commands) == .failed("it declares no minimum macOS"))
    }

    @Test func aWideSliceOffsetPastWhatAnIntHoldsIsRefused() {
        var bytes = MachOFixture.big(0xcafe_babf) + MachOFixture.big(1)
        bytes += MachOFixture.big(MachOMinimum.arm64) + MachOFixture.big(0) + MachOFixture.big(0xffff_ffff) + MachOFixture.big(0xffff_ffff)
        bytes += [UInt8](repeating: 0, count: 16)

        #expect(MachOMinimum.parse(bytes) == .failed("its arm64 slice starts too far into the file"))
    }
}
