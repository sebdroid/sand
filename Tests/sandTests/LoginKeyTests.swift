import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct LoginKeyTests {
    private static func base64Body(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.map(String.init)
    }

    @Test func sshKeygenReadsTheGeneratedKeyAndDerivesTheSamePublicKey() async throws {
        let key = SSHLoginKey.generate()
        let files = try SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: getpid()).create(vm: "vm1")
        try files.write(Data(key.privateKeyFile.utf8), to: files.privateKey)
        #expect(try FileManager.default.attributesOfItem(atPath: files.privateKey.path)[.posixPermissions] as? Int == 0o600)

        let derived = try await SystemProcessRunner().run(executable: "/usr/bin/ssh-keygen", arguments: ["-y", "-f", files.privateKey.path], wait: true)
        #expect(derived?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == key.publicLine)
        #expect(SSHPublicKey.ed25519Line(in: key.publicLine) == key.publicLine)
        #expect(FakeGuest.publicLine(ofPrivateKey: key.privateKeyFile) == key.publicLine)
    }

    @Test func everyVMGetsAKeyOfItsOwn() {
        let keys = (0..<3).map { _ in SSHLoginKey.generate() }
        #expect(Set(keys.map(\.publicLine)).count == 3)
        #expect(Set(keys.map(\.privateKeyFile)).count == 3)
    }

    @Test func theKeysNeverAppearInAnArgumentTheEnvironmentOrTheLog() async throws {
        let harness = try VerifyHarness(vm: "macos-27-od1")
        let events = RecordedEvents()
        await harness.onDemandRunner(harness.githubConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto), guest: .macos)), events: events).run()
        #expect(events.sessionEnds == [0])

        let privateKey = try #require(harness.guest.privateKeysSeen.first)
        let publicKey = try #require(harness.guest.authorizedKeys.first)
        let publicBody = String(publicKey.dropFirst("ssh-ed25519 ".count))
        let secrets = Self.base64Body(privateKey) + [publicBody]
        #expect(secrets.count > 2)
        let logLines = harness.log.lines
        #expect(logLines.count > 20)
        for call in harness.guest.calls {
            for secret in secrets {
                #expect(!call.arguments.contains { $0.contains(secret) }, "\(call.executable) \(call.arguments.prefix(3))")
                #expect(!call.environment.values.contains { $0.contains(secret) })
            }
        }
        for line in logLines {
            for secret in secrets {
                #expect(!line.contains(secret), "\(line)")
            }
        }
        let carriers = harness.guest.calls.filter { call in
            guard case .data(let data)? = call.standardInput else {
                return false
            }
            return String(decoding: data, as: UTF8.self).contains(publicBody)
        }
        #expect(carriers.map(\.arguments) == [["exec", "-i", harness.vm, "/bin/sh", "-c", GuestScripts.loginKey, GuestScripts.loginKeyName, "admin"]])
        #expect(carriers.first?.standardInput == .data(Data((publicKey + "\n").utf8)))
        #expect(!harness.guest.calls.contains { call in
            guard case .data(let data)? = call.standardInput else {
                return false
            }
            return secrets.dropLast().contains { String(decoding: data, as: UTF8.self).contains($0) }
        })
    }

    @Test func noPasswordIsSentOnceTheLoginKeyIsInPlace() async throws {
        let harness = try VerifyHarness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.required, password: "")))
        try await harness.runner(config).run()
        #expect(harness.guest.sshCalls.count == 4)
        #expect(harness.guest.calls.allSatisfy { $0.environment[SSHAskpass.passwordVariable] == nil && $0.environment["SSH_ASKPASS"] == nil })
    }

    @Test func theKeyPairGoesWithTheVM() async throws {
        let harness = try VerifyHarness()
        let store = try #require(harness.store)
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto)))
        try await harness.runner(config).run()
        #expect(!harness.guest.privateKeysSeen.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: harness.vm).path))
    }

    @Test func aPasswordLoginAfterTheSetupIsRefused() async throws {
        let harness = try VerifyHarness()
        let lifecycle = harness.lifecycle(harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto))))
        guard case .ready(_, _, var ssh) = try await lifecycle.boot(name: harness.vm, attachments: BootAttachments()) else {
            Issue.record("expected the VM to be ready")
            return
        }
        ssh.identity = nil
        await #expect(throws: ProcessRunnerError.self) {
            try await ssh.checkConnection()
        }
    }
}

@Suite(.removesTemporaryFolders)
struct LoginKeyConfigTests {
    private func issues(user: String = "admin", password: String = "admin", verify: Config.SSH.Verify?) -> [String] {
        var found: [ConfigValidationIssue] = []
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil,
            mounts: [],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: Config.SSH(user: user, password: password, port: 22, verify: verify)
        )
        ConfigValidator().validateVM(vm, issues: &found)
        return found.filter { $0.severity == .error }.map(\.message)
    }

    @Test func anEmptyPasswordIsAllowedOnlyWhenVerifyIsRequired() {
        #expect(issues(password: "", verify: .required).isEmpty)
        for verify in [Config.SSH.Verify.auto, .off, nil] {
            #expect(issues(password: "", verify: verify) == ["vm.ssh.password must not be empty unless vm.ssh.verify is required."])
        }
    }

    @Test(arguments: ["admin", "runner_2", "_ci", "first.last", "a-b"])
    func plainUserNamesAreAccepted(user: String) {
        #expect(issues(user: user, verify: .auto).isEmpty)
    }

    @Test(arguments: ["2admin", "-x", "dom\\user", "a b", "o'brien", "$(id)", "ádmin"])
    func userNamesTheGuestWouldReadAsSomethingElseNeedVerifyOff(user: String) {
        for verify in [Config.SSH.Verify.auto, .required] {
            let found = issues(user: user, verify: verify)
            #expect(found.count == 1)
            #expect(found.first?.hasPrefix("vm.ssh.user '\(user)' may hold only letters, digits") == true)
        }
        #expect(issues(user: user, verify: .off).isEmpty)
    }
}
