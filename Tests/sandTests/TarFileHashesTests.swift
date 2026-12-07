import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct TarFileHashesTests {
    // The list the builder checks the archive folder against: every regular file, by its path without ./, read from
    // the stream with nothing unpacked. This Mac's tar adds AppleDouble entries for the files' extended attributes,
    // which a macOS builder's tar turns back into attributes rather than files.
    @Test func everyRegularFileIsHashedByItsPathAndNothingElseIsListed() async throws {
        let source = try TemporaryFolders.make("release")
        let long = String(repeating: "a", count: 120) + "/" + String(repeating: "b", count: 60) + ".tar.gz"
        let files = ["actions_checkout/aaa.tar.gz": "a", "actions_cache/bbb.tar.gz": String(repeating: "b", count: 70_000), long: "long", "empty/none.tar.gz": ""]
        for (path, contents) in files {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).writeUnsynced(to: url)
        }
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("actions_cache/link.tar.gz").path, withDestinationPath: "bbb.tar.gz")
        let archive = try TemporaryFolders.make("archive").appendingPathComponent("action-versions.tar.gz")
        let tar = try await runChild("/usr/bin/tar", ["-czf", archive.path, "-C", source.path, "."])
        #expect(tar.status == 0, "\(tar.stderr)")

        let hashes = try TarFileHashes.read(archive: archive)

        #expect(hashes == files.mapValues { GitHubToolData.sha(Data($0.utf8)) })
    }

    @Test func aFileThatIsNotGzipIsRefused() throws {
        let file = try TemporaryFolders.make("archive").appendingPathComponent("plain.tar.gz")
        try Data("not gzip".utf8).writeUnsynced(to: file)
        #expect(throws: ArchiveFailure(reason: "the archive is not gzip-compressed")) {
            try TarFileHashes.read(archive: file)
        }
    }
}
