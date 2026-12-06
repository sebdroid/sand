import Foundation
import Testing
@testable import sand

/// Each way the setup through the guest agent can fail and leave the guest's logins as they were, and the words its
/// warning or error must carry.
enum SetupFault: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case noStore
    case silentAgent
    case noExecCommand
    case noSudo
    case keygenFails
    case noHostKeyPrinted
    case loginNoSudo
    case authorizedKeysFails
    case keyLoginOff
    case dropInFails
    case dropInIgnored

    var testDescription: String { rawValue }

    var reason: String {
        switch self {
        case .noStore:
            return "sand has no folder for the VM's SSH files"
        case .silentAgent:
            return "the Tart guest agent did not answer within 1s"
        case .noExecCommand:
            return "this Tart has no exec command"
        case .noSudo:
            return "the guest agent's user cannot run sudo without a password"
        case .keygenFails:
            return "the guest could not make a new host key"
        case .noHostKeyPrinted:
            return "the guest printed no ed25519 host key"
        case .loginNoSudo:
            return "the guest agent's user cannot run sudo without a password"
        case .authorizedKeysFails:
            return "the guest could not add the login key to the authorized_keys of admin"
        case .keyLoginOff:
            return "the guest's sshd would not accept a login key from ~/.ssh/authorized_keys for admin"
        case .dropInFails:
            return "the guest could not write /etc/ssh/sshd_config.d/00-sand.conf and restart sshd"
        case .dropInIgnored:
            return "the guest's sshd does not apply /etc/ssh/sshd_config.d/00-sand.conf, so password login would stay on"
        }
    }

    func harness() throws -> VerifyHarness {
        let harness = try VerifyHarness(withStore: self != .noStore)
        switch self {
        case .noStore:
            break
        case .silentAgent:
            harness.guest.agent = .silent
        case .noExecCommand:
            harness.guest.agent = .noExecCommand
        case .noSudo:
            harness.guest.hostKeyStep = .noSudo
        case .keygenFails:
            harness.guest.hostKeyStep = .keygenFails
        case .noHostKeyPrinted:
            harness.guest.hostKeyStep = .printsNothing
        case .loginNoSudo:
            harness.guest.loginKeyStep = .noSudo
        case .authorizedKeysFails:
            harness.guest.loginKeyStep = .authorizedKeysFails
        case .keyLoginOff:
            harness.guest.loginKeyStep = .keyLoginOff
        case .dropInFails:
            harness.guest.loginKeyStep = .dropInFails
        case .dropInIgnored:
            harness.guest.loginKeyStep = .dropInIgnored
        }
        return harness
    }
}

@Suite(.removesTemporaryFolders)
struct VerifyFallbackTests {
    private func todaysCalls(_ harness: VerifyHarness) -> [[String]] {
        ["true", "echo pre", harness.scriptCommand, "echo post"].map { command in
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", VerifyHarness.remote(command)]
        }
    }

    @Test(arguments: SetupFault.allCases)
    func autoWarnsOnceAndRunsTheVMAsToday(fault: SetupFault) async throws {
        let harness = try fault.harness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto, agentTimeout: "1s"), guest: .macos))
        try await harness.runner(config).run()

        let warnings = harness.log.lines(.warning).filter { $0.contains("skipped") }
        #expect(warnings.count == 1)
        let warning = try #require(warnings.first)
        #expect(warning.contains("VM \(harness.vm): host key pinning and the login key skipped because \(fault.reason)"))
        #expect(warning.contains("using password login without a host key check"))
        if fault == .silentAgent {
            #expect(warning.contains("golden-image"))
        }
        #expect(harness.log.lines(.error).isEmpty)
        #expect(harness.guest.sshCalls.map { [$0.executable] + $0.arguments } == todaysCalls(harness))
        for call in harness.guest.sshCalls {
            #expect(call.environment[SSHAskpass.passwordVariable] == "admin")
        }
        if let store = harness.store {
            #expect(!FileManager.default.fileExists(atPath: store.directory(vm: harness.vm).path))
        }
    }

    @Test(arguments: SetupFault.allCases)
    func requiredFailsTheWarmVMWithOneErrorAndNoSSH(fault: SetupFault) async throws {
        let harness = try fault.harness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.required, agentTimeout: "1s"), guest: .linux))
        let failure = await firstFailure(harness.runner(config))

        #expect(failure?.hasPrefix("boot: the VM could not be verified: ") == true)
        let errors = harness.log.lines(.error).filter { $0.contains("vm.ssh.verify is required") }
        #expect(errors.count == 1)
        #expect(errors.first?.contains("VM \(harness.vm): vm.ssh.verify is required, but \(fault.reason)") == true)
        #expect(harness.guest.sshCalls.isEmpty)
        #expect(harness.guest.events.suffix(2) == ["tart stop", "tart delete"])
        #expect(!harness.guest.isListed(harness.vm))
    }

    @Test(arguments: SetupFault.allCases)
    func requiredFailsTheOnDemandVMOnceForTheTypeBackoff(fault: SetupFault) async throws {
        let harness = try fault.harness()
        let events = RecordedEvents()
        let config = harness.githubConfig(vm: harness.vmConfig(ssh: harness.ssh(.required, agentTimeout: "1s"), guest: .macos))
        await harness.onDemandRunner(config, events: events).run()

        #expect(events.failed.count == 1)
        #expect(events.failed.first?.hasPrefix("boot: the VM could not be verified: \(fault.reason)") == true)
        #expect(events.sessionEnds.isEmpty)
        #expect(harness.guest.sshCalls.isEmpty)
        #expect(harness.log.lines(.error).filter { $0.contains("vm.ssh.verify is required") }.count == 1)
    }

    @Test(arguments: [SetupFault.loginNoSudo, .authorizedKeysFails, .keyLoginOff, .dropInFails, .dropInIgnored])
    func aSetupThatFailsAfterItMadeTheVMsFilesRemovesThemAtOnce(fault: SetupFault) async throws {
        let harness = try fault.harness()
        let store = try #require(harness.store)
        let outcome = try await setup(harness, store: store).run(vm: harness.vm)
        guard case .skipped(let reason) = outcome else {
            Issue.record("expected the setup to fall back, got \(outcome)")
            return
        }
        #expect(reason.hasPrefix(fault.reason))
        #expect(!harness.guest.passwordLoginIsOff)
        #expect(harness.log.lines.contains { $0.contains("pinned a new host key") })
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: harness.vm).path))
    }

    @Test func filesSandCannotWriteAreRemovedWithTheirFolder() async throws {
        let base = try TemporaryFolders.make("long")
        var root = base
        let process = "/\(getpid())"
        while root.path.count + process.count + 1 + 255 < Self.longFolder {
            root.appendPathComponent(String(repeating: "d", count: 200), isDirectory: true)
        }
        let vm = String(repeating: "v", count: Self.longFolder - root.path.count - process.count - 1)
        let harness = try VerifyHarness(vm: vm)
        let store = SSHFileStore(root: root, owner: getpid())
        #expect(store.directory(vm: vm).path.count == Self.longFolder)

        let outcome = try await setup(harness, store: store).run(vm: vm)
        guard case .skipped(let reason) = outcome else {
            Issue.record("expected the setup to fall back, got \(outcome)")
            return
        }
        #expect(reason.hasPrefix("sand cannot keep the VM's SSH files"))
        #expect(FileManager.default.fileExists(atPath: store.processDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: vm).path))
    }

    // A folder this long can be made, but a file in it is past PATH_MAX, so writing the known-hosts file fails.
    private static let longFolder = 1015

    private func setup(_ harness: VerifyHarness, store: SSHFileStore) -> GuestSSHSetup {
        GuestSSHSetup(
            tart: harness.tart,
            ssh: harness.ssh(.auto, agentTimeout: "1s"),
            image: "golden-image",
            files: store,
            pollInterval: 0.001,
            logger: harness.log.logger()
        )
    }

    // sshd -T without -C prints the global settings and skips Match blocks, so a Match User block that turns
    // passwords back on for the SSH user would pass unseen.
    @Test func everySSHDCheckAppliesMatchBlocksForTheSSHUser() {
        let checks = GuestScripts.loginKey.components(separatedBy: "\n").filter { $0.contains("sshd -T") }
        #expect(checks.count == 2)
        #expect(checks.allSatisfy { $0.contains(#"=$(sudo -n /usr/sbin/sshd -T -C "user=$1,host=sand,addr=192.0.2.1" 2>/dev/null)"#) })
    }

    @Test func agentThatAnswersLateIsWaitedFor() async throws {
        let harness = try VerifyHarness()
        harness.guest.agent = .answers(afterPolls: 5)
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.required)))
        try await harness.runner(config).run()
        #expect(harness.guest.events.filter { $0 == "tart exec true" }.count == 6)
        #expect(harness.guest.sshCalls.count == 4)
        #expect(harness.log.lines(.warning).filter { $0.contains("skipped") }.isEmpty)
    }
}
