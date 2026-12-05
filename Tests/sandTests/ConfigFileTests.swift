import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct ConfigFileTests {
    private func snapshot(_ path: String) throws -> ConfigSnapshot {
        guard case .present(let snapshot) = ConfigFile.read(path: path) else {
            Issue.record("expected \(path) to be read")
            throw CancellationError()
        }
        return snapshot
    }

    @Test func aTouchKeepsTheHashAndAChangeAltersIt() throws {
        let url = try writeTempFile(contents: "runners: []\n")
        let first = try snapshot(url.path)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        #expect(try snapshot(url.path).sha256 == first.sha256)
        try "runners: [] # changed\n".write(to: url, atomically: false, encoding: .utf8)
        #expect(try snapshot(url.path).sha256 != first.sha256)
    }

    @Test func anAtomicReplaceIsSeenAsAChange() throws {
        let url = try writeTempFile(contents: "runners: []\n")
        let first = try snapshot(url.path)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".sand.yml.tmp")
        try "pollInterval: 1m\nrunners: []\n".write(to: temporary, atomically: false, encoding: .utf8)
        #expect(rename(temporary.path, url.path) == 0)
        let second = try snapshot(url.path)
        #expect(second.sha256 != first.sha256)
        #expect(second.data == Data("pollInterval: 1m\nrunners: []\n".utf8))
    }

    @Test func theHashIsTheSHA256OfTheBytes() {
        #expect(ConfigFile.sha256(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ConfigSnapshot(path: "/x", data: Data("abc".utf8)).shortSHA == "ba7816bf")
    }

    @Test func aMissingFileIsMissingAndADirectoryIsUnreadable() throws {
        #expect(ConfigFile.read(path: "/nonexistent/sand.yml") == .missing)
        let directory = try writeTempFile(contents: "").deletingLastPathComponent().path
        #expect(ConfigFile.read(path: directory) == .unreadable("is a directory"))
    }

    @Test func loadingTheBytesGivesTheSameConfigAndKeyIssuesAsLoadingThePath() throws {
        let yaml = """
            runners:
              - name: slot
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: "true" } }
                unknownKey: 1
            """
        let url = try writeTempFile(contents: yaml)
        let fromPath = try Config.load(path: url.path)
        let fromBytes = try Config.loadForCommand(try snapshot(url.path))
        #expect(fromBytes.runners.map(\.name) == fromPath.runners.map(\.name))
        #expect(fromBytes.keyIssues == fromPath.keyIssues)
        #expect(!fromBytes.keyIssues.isEmpty)
    }

    @Test func loadingBytesThatDoNotDecodeNamesTheSnapshotPath() {
        let failure = #expect(throws: CommandFailure.self) {
            try Config.loadForCommand(ConfigSnapshot(path: "/etc/sand.yml", data: Data("runnerTypes:\n  name: mac\n".utf8)))
        }
        #expect(failure?.problems == ["/etc/sand.yml: runnerTypes: expected a list"])
    }
}
