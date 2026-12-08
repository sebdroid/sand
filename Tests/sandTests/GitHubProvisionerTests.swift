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
            labels: RunnerLabels(extraLabels: extraLabels ?? []),
            runnerGroup: runnerGroup
        )
    }

    private func configure(_ config: GitHubProvisionerConfig, runnerName: String = "runner-1") -> String {
        GitHubProvisioner().configureCommand(config: config, host: .dotCom, runnerName: runnerName)
    }

    @Test func configureCommandRegistersWithoutTheToken() {
        #expect(configure(config(repository: "repo"), runnerName: "runner-1-0a1b2")
            == "~/actions-runner/config.sh --url https://github.com/org/repo --name runner-1-0a1b2 --ephemeral --unattended --replace --labels sand")
    }

    @Test func scriptNeverDownloadsInGuest() {
        let joined = (GitHubProvisioner().extractCommands + [configure(config())]).joined(separator: "\n")
        #expect(!joined.contains("curl"))
        #expect(joined.contains("--url https://github.com/org --name"))
    }

    @Test func configureCommandWithExtraLabels() {
        #expect(configure(config(extraLabels: ["fast", "arm64"])).contains("--labels sand,fast,arm64"))
    }

    @Test func configureCommandRegistersIntoQuotedRunnerGroup() {
        #expect(configure(config(runnerGroup: "Mac Fleet's")).contains("--labels sand --runnergroup 'Mac Fleet'\\''s'"))
    }

    @Test func configureCommandOmitsRunnerGroupByDefault() {
        #expect(!configure(config()).contains("--runnergroup"))
    }

    @Test func uniqueRunnerNameAppendsHexSuffix() {
        let name = GitHubProvisioner.uniqueRunnerName(base: "runner-1")
        #expect(name.wholeMatch(of: /runner-1-[0-9a-f]{5}/) != nil)
    }

    @Test func theRegistrationIsReadFromStandardInputIntoTheRunnersVariable() {
        let jit = GitHubProvisioner.jitConfigInput("jit")
        #expect(jit.prelude == """
        IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG || { echo 'sand: secret ACTIONS_RUNNER_INPUT_JITCONFIG did not arrive on standard input' >&2; exit 1; }
        export ACTIONS_RUNNER_INPUT_JITCONFIG

        """)
        #expect(jit.standardInput == .data(Data("jit\n".utf8)))
        let token = GitHubProvisioner.tokenInput("token")
        #expect(token.prelude.contains("IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN || {"))
        #expect(token.prelude.hasSuffix("export ACTIONS_RUNNER_INPUT_TOKEN\n"))
        #expect(token.standardInput == .data(Data("token\n".utf8)))
    }
}
