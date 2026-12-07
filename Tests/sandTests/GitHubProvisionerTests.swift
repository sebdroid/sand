import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubProvisionerTests {
    private func config(
        repository: String? = nil,
        extraLabels: [String]? = nil,
        runnerGroup: String? = nil
    ) -> GitHubProvisionerConfig {
        GitHubProvisionerConfig(
            appId: 1,
            organization: "org",
            repository: repository,
            privateKeyPath: "/tmp/key.pem",
            runnerName: "runner-1",
            extraLabels: extraLabels,
            runnerGroup: runnerGroup
        )
    }

    @Test func scriptExtractsCopiedTarballAndRegisters() {
        let script = GitHubProvisioner().script(config: config(repository: "repo"), host: .dotCom, runnerName: "runner-1-0a1b2", runnerToken: "token")
        #expect(script == [
            "rm -rf ~/actions-runner && mkdir ~/actions-runner",
            "tar xzf ~/actions-runner.tar.gz -C ~/actions-runner",
            "echo \"Runner extracted\"",
            "~/actions-runner/config.sh --url https://github.com/org/repo --name runner-1-0a1b2 --token token --ephemeral --unattended --replace --labels sand",
            "echo \"Runner configured, starting ~/actions-runner/run.sh\"",
            "~/actions-runner/run.sh"
        ])
    }

    @Test func scriptNeverDownloadsInGuest() {
        let joined = GitHubProvisioner().script(config: config(), host: .dotCom, runnerName: "runner-1", runnerToken: "token").joined(separator: "\n")
        #expect(!joined.contains("curl"))
        #expect(joined.contains("--url https://github.com/org --name"))
    }

    @Test func scriptWithExtraLabels() {
        let joined = GitHubProvisioner().script(config: config(extraLabels: ["fast", "arm64"]), host: .dotCom, runnerName: "runner-1", runnerToken: "token").joined(separator: "\n")
        #expect(joined.contains("--labels sand,fast,arm64"))
    }

    @Test func scriptRegistersIntoQuotedRunnerGroup() {
        let joined = GitHubProvisioner().script(config: config(runnerGroup: "Mac Fleet's"), host: .dotCom, runnerName: "runner-1", runnerToken: "token").joined(separator: "\n")
        #expect(joined.contains("--labels sand --runnergroup 'Mac Fleet'\\''s'"))
    }

    @Test func scriptOmitsRunnerGroupByDefault() {
        let joined = GitHubProvisioner().script(config: config(), host: .dotCom, runnerName: "runner-1", runnerToken: "token").joined(separator: "\n")
        #expect(!joined.contains("--runnergroup"))
    }

    @Test func uniqueRunnerNameAppendsHexSuffix() {
        let name = GitHubProvisioner.uniqueRunnerName(base: "runner-1")
        #expect(name.wholeMatch(of: /runner-1-[0-9a-f]{5}/) != nil)
    }

    @Test func assembledScriptsSkipTheExtract() {
        let provisioner = GitHubProvisioner()
        let token = provisioner.script(config: config(), host: .dotCom, runnerName: "runner-1-0a1b2", runnerToken: "token", assembled: true)
        #expect(token == provisioner.script(config: config(), host: .dotCom, runnerName: "runner-1-0a1b2", runnerToken: "token").dropFirst(3).map { $0 })
        #expect(!token.contains { $0.contains("tar xzf") || $0.contains("rm -rf") })
        #expect(provisioner.jitScript(encodedJITConfig: "jit", assembled: true) == ["~/actions-runner/run.sh --jitconfig 'jit'"])
        #expect(provisioner.jitScript(encodedJITConfig: "jit") == provisioner.extractCommands + ["~/actions-runner/run.sh --jitconfig 'jit'"])
    }
}
