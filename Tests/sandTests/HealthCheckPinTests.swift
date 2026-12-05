import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct HealthCheckPinTests {
    @Test func aWarmRunnersHealthCheckProbesWithThePinnedHostKeyAndLoginKey() async throws {
        let harness = try VerifyHarness()
        let guest = harness.guest
        let probes: @Sendable () -> [FakeGuest.Call] = {
            guest.sshCalls.filter { $0.arguments.last?.contains("__SAND_HEALTHCHECK_EXIT_CODE__") == true }
        }
        guest.onStart("run.sh") { _ in
            ProcessHandle(
                waitAsync: {
                    _ = try await eventually { probes().count >= 2 }
                    return succeeded()
                },
                terminate: {}
            )
        }
        let healthCheck = Config.HealthCheck(command: "echo healthy", interval: 0.01, delay: 0)
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto)), healthCheck: healthCheck)
        try await harness.runner(config).run()

        let seen = probes()
        #expect(seen.count >= 2)
        let files = VMSSHFiles(directory: try #require(harness.store).directory(vm: harness.vm))
        let pinned = SSHClient.pinnedOptions(SSHIdentity(vm: harness.vm, files: files))
        for probe in seen {
            #expect(VerifyHarness.optionsOf(probe) == pinned)
        }
        #expect(harness.log.lines(.error).isEmpty)
    }
}
