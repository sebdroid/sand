import Foundation
import Testing
@testable import sand

struct ServerUrlConfigTests {
    private func load(serverKeys: [String]) throws -> GitHubProvisionerConfig? {
        let yaml = ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest } }",
            key: "privateKeyPath: ~/key.pem",
            serverKeys: ["runnerGroup: mac-fleet"] + serverKeys
        )
        return try ConfigYAML.load(yaml).warmRouteRunners().first?.config.provisioner.github
    }

    @Test func serverUrlSurvivesConfigLoad() throws {
        let github = try #require(try load(serverKeys: ["serverUrl: https://ghes.example.com"]))
        #expect(github.serverUrl == "https://ghes.example.com")
        #expect(github.runnerGroup == "mac-fleet")
        #expect(github.privateKeyPath == ("~/key.pem" as NSString).expandingTildeInPath)
    }

    @Test func omittedServerUrlLoadsAsNil() throws {
        let github = try #require(try load(serverKeys: []))
        #expect(github.serverUrl == nil)
    }
}
