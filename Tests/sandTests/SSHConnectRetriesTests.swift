import Foundation
import Testing
@testable import sand

private let sshCheck = "-lc 'true'"

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct SSHConnectRetriesTests {
    private func loadSSH(_ sshBlock: String) throws -> Config.SSH {
        let yaml = """
        runnerTypes:
          - name: box
            vm:
              source:
                type: local
                name: my-vm
              ssh:
                user: admin
                password: admin
        \(sshBlock)
        script:
          - { name: slot, runnerType: box, run: "true" }
        """
        let url = try writeTempFile(contents: yaml)
        let config = try Config.load(path: url.path)
        return try #require(config.resolvedRunnerTypes.first?.vm?.ssh)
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

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.sshNotReady)")
        #expect(host.callCount(sshCheck) == 120)
        #expect(host.callCount("run-job") == 0)
    }

    @Test func sshWaitUsesAnExplicitLimit() async {
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in throw sshFailure(exitCode: 255) }
        host.onStart("run-job") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let ssh = Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 3)
        let runner = makeRunner(host: host, provisionerRun: "run-job", ssh: ssh)

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.sshNotReady)")
        #expect(host.callCount(sshCheck) == 3)
        #expect(host.callCount("run-job") == 0)
    }

    @Test func rejectedLoginWarnsOnceAndStopsAtTheLimit() async throws {
        let logPath = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in
            throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "admin@10.0.0.2: Permission denied (password).\n", command: ["ssh"])
        }
        let ssh = Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 3)
        let runner = makeRunner(host: host, provisionerRun: "run-job", ssh: ssh, logLevel: .warning, logSink: try LogFileSink(path: logPath))

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.sshNotReady)")
        #expect(host.callCount(sshCheck) == 3)
        let log = try String(contentsOfFile: logPath, encoding: .utf8)
        #expect(log.components(separatedBy: "SSH login rejected for admin@10.0.0.2").count - 1 == 1)
    }

    @Test(arguments: [
        (nil, "SSH not ready after 10 attempts ("),
        ("[]", "VM slot not running (missing) while waiting for SSH (attempt 1), so SSH is not ready"),
        (#"[{"Name":"slot","Running":false}]"#, "VM slot not running (stopped) after 5 checks while waiting for SSH, so SSH is not ready"),
    ] as [(String?, String)])
    func anSSHWaitThatEndsTheRunPromisesNoRestart(listed: String?, line: String) async throws {
        let logPath = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in throw sshFailure(exitCode: 255) }
        if let listed {
            host.answerTart("list") { _ in succeeded(listed) }
        }
        let ssh = Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 10)
        let runner = makeRunner(host: host, provisionerRun: "run-job", ssh: ssh, logLevel: .debug, logSink: try LogFileSink(path: logPath))

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.sshNotReady)")
        let log = try String(contentsOfFile: logPath, encoding: .utf8)
        #expect(log.components(separatedBy: line).count - 1 == 1, "\(log)")
        #expect(!log.contains("restarting"), "\(log)")
        #expect(!log.contains("scheduling restart"), "\(log)")
        #expect(!log.contains("restart scheduled"), "\(log)")
    }

    @Test(arguments: [nil, 1] as [Int?])
    func stopRunnersDuringTheSSHWaitCancelsTheSlotAndDeletesTheVM(stopAfter: Int?) async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onExec(sshCheck) { _ in throw sshFailure(exitCode: 255) }
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: logger)
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger)
        let control = RunnerControl()
        let ssh = Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 1_000_000)
        let runner = makeRunner(
            host: host, provisionerRun: "run-job", ssh: ssh,
            stopAfter: stopAfter, shutdownCoordinator: coordinator, control: control
        )
        let work = Task { try await runner.run() }
        while host.callCount(sshCheck) == 0 {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let deletesBeforeStop = host.callCount("tart delete")

        await Run.stopRunners(work, slots: [WarmSlot(control: control, coordinator: coordinator)])

        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(host.callCount("tart clone") == 1)
        #expect(host.callCount("tart delete") > deletesBeforeStop)
        #expect(host.callCount("run-job") == 0)
    }
}
