import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct HostKeyMismatchTests {
    private func hostKeyErrors(_ harness: VerifyHarness) -> [String] {
        harness.log.lines(.error).filter { $0.contains("host key verification failed") }
    }

    @Test(arguments: [Config.SSH.Verify.auto, .required])
    func aMismatchWhileWaitingForSSHEndsTheWarmVMAfterOneTry(verify: Config.SSH.Verify) async throws {
        let harness = try VerifyHarness()
        harness.guest.presentImpostor()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(verify)))

        let reason = await earlyEndReason(harness.runner(config))

        #expect(reason == .stageFailed("ssh verify"))
        #expect(harness.guest.sshCalls.count == 1)
        #expect(hostKeyErrors(harness).count == 1)
        #expect(harness.guest.events.suffix(2) == ["tart stop", "tart delete"])
    }

    @Test func aMismatchInPreRunIsNotRetried() async throws {
        let harness = try VerifyHarness()
        harness.guest.presentImpostor(fromConnection: 2)
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto)))

        let error = await #expect(throws: ProcessRunnerError.self) {
            try await harness.runner(config).run()
        }

        #expect(error.map(Runner.isHostKeyRejected) == true)
        #expect(harness.guest.events.filter { $0 == "ssh echo pre" }.count == 1)
        #expect(!harness.guest.events.contains("ssh start run.sh"))
        #expect(hostKeyErrors(harness).count == 1)
    }

    @Test func aMismatchInTheHealthCheckFailsItAtOnce() async throws {
        let harness = try VerifyHarness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.required)), healthCheck: Config.HealthCheck(command: "echo healthy", interval: 0.01, delay: 0))
        let lifecycle = harness.lifecycle(config)
        guard case .ready(_, _, let ssh) = try await lifecycle.boot(name: harness.vm, attachments: BootAttachments()) else {
            Issue.record("expected the VM to be ready")
            return
        }
        harness.guest.presentImpostor()
        let state = HealthCheckState()
        await lifecycle.startHealthCheck(name: harness.vm, state: state, identity: ssh.identity) { _ in }.value

        #expect(await state.failureMessage() == "host key verification failed")
        #expect(harness.guest.sshCalls.filter { $0.arguments.last?.contains("__SAND_HEALTHCHECK_EXIT_CODE__") == true }.count == 1)
        #expect(hostKeyErrors(harness).count == 1)
    }

    @Test func aMismatchFailsTheOnDemandVMOnce() async throws {
        let harness = try VerifyHarness(vm: "linux-od1")
        harness.guest.presentImpostor()
        let events = RecordedEvents()
        await harness.onDemandRunner(harness.githubConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto), guest: .linux)), events: events).run()

        #expect(events.failed == ["boot: the VM could not be verified: \(VMLifecycle.hostKeyRejection)"])
        #expect(harness.guest.sshCalls.count == 1)
    }

    @Test func aRejectedHostKeyIsNeverRetriedButARefusedConnectionStillIs() {
        let rejected = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: FakeGuest.hostKeyFailure, command: ["ssh"])
        let changed = ProcessRunnerError.failed(
            exitCode: 255,
            stdout: "",
            stderr: "@@@@@@@@@@@\nWARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nHost key verification failed.\n",
            command: ["scp"]
        )
        let refused = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "ssh: connect to host 10.0.0.2 port 22: Connection refused\n", command: ["ssh"])
        #expect(Runner.isHostKeyRejected(rejected))
        #expect(Runner.isHostKeyRejected(changed))
        #expect(!Runner.isHostKeyRejected(refused))
        #expect(!Runner.shouldRetrySSH(rejected))
        #expect(!Runner.shouldRetrySSH(changed))
        #expect(Runner.shouldRetrySSH(refused))
        #expect(!Runner.isHostKeyRejected(ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "Host key verification failed.", command: ["tart"])))
    }
}
