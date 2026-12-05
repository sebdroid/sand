import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubRunnerVersionResolverTests {
    @Test func parseTagName() {
        #expect(GitHubRunnerVersionResolver.parseTagName("v2.331.0") == "2.331.0")
        #expect(GitHubRunnerVersionResolver.parseTagName("2.331.0") == "2.331.0")
        #expect(GitHubRunnerVersionResolver.parseTagName("v2.331.0-beta") == nil)
        #expect(GitHubRunnerVersionResolver.parseTagName("v") == nil)
        #expect(GitHubRunnerVersionResolver.parseTagName("") == nil)
    }

    @Test func parseReleaseCollectsAssetDigests() throws {
        let digest = String(repeating: "ab", count: 32)
        let json = """
        {
          "tag_name": "v2.331.0",
          "assets": [
            {"name": "actions-runner-osx-arm64-2.331.0.tar.gz", "digest": "sha256:\(digest.uppercased())"},
            {"name": "actions-runner-linux-x64-2.331.0.tar.gz", "digest": null},
            {"name": "actions-runner-linux-arm64-2.331.0.tar.gz", "digest": "md5:abc"}
          ]
        }
        """
        let release = try GitHubRunnerVersionResolver.parseRelease(Data(json.utf8))
        #expect(release == RunnerRelease(version: "2.331.0", digests: ["actions-runner-osx-arm64-2.331.0.tar.gz": digest]))
    }

    @Test func parseDigestRejectsMalformedValues() {
        #expect(GitHubRunnerVersionResolver.parseDigest("sha256:xyz") == nil)
        #expect(GitHubRunnerVersionResolver.parseDigest("sha256:abcd") == nil)
        #expect(GitHubRunnerVersionResolver.parseDigest(String(repeating: "a", count: 64)) == nil)
    }

    @Test func isNewerComparesNumerically() {
        #expect(GitHubRunnerVersionResolver.isNewer("2.331.0", than: "2.330.9"))
        #expect(GitHubRunnerVersionResolver.isNewer("2.331.10", than: "2.331.9"))
        #expect(!(GitHubRunnerVersionResolver.isNewer("2.331.0", than: "2.331.0")))
        #expect(!(GitHubRunnerVersionResolver.isNewer("2.330.0", than: "2.331")))
    }
}
