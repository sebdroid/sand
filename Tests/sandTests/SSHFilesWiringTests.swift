import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct SSHFilesWiringTests {
    @Test func runSetupHandsTheStoreToEveryWarmRunnerItsShutdownAndTheScheduler() async throws {
        let root = try TemporaryFolders.make("run")
        let key = root.appendingPathComponent("app.pem")
        try Data(testKeyPEM.utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: plain
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: run.sh } }
              - name: burst
                vm: { source: { type: oci, image: ghcr.io/acme/burst:latest } }
                warm: 0
                maxRunners: 2
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyPath: \(key.path), runnerName: burst } }
            """).path)
        let detector = GuestOSDetector(tartHome: root.appendingPathComponent("tart"))
        let store = SSHFileStore(root: root.appendingPathComponent("state/ssh"), owner: 4242)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: FakeVMHost(vmName: "unused", tracksClones: true),
            guestDetector: detector,
            stateDirectory: root.appendingPathComponent("state"),
            keys: try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: [], guest: { detector.guest(for: $0) })),
            demandSession: FakeGitHubSession(),
            sshFiles: store,
            logger: Logger(label: "test", minimumLevel: .critical)
        )
        defer { setup.close() }
        #expect(setup.runners.map(\.sshFiles) == [store])
        #expect(setup.warmSlots.map(\.coordinator.sshFiles) == [store])
        #expect(setup.scheduler?.sshFiles == store)
    }

    // A stop now names each warm VM it tells by the control's name, and the slot's coordinator still removes the VM's
    // SSH files after the tell.
    @Test func eachWarmSlotsControlIsNamedForItsVMAndItsCoordinatorHasTheStore() async throws {
        let root = try TemporaryFolders.make("run")
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: plain
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: run.sh } }
              - name: second
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: run.sh } }
            """).path)
        let detector = GuestOSDetector(tartHome: root.appendingPathComponent("tart"))
        let store = SSHFileStore(root: root.appendingPathComponent("state/ssh"), owner: 4242)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: FakeVMHost(vmName: "unused", tracksClones: true),
            guestDetector: detector,
            stateDirectory: root.appendingPathComponent("state"),
            keys: try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: [], guest: { detector.guest(for: $0) })),
            demandSession: FakeGitHubSession(),
            sshFiles: store,
            logger: Logger(label: "test", minimumLevel: .critical)
        )
        defer { setup.close() }
        #expect(setup.warmSlots.map(\.control.vm) == ["plain", "second"])
        #expect(setup.warmSlots.map(\.coordinator.sshFiles) == [store, store])
    }
}

@Suite(.removesTemporaryFolders)
struct SchedulerSSHFilesTests {
    @Test func anOnDemandVMGoesThroughTheGuestAgentAndItsFilesGoWithIt() async throws {
        let vm = "macos-27-od1"
        let store = SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: 4242)
        let f = try await SchedulerFixture(sshFiles: store)
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.listen(session: 1, vm: vm)
        #expect(f.log.entries.contains("tart exec \(vm)"))
        _ = try store.create(vm: vm)

        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(vm, "busy")
        f.demand.setJobs([])
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(vm, nil)
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: vm).path))
    }

    @Test func aRequiredVMThatCannotBeVerifiedBacksOffItsTypeOnceAndFreesItsSlot() async throws {
        let vm = "macos-27-od1"
        let store = SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: 4242)
        let yaml = """
            runnerTypes:
              - name: macos-27
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  ssh: { verify: required, agentTimeout: 1h }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            """ + "\n" + SchedulerFixture.defaultGitHub
        let f = try await SchedulerFixture(yaml: yaml, sshFiles: store)
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("the type to back off") { await f.scheduler.typeBackoffs[TypeKey.runnerType(0)]?.failures == 1 }
        try await f.waitForPhase(vm, nil)
        try await f.settlePolls()

        #expect(f.lines.count("VM \(vm): vm.ssh.verify is required, but the guest printed no ed25519 host key; not using this VM") == 1)
        let backoff = f.lines.lines.filter { $0.contains("[warning] sand.on-demand type macos-27 backs off") }
        #expect(backoff.count == 1)
        #expect(backoff.first?.contains("boot: the VM could not be verified: the guest printed no ed25519 host key") == true)
        #expect(await f.slots.holders().isEmpty)
        #expect(f.log.entries.contains("tart stop \(vm)"))
        #expect(f.log.entries.contains("tart delete \(vm)"))
        #expect(!f.host.isListed(vm))
        #expect(f.sessions.count == 0)
        #expect(f.host.callCount("uname -s") == 0)
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: vm).path))
    }

    // The guest agent must answer within agentTimeout too, in real seconds, so the limit leaves a busy machine room.
    @Test func aGuestWhoseSetupScriptHangsIsGivenUpAndItsSlotFreed() async throws {
        let vm = "macos-27-od1"
        let store = SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: 4242)
        let yaml = """
            runnerTypes:
              - name: macos-27
                vm:
                  source: { type: local, name: golden }
                  cache: { host: CACHE }
                  ssh: { verify: auto, agentTimeout: 10s }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            """ + "\n" + SchedulerFixture.defaultGitHub
        let f = try await SchedulerFixture(yaml: yaml, sshFiles: store)
        f.host.onTart("exec") { arguments in
            guard arguments.contains(GuestScripts.hostKey) else {
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("the type to back off") { await f.scheduler.typeBackoffs[TypeKey.runnerType(0)]?.failures == 1 }
        try await f.waitForPhase(vm, nil)
        try await f.settlePolls()

        #expect(f.lines.count("VM \(vm): the guest's SSH setup did not finish, so sand cannot tell which logins it accepts (the host key script did not finish within 10s); not using this VM") == 1)
        #expect(f.lines.lines.filter { $0.contains("skipped") }.isEmpty)
        #expect(await f.slots.holders().isEmpty)
        #expect(f.log.entries.contains("tart stop \(vm)"))
        #expect(f.log.entries.contains("tart delete \(vm)"))
        #expect(!f.host.isListed(vm))
        #expect(f.sessions.count == 0)
        #expect(!FileManager.default.fileExists(atPath: store.directory(vm: vm).path))
    }
}
