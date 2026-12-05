import Foundation
import Testing
@testable import sand

/// Each way the setup through the guest agent can fail, and the words its warning or error must carry.
enum SetupFault: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case noStore
    case silentAgent
    case noExecCommand
    case noSudo
    case keygenFails
    case noHostKeyPrinted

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
        }
        return harness
    }
}

@Suite(.removesTemporaryFolders)
struct VerifyFallbackTests {
    private func todaysCalls(_ harness: VerifyHarness) -> [[String]] {
        ["true", "echo pre", "run.sh", "echo post"].map { command in
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", "/bin/bash -lc '\(command)'"]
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
        #expect(warning.contains("VM \(harness.vm): host key pinning skipped because \(fault.reason)"))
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
        let reason = await earlyEndReason(harness.runner(config))

        #expect(reason == .stageFailed("ssh verify"))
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
