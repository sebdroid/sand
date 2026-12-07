import Foundation
import Testing

// The release attaches the binary itself, and GitHub shows its SHA-256 next to it, so every install takes that one
// file and checks it against that digest.
@Suite struct ReleaseAssetTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    static func asset() throws -> String {
        let line = try #require(try read(".github/workflows/release.yml").components(separatedBy: "\n").first { $0.hasPrefix("  ASSET: ") })
        return String(line.dropFirst("  ASSET: ".count))
    }

    @Test func theReleaseUploadsOnlyTheBinaryAndWritesItsSHA256ToTheSummary() throws {
        let workflow = try Self.read(".github/workflows/release.yml")

        #expect(try Self.asset() == "sand-macos-arm64")
        #expect(workflow.contains("gh release upload \"${TAG}\" \"dist/${ASSET}\" --clobber"))
        #expect(!workflow.contains("tar ") && !workflow.contains(".tar.gz") && !workflow.contains("${ASSET}.sha256"))
        #expect(workflow.contains("echo \"${SHA256}  dist/${ASSET}\" | sha256sum -c -"))
        #expect(workflow.contains(">> \"$GITHUB_STEP_SUMMARY\""))
    }

    @Test(arguments: ["README.md", "docs/signed-in-mac.md", "docs/ec2-mac.md", "docs/ec2-mac/sand-host-bootstrap.sh"])
    func everyInstallDownloadsTheReleasedBinary(_ path: String) throws {
        let text = try Self.read(path)
        let asset = try Self.asset()
        let downloads = text.components(separatedBy: "\n").filter { $0.contains("releases/download/$SAND_TAG/") || $0.contains("releases/download/$sand_tag/") }

        #expect(!downloads.isEmpty)
        for line in downloads {
            #expect(line.contains("/\(asset)\""), "\(line)")
        }
        #expect(!text.contains("\(asset).tar.gz"))
    }

    @Test func theSetupScriptChecksTheBinaryAgainstSandSHA256() throws {
        let bootstrap = try Self.read("docs/ec2-mac/sand-host-bootstrap.sh")

        #expect(bootstrap.contains("  --sand-sha256 SHA     expected SHA-256 of that tag's sand-macos-arm64, as its release page shows it\n"))
        #expect(bootstrap.contains("fetch \"https://github.com/$repo/releases/download/$sand_tag/sand-macos-arm64\" \"$sand_sha256\" \"$work/sand-macos-arm64\"\n"))
        #expect(bootstrap.contains("install_root_file 755 \"$work/sand-macos-arm64\" \"$dir/sand\"\n"))
        #expect(!bootstrap.contains("sand.tar.gz"))
    }
}
