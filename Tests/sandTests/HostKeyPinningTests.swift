import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct HostKeyPinningTests {
    private static func hostKeyExec(_ vm: String) -> [String] {
        ["exec", vm, "/bin/sh", "-c", GuestScripts.hostKey]
    }

    private static func loginKeyExec(_ vm: String, user: String = "admin") -> [String] {
        ["exec", "-i", vm, "/bin/sh", "-c", GuestScripts.loginKey, GuestScripts.loginKeyName, user]
    }

    private func pinnedOptions(_ harness: VerifyHarness) throws -> [String] {
        let files = VMSSHFiles(directory: try #require(harness.store).directory(vm: harness.vm))
        return SSHClient.pinnedOptions(SSHIdentity(vm: harness.vm, files: files))
    }

    @Test(arguments: [(GuestOS.macos, false), (.linux, false), (.macos, true), (.linux, true)], [Config.SSH.Verify.auto, .required])
    func warmRunnerPinsAHostKeyBeforeItsFirstSSHCall(_ setup: (guest: GuestOS, softnet: Bool), verify: Config.SSH.Verify) async throws {
        let harness = try VerifyHarness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(verify), guest: setup.guest, softnet: setup.softnet))
        try await harness.runner(config).run()

        let events = harness.guest.events
        let boot = try #require(events.firstIndex(of: "tart run"))
        #expect(Array(events[boot...]) == [
            "tart run",
            setup.softnet ? "tart ip agent" : "tart ip",
            "tart exec true",
            "tart exec host key",
            "tart exec login key",
            "ssh true",
            "ssh echo pre",
            "ssh start \(VerifyHarness.escaped(harness.scriptCommand))",
            "ssh echo post",
            "tart stop",
            "tart delete",
        ])
        #expect(harness.guest.execCalls.map(\.arguments) == [["exec", harness.vm, "true"], Self.hostKeyExec(harness.vm), Self.loginKeyExec(harness.vm)])
        #expect(harness.guest.passwordLoginIsOff)
        let pinned = try pinnedOptions(harness)
        #expect(harness.guest.sshCalls.count == 4)
        for call in harness.guest.sshCalls {
            #expect(VerifyHarness.optionsOf(call) == pinned)
            #expect(call.environment.isEmpty)
        }
    }

    @Test func pinnedOptionsCheckTheHostKeyAgainstTheVMsOwnFileAndLogInOnlyWithItsKey() {
        let files = VMSSHFiles(directory: URL(fileURLWithPath: "/state/ssh/42/macos-1"))
        let options = SSHClient.pinnedOptions(SSHIdentity(vm: "macos-1", files: files))
        #expect(options == [
            "-F", "none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "SendEnv=LANG LC_*",
            "-o", "PreferredAuthentications=publickey",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "PubkeyAuthentication=yes",
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "IdentityFile=/state/ssh/42/macos-1/id_ed25519",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=/state/ssh/42/macos-1/known_hosts",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "HostKeyAlias=sand-macos-1",
            "-o", "HostKeyAlgorithms=ssh-ed25519",
            "-o", "UpdateHostKeys=no",
            "-o", "CheckHostIP=no",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=6",
        ])
    }

    @Test func todaysOptionsAreUnchanged() {
        #expect(SSHClient.connectionOptions == [
            "-F", "none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "SendEnv=LANG LC_*",
            "-o", "PreferredAuthentications=password",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "PubkeyAuthentication=no",
            "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=6",
        ])
    }

    @Test func pathsThatSSHWouldReadAsTokensOrSeveralFilesAreEscaped() {
        #expect(SSHClient.configValue("/Users/a/known_hosts") == "/Users/a/known_hosts")
        #expect(SSHClient.configValue("/Users/100%/known_hosts") == "/Users/100%%/known_hosts")
        #expect(SSHClient.configValue("/Users/Jo Doe/known_hosts") == "\"/Users/Jo Doe/known_hosts\"")
    }

    @Test(arguments: [GuestOS.macos, .linux])
    func offMakesNoExecCallAndRunsTodaysCommands(guest: GuestOS) async throws {
        let harness = try VerifyHarness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.off), guest: guest))
        try await harness.runner(config).run()

        #expect(harness.guest.execCalls.isEmpty)
        let events = harness.guest.events
        let boot = try #require(events.firstIndex(of: "tart run"))
        #expect(Array(events[boot...]) == ["tart run", "tart ip", "ssh true", "ssh echo pre", "ssh start \(VerifyHarness.escaped(harness.scriptCommand))", "ssh echo post", "tart stop", "tart delete"])
        let expected = [
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", "/bin/bash -lc 'true'"],
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", "/bin/bash -lc 'echo pre'"],
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", VerifyHarness.remote(harness.scriptCommand)],
            ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.2", "/bin/bash -lc 'echo post'"],
        ]
        #expect(harness.guest.sshCalls.map { [$0.executable] + $0.arguments } == expected)
        for call in harness.guest.sshCalls {
            #expect(call.environment["SSH_ASKPASS_REQUIRE"] == "force")
            #expect(call.environment[SSHAskpass.passwordVariable] == "admin")
        }
        #expect(!FileManager.default.fileExists(atPath: try #require(harness.store).root.path))
    }

    @Test func onDemandRunnerPinsBeforePreRunTheRunnerCopyAndTheJob() async throws {
        let harness = try VerifyHarness(vm: "macos-27-od1")
        let events = RecordedEvents()
        let config = harness.githubConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto), guest: .macos))
        await harness.onDemandRunner(config, events: events).run()

        #expect(events.failed.isEmpty)
        #expect(events.sessionEnds == [0])
        let names = harness.guest.events
        let firstExec = try #require(names.firstIndex(of: "tart exec host key"))
        let firstSSH = try #require(names.firstIndex { $0.hasPrefix("ssh") || $0 == "scp" })
        #expect(firstExec < firstSSH)
        #expect(names.contains("scp"))
        #expect(names.contains { $0.hasPrefix("ssh start") })
        let pinned = try pinnedOptions(harness)
        #expect(harness.guest.sshCalls.count >= 4)
        for call in harness.guest.sshCalls {
            #expect(VerifyHarness.optionsOf(call) == pinned)
        }
    }

    @Test func healthCheckKeepsThePinWhenTheAddressChanges() async throws {
        let harness = try VerifyHarness()
        harness.guest.answerAddresses(["10.0.0.2", "10.0.0.7", "10.0.0.9"])
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto)), healthCheck: Config.HealthCheck(command: "echo healthy", interval: 0.01, delay: 0))
        let lifecycle = harness.lifecycle(config)
        guard case .ready(_, _, let ssh) = try await lifecycle.boot(name: harness.vm, attachments: BootAttachments()) else {
            Issue.record("expected the VM to be ready")
            return
        }
        let identity = try #require(ssh.identity)
        let state = HealthCheckState()
        let task = lifecycle.startHealthCheck(name: harness.vm, state: state, identity: identity) { _ in }
        try await waitUntil("two probes") {
            harness.guest.sshCalls.filter { $0.arguments.last?.contains("__SAND_HEALTHCHECK_EXIT_CODE__") == true }.count >= 2
        }
        task.cancel()
        await task.value
        let probes = harness.guest.sshCalls.filter { $0.arguments.last?.contains("__SAND_HEALTHCHECK_EXIT_CODE__") == true }
        #expect(Set(probes.map { $0.arguments[$0.arguments.count - 2] }).count >= 2)
        for probe in probes {
            #expect(VerifyHarness.optionsOf(probe) == SSHClient.pinnedOptions(identity))
        }
        #expect(await state.failureMessage() == nil)
    }

    @Test func knownHostsHoldsOnlyTheNewKeyInAFolderOnlyTheUserCanRead() async throws {
        let harness = try VerifyHarness()
        let lifecycle = harness.lifecycle(harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.required))))
        guard case .ready(_, _, let ssh) = try await lifecycle.boot(name: harness.vm, attachments: BootAttachments()) else {
            Issue.record("expected the VM to be ready")
            return
        }
        let identity = try #require(ssh.identity)
        let key = try #require(harness.guest.hostKey)
        #expect(try String(contentsOfFile: identity.knownHosts, encoding: .utf8) == "sand-\(harness.vm) \(key)\n")
        let store = try #require(harness.store)
        for folder in [store.root, store.processDirectory, store.directory(vm: harness.vm)] {
            let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            #expect(mode == 0o700, "\(folder.path)")
        }
        let fileMode = try FileManager.default.attributesOfItem(atPath: identity.knownHosts)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
    }

    @Test func theGuestScriptsAreTheSameTextForEveryVMAndConfig() async throws {
        for (vm, user, port) in [("a-1", "admin", 22), ("b; rm -rf /", "runner_2", 2222)] {
            let harness = try VerifyHarness(vm: vm)
            let ssh = Config.SSH(user: user, password: "pw'\"$(x)", port: port, verify: .required)
            _ = try await harness.lifecycle(harness.scriptConfig(vm: harness.vmConfig(ssh: ssh))).boot(name: vm, attachments: BootAttachments())
            let execs = harness.guest.execCalls
            #expect(execs.count == 3)
            #expect(execs[1].arguments == Self.hostKeyExec(vm))
            #expect(execs[1].standardInput == nil)
            #expect(execs[2].arguments == Self.loginKeyExec(vm, user: user))
            #expect(!GuestScripts.hostKey.contains(user) && !GuestScripts.loginKey.contains(user))
        }
    }
}
