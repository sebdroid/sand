import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ServerUrlConfigTests {
    private func load(githubConfig: String) throws -> GitHubProvisionerConfig? {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: oci
                image: ghcr.io/acme/vm:latest
            provisioner:
              type: github
              config:
                appId: 42
                organization: acme
                privateKeyPath: ~/key.pem
                runnerName: runner-1
                runnerGroup: mac-fleet
        \(githubConfig)
        """
        return try Config.load(path: writeTempFile(contents: yaml).path).runners.first?.provisioner.github
    }

    @Test func serverUrlSurvivesConfigLoad() throws {
        let github = try #require(try load(githubConfig: "        serverUrl: https://ghes.example.com"))
        #expect(github.serverUrl == "https://ghes.example.com")
        #expect(github.runnerGroup == "mac-fleet")
        #expect(github.privateKeyPath == ("~/key.pem" as NSString).expandingTildeInPath)
    }

    @Test func omittedServerUrlLoadsAsNil() throws {
        let github = try #require(try load(githubConfig: ""))
        #expect(github.serverUrl == nil)
    }
}
