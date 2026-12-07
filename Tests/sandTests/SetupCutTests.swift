import Foundation
import Testing
@testable import sand

/// One place a guest script can be cut: after its first `steps` steps, as `FakeGuest.steps(of:)` counts them.
struct SetupCut: Sendable, CustomTestStringConvertible {
    enum Script: String, Sendable {
        case hostKey = "host key"
        case loginKey = "login key"

        var text: String {
            self == .hostKey ? GuestScripts.hostKey : GuestScripts.loginKey
        }
    }

    let script: Script
    let steps: Int
    let end: FakeGuest.CutEnd

    var testDescription: String {
        "\(script.rawValue) after \(steps) of \(FakeGuest.steps(of: script.text).count)\(end == .exitsZero ? ", exit 0" : "")"
    }

    static func everyStep(_ script: Script) -> [SetupCut] {
        let count = FakeGuest.steps(of: script.text).count
        let cuts = (0...count).map { SetupCut(script: script, steps: $0, end: .endsWithoutResult) }
        // The host key script prints the key last, so a clean exit without it is a known failure there.
        guard script == .loginKey else {
            return cuts
        }
        return cuts + (0..<count).map { SetupCut(script: script, steps: $0, end: .exitsZero) }
    }

    /// Cut, and left hanging, right after the first step that contains `marker`.
    static func hanging(_ script: Script, after marker: String) -> SetupCut {
        let index = FakeGuest.steps(of: script.text).firstIndex { $0.contains(marker) && !$0.contains("rm -f") } ?? 0
        return SetupCut(script: script, steps: index + 1, end: .hangs)
    }

    static let hangs = [hanging(.hostKey, after: "ssh-keygen"), hanging(.loginKey, after: GuestScripts.dropIn)]

    func harness() throws -> VerifyHarness {
        let harness = try VerifyHarness()
        apply(to: harness.guest)
        return harness
    }

    func apply(to guest: FakeGuest) {
        switch script {
        case .hostKey:
            guest.hostKeyStep = .cut(steps: steps, end)
        case .loginKey:
            guest.loginKeyStep = .cut(steps: steps, end)
        }
    }

    var reason: String {
        switch end {
        case .hangs:
            return "the \(script.rawValue) script did not finish within 1s"
        case .endsWithoutResult:
            return "tart exec ended without the \(script.rawValue) script's own result"
        case .exitsZero:
            return "the \(script.rawValue) script exited without saying it finished"
        }
    }
}

@Suite(.removesTemporaryFolders)
struct SetupCutTests {
    private static let gaveUp = "the guest's SSH setup did not finish, so sand cannot tell which logins it accepts"

    @Test(arguments: SetupCut.everyStep(.hostKey) + SetupCut.everyStep(.loginKey))
    func aCutAtAnyStepLeavesAHostKeyAndALoginAndSandGivesTheVMUp(cut: SetupCut) async throws {
        let harness = try cut.harness()
        let store = try #require(harness.store)
        let setup = GuestSSHSetup(
            tart: harness.tart,
            ssh: harness.ssh(.auto, agentTimeout: "1h"),
            image: "golden-image",
            files: store,
            pollInterval: 0.001,
            logger: harness.log.logger()
        )
        let outcome = try await setup.run(vm: harness.vm)

        #expect(harness.guest.hostKey != nil)
        #expect(!harness.guest.passwordLoginIsOff || !harness.guest.authorizedKeys.isEmpty)
        guard case .failed(let reason) = outcome else {
            Issue.record("expected the setup to give the VM up, got \(outcome)")
            return
        }
        #expect(reason.hasPrefix(cut.reason))
        let errors = harness.log.lines(.error)
        #expect(errors.count == 1)
        #expect(errors.first?.contains("VM \(harness.vm): \(Self.gaveUp) (\(cut.reason)") == true)
        #expect(errors.first?.hasSuffix("; not using this VM") == true)
        #expect(harness.log.lines(.warning).filter { $0.contains("skipped") }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: harness.vm).path))
    }

    @Test(arguments: SetupCut.hangs, [Config.SSH.Verify.auto, .required])
    func aWarmVMWhoseSetupHangsIsRemovedWithOneErrorAndNoSSH(cut: SetupCut, verify: Config.SSH.Verify) async throws {
        let harness = try cut.harness()
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(verify, agentTimeout: "1s"), guest: .macos))
        let failure = await firstFailure(harness.runner(config))

        #expect(failure?.hasPrefix("boot: the VM could not be verified: ") == true)
        let errors = harness.log.lines(.error).filter { $0.contains(Self.gaveUp) }
        #expect(errors.count == 1)
        #expect(errors.first?.contains("VM \(harness.vm): \(Self.gaveUp) (\(cut.reason)); not using this VM") == true)
        #expect(harness.log.lines(.warning).filter { $0.contains("skipped") }.isEmpty)
        #expect(harness.guest.sshCalls.isEmpty)
        #expect(harness.guest.events.suffix(2) == ["tart stop", "tart delete"])
        #expect(!harness.guest.isListed(harness.vm))
    }

    @Test(arguments: SetupCut.hangs, [Config.SSH.Verify.auto, .required])
    func anOnDemandVMWhoseSetupHangsFailsOnceForTheTypeBackoff(cut: SetupCut, verify: Config.SSH.Verify) async throws {
        let harness = try cut.harness()
        let events = RecordedEvents()
        let config = harness.githubConfig(vm: harness.vmConfig(ssh: harness.ssh(verify, agentTimeout: "1s"), guest: .macos))
        await harness.onDemandRunner(config, events: events).run()

        #expect(events.failed == ["boot: the VM could not be verified: \(cut.reason)"])
        #expect(events.sessionEnds.isEmpty)
        #expect(harness.guest.sshCalls.isEmpty)
        #expect(harness.log.lines(.error).filter { $0.contains(Self.gaveUp) }.count == 1)
    }

    @Test func aSetupCutOnEveryBootBacksOffWithOneLinePerTry() async throws {
        let harness = try VerifyHarness()
        let cut = SetupCut(script: .loginKey, steps: FakeGuest.steps(of: GuestScripts.loginKey).count, end: .endsWithoutResult)
        cut.apply(to: harness.guest)
        let config = harness.scriptConfig(vm: harness.vmConfig(ssh: harness.ssh(.auto, agentTimeout: "1h"), guest: .macos), stopAfter: nil)
        let runner = harness.runner(config, restartBackoff: RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.004, multiplier: 2))
        let run = Task { try await runner.run() }
        defer { run.cancel() }
        try await waitUntil("four boots given up") {
            harness.log.lines(.error).filter { $0.contains(Self.gaveUp) }.count >= 4
        }
        run.cancel()
        _ = await run.result

        let tries = harness.log.lines(.error).filter { $0.contains(Self.gaveUp) }
        #expect(tries.allSatisfy { $0.contains("(\(cut.reason)") })
        // The boot under way when the run was cancelled may not have reached the setup.
        let clones = harness.guest.events.filter { $0 == "tart clone" }.count
        #expect(clones == tries.count || clones == tries.count + 1)
        let scheduled = harness.log.lines(.warning).filter { $0.contains("restart scheduled") }
        #expect(scheduled.count == tries.count)
        #expect(scheduled.allSatisfy { $0.contains("(ssh verify failed)") })
        let delays = scheduled.prefix(4).map { $0.components(separatedBy: "restart scheduled in ").last?.components(separatedBy: "s ").first }
        #expect(delays == ["0.001", "0.002", "0.004", "0.004"])
        #expect(harness.guest.sshCalls.isEmpty)
        #expect(harness.log.lines(.warning).filter { $0.contains("skipped") }.isEmpty)
    }

    @Test func aHostKeyScriptWhoseRestartFailsIsGivenUpUnderAuto() async throws {
        let harness = try VerifyHarness()
        harness.guest.hostKeyStep = .restartFails
        try await expectGivenUp(harness, "the guest's sshd did not restart after the host key changed, so it may be stopped")
    }

    @Test func aLoginKeyScriptWhoseUndoFailsIsGivenUpUnderAuto() async throws {
        let harness = try VerifyHarness()
        harness.guest.loginKeyStep = .undoFails
        try await expectGivenUp(harness, "tart exec ended without the login key script's own result")
        #expect(harness.guest.passwordLoginIsOff)
    }

    private func expectGivenUp(_ harness: VerifyHarness, _ expected: String) async throws {
        let setup = GuestSSHSetup(
            tart: harness.tart,
            ssh: harness.ssh(.auto, agentTimeout: "1h"),
            image: "golden-image",
            files: harness.store,
            pollInterval: 0.001,
            logger: harness.log.logger()
        )
        let outcome = try await setup.run(vm: harness.vm)

        guard case .failed(let reason) = outcome else {
            Issue.record("expected the setup to give the VM up, got \(outcome)")
            return
        }
        #expect(reason.hasPrefix(expected))
        #expect(harness.log.lines(.error).count == 1)
        #expect(harness.log.lines(.error).first?.contains("\(Self.gaveUp) (\(expected)") == true)
        #expect(harness.log.lines(.warning).filter { $0.contains("skipped") }.isEmpty)
    }
}

/// The order of the guest scripts' steps, checked against the fake's step model with the scripts changed the ways that
/// would break it.
struct GuestScriptOrderTests {
    private static let key = FakeGuest.newKeyLine()

    private func exitCode(_ body: () throws -> String) -> Int32? {
        do {
            _ = try body()
            return nil
        } catch let ProcessRunnerError.failed(code, _, _, _) {
            return code
        } catch {
            return nil
        }
    }

    private func hostKeyAfterEachStep(_ script: String) throws -> [String?] {
        try (0...FakeGuest.steps(of: script).count).map { count in
            let guest = FakeGuest(vm: "vm")
            _ = try guest.run(script, loginKey: nil, steps: count)
            return guest.hostKey
        }
    }

    private func moving(_ marker: String, before other: String, in script: String, _ change: (String) -> String = { $0 }) -> String {
        var lines = script.components(separatedBy: "\n")
        let line = lines.remove(at: lines.firstIndex { $0.contains(marker) }!)
        lines.insert(change(line), at: lines.firstIndex { $0.contains(other) }!)
        return lines.joined(separator: "\n")
    }

    @Test func theHostKeyScriptLeavesAHostKeyAfterEveryStep() throws {
        #expect(try hostKeyAfterEachStep(GuestScripts.hostKey).allSatisfy { $0 != nil })
    }

    @Test func removingTheOtherKeysBeforeTheMoveWouldLeaveNoHostKey() throws {
        let findFirst = moving("-delete", before: "mv -f", in: GuestScripts.hostKey) {
            $0.replacingOccurrences(of: " ! -name ssh_host_ed25519_key ! -name ssh_host_ed25519_key.pub", with: "")
        }
        #expect(try hostKeyAfterEachStep(findFirst).contains { $0 == nil })
        let rmFirst = moving("-delete", before: "mv -f", in: GuestScripts.hostKey) { _ in "sudo -n rm -f /etc/ssh/ssh_host_* || exit 91" }
        #expect(try hostKeyAfterEachStep(rmFirst).contains { $0 == nil })
    }

    @Test func anUndoThatFailsEndsWithACodeSandDoesNotFallBackFrom() throws {
        let guest = FakeGuest(vm: "vm")
        guest.loginKeyStep = .undoFails
        #expect(exitCode { try guest.run(GuestScripts.loginKey, loginKey: Self.key) } == 1)

        let unhardened = GuestScripts.loginKey.replacingOccurrences(of: ">/dev/null 2>&1 || exit 1", with: ">/dev/null 2>&1")
        let other = FakeGuest(vm: "vm")
        other.loginKeyStep = .undoFails
        #expect(exitCode { try other.run(unhardened, loginKey: Self.key) } == GuestScripts.dropInIgnoredExit)
        #expect(other.passwordLoginIsOff)
    }

    @Test func anImageThatRefusesKeysStopsTheScriptBeforePasswordLoginGoesOff() throws {
        let guest = FakeGuest(vm: "vm")
        guest.loginKeyStep = .keyLoginOff
        #expect(exitCode { try guest.run(GuestScripts.loginKey, loginKey: Self.key) } == GuestScripts.keyLoginOffExit)
        #expect(!guest.passwordLoginIsOff)

        let unchecked = GuestScripts.loginKey.components(separatedBy: "\n").filter { !$0.contains("pubkeyauthentication") }.joined(separator: "\n")
        let other = FakeGuest(vm: "vm")
        other.loginKeyStep = .keyLoginOff
        _ = try other.run(unchecked, loginKey: Self.key)
        #expect(other.passwordLoginIsOff)
    }

    // A cut in the middle of a write straight into sshd_config.d could leave a file sshd cannot parse, and on macOS
    // that ends every connection.
    @Test func theDropInIsWrittenElsewhereAndMovedIntoPlace() {
        let steps = FakeGuest.steps(of: GuestScripts.loginKey)
        #expect(!steps.contains { $0.contains("> \(GuestScripts.dropIn)") })
        #expect(steps.contains { $0.contains("> \(GuestScripts.stagedDropIn)") })
        #expect(steps.contains { $0.hasPrefix("sudo -n mv -f \(GuestScripts.stagedDropIn) \(GuestScripts.dropIn) ") })
    }

    @Test func theLoginKeyScriptPrintsItsMarkerLast() throws {
        let guest = FakeGuest(vm: "vm")
        let output = try guest.run(GuestScripts.loginKey, loginKey: Self.key)
        #expect(output == GuestScripts.loginKeyDone + "\n")
        #expect(guest.passwordLoginIsOff)
        #expect(guest.authorizedKeys == [Self.key])
    }
}
