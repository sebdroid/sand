import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubProvisionerHostTests {
    private func configLine(serverUrl: String?, repository: String?) throws -> String? {
        let config = GitHubProvisionerConfig(
            appId: 1,
            organization: "org",
            repository: repository,
            privateKeyPath: "/tmp/key.pem",
            runnerName: "runner-1",
            serverUrl: serverUrl
        )
        let host = try GitHubHost(serverUrl: serverUrl)
        return GitHubProvisioner().configureCommand(config: config, host: host, runnerName: "runner-1-0a1b2", labels: config.labels.resolved(RunnerFacts(platform: "osx-arm64")))
    }

    @Test(arguments: [nil, "https://github.com", "https://www.github.com/"])
    func gitHubDotComCommandLineIsUnchanged(_ serverUrl: String?) throws {
        #expect(try configLine(serverUrl: serverUrl, repository: nil) == "~/actions-runner/config.sh --url https://github.com/org --name runner-1-0a1b2 --ephemeral --unattended --replace --no-default-labels --labels 'self-hosted,macOS,ARM64,sand'")
        #expect(try configLine(serverUrl: serverUrl, repository: "repo") == "~/actions-runner/config.sh --url https://github.com/org/repo --name runner-1-0a1b2 --ephemeral --unattended --replace --no-default-labels --labels 'self-hosted,macOS,ARM64,sand'")
    }

    @Test func gitHubEnterpriseServerRegistersAgainstTheInstance() throws {
        let line = try #require(try configLine(serverUrl: "https://GHES.example.com/", repository: "repo"))
        #expect(line.contains(" --url https://ghes.example.com/org/repo --name "))
    }

    @Test func gitHubEnterpriseServerOverHTTPKeepsTheScheme() throws {
        let line = try #require(try configLine(serverUrl: "http://ghes.internal", repository: nil))
        #expect(line.contains(" --url http://ghes.internal/org --name "))
    }

    @Test func gheDotComRegistersAgainstTheSubdomain() throws {
        let line = try #require(try configLine(serverUrl: "https://octocorp.ghe.com", repository: nil))
        #expect(line.contains(" --url https://octocorp.ghe.com/org --name "))
    }
}
