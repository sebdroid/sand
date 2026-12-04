import Testing
@testable import sand

private let sshCheck = "-lc 'true'"

@Suite(.timeLimit(.minutes(1)))
struct SSHConnectRetriesTests {
    private func loadSSH(_ sshBlock: String) throws -> Config.SSH {
        let yaml = """
        runners:
          - name: runner-1
            vm:
              source:
                type: local
                name: my-vm
              ssh:
                user: admin
                password: admin
        \(sshBlock)
            provisioner:
              type: script
              config:
                run: "true"
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        return try #require(config.runners.first?.vm.ssh)
    }

    @Test func unsetConnectMaxRetriesIsCapped() throws {
        let ssh = try loadSSH("")
        #expect(ssh.connectMaxRetries == nil)
        #expect(ssh.resolvedConnectMaxRetries == 120)
    }

    @Test func nullConnectMaxRetriesIsCapped() throws {
        let ssh = try loadSSH("        connectMaxRetries: null")
        #expect(ssh.resolvedConnectMaxRetries == 120)
    }

    @Test func explicitConnectMaxRetriesIsKept() throws {
        let ssh = try loadSSH("        connectMaxRetries: 5")
        #expect(ssh.resolvedConnectMaxRetries == 5)
    }

    @Test func standardSSHConfigIsCapped() {
        #expect(Config.SSH.standard.resolvedConnectMaxRetries == Config.SSH.defaultConnectMaxRetries)
    }

    @Test func sshWaitGivesUpAfter120AttemptsWhenUnset() async {
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in throw sshFailure(exitCode: 255) }
        host.onStart("run-job") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let runner = makeRunner(host: host, provisionerRun: "run-job")

        #expect(await earlyEndReason(runner) == .sshNotReady)
        #expect(host.callCount(sshCheck) == 120)
        #expect(host.callCount("run-job") == 0)
    }

    @Test func sshWaitUsesAnExplicitLimit() async {
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in throw sshFailure(exitCode: 255) }
        host.onStart("run-job") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let ssh = Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 3)
        let runner = makeRunner(host: host, provisionerRun: "run-job", ssh: ssh)

        #expect(await earlyEndReason(runner) == .sshNotReady)
        #expect(host.callCount(sshCheck) == 3)
        #expect(host.callCount("run-job") == 0)
    }
}
