import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.timeLimit(.minutes(1)))
struct DestroyTests {
    private static let od1 = "macos-27-od1"
    private static let warmEntry = """
        runners:
          - name: warm
            vm: { source: { type: local, name: golden } }
            provisioner:
              type: github
              config: { appId: 1, organization: ios, privateKeyPath: /dev/null, runnerName: warm }
        """

    private final class Setup: Sendable {
        let log = EventLog()
        let host: FakeVMHost
        let tart: Tart
        let registrations: FakeRegistrations
        let directory: URL
        let made = Mutex(false)

        init() async throws {
            host = FakeVMHost(vmName: "unused", tracksClones: true, log: log)
            tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
            registrations = FakeRegistrations(log: log)
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("destroy-\(UUID().uuidString)").appendingPathComponent("sand")
            try await tart.clone(source: "golden", name: "warm")
        }

        func runVM(_ name: String) async throws {
            try await tart.clone(source: "golden", name: name)
            _ = try tart.run(name: name)
        }

        func writeState(_ state: OnDemandState) throws {
            try OnDemandStateStore.open(directory: directory).write(state)
        }

        func destroy(_ yaml: String = DestroyTests.warmEntry, validationErrors: [String] = []) async throws {
            let config = try Config.load(path: writeTempFile(contents: yaml).path)
            try await Destroy.destroy(
                config: config,
                validationErrors: validationErrors,
                tart: tart,
                stateDirectory: directory,
                registrations: {
                    self.made.withLock { $0 = true }
                    return self.registrations
                },
                logger: Logger(label: "test", minimumLevel: .critical)
            )
        }

        func index(_ event: String) throws -> Int {
            try #require(log.first(event), "no event \(event) in \(log.entries)")
        }
    }

    @Test func withNoStateFileItDestroysWarmVMsAsTodayAndCreatesNothing() async throws {
        let s = try await Setup()

        try await s.destroy()

        #expect(!s.host.isListed("warm"))
        #expect(!FileManager.default.fileExists(atPath: s.directory.path))
        #expect(!s.made.withLock { $0 })
    }

    @Test func itDeletesARecordedRegistrationBeforeTheVMAndDropsTheRecord() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))

        try await s.destroy()

        #expect(try s.index("DELETE 42") < s.index("tart stop \(Self.od1)"))
        #expect(!s.host.isListed(Self.od1) && !s.host.isListed("warm"))
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.directory)?.runners.isEmpty == true)
    }

    @Test func withTheLockHeldElsewhereItDestroysWarmVMsAndExitsOne() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        let holder = try OnDemandStateStore.open(directory: s.directory)
        try holder.write(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .runLocked(pid: getpid()))
        #expect(String(describing: error!) == "sand run (pid \(getpid())) is using these runners; stop it first")
        #expect(!s.host.isListed("warm"))
        #expect(s.host.isRunning(Self.od1))
        #expect(s.log.count("DELETE") == 0)
        _ = holder
    }

    @Test func withAValidationErrorItStillHandlesRecordsButLeavesWarmVMs() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        let yaml = Self.warmEntry + """

              - name: ""
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: "true" } }
            """
        let errors = ConfigValidator().validate(try Config.load(path: writeTempFile(contents: yaml).path)).filter { $0.severity == .error }.map(\.message)
        #expect(!errors.isEmpty)

        await #expect(throws: CommandFailure(problems: errors)) { try await s.destroy(yaml, validationErrors: errors) }

        #expect(try s.index("DELETE 42") < s.index("tart stop \(Self.od1)"))
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.directory)?.runners.isEmpty == true)
        #expect(s.host.isListed("warm"))
    }

    @Test func aRecentCloningRecordWhoseVMIsMissingStaysForALaterDestroy() async throws {
        let s = try await Setup()
        let now = Date()
        var recent = SchedulerFixture.record(Self.od1, runnerName: nil, runnerId: nil, phase: "cloning")
        recent.phaseSince = now.addingTimeInterval(-60)
        var old = SchedulerFixture.record("macos-27-od2", runnerName: nil, runnerId: nil, phase: "cloning")
        old.phaseSince = now.addingTimeInterval(-600)
        try s.writeState(OnDemandState(pid: 1, runners: [recent, old]))

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .recordsLeft([Self.od1]))
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.directory)?.runners.map(\.vm) == [Self.od1])
    }

    @Test func aRecordWhoseRunnerIsBusyStaysAndDestroyExitsOneNamingIt() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        s.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .recordsLeft([Self.od1]))
        #expect(s.host.isRunning(Self.od1))
        #expect(s.log.count("tart stop \(Self.od1)") == 0)
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.directory)?.runners.first?.phase == "kept")
    }

    @Test func itDestroysTheWarmVMsOfTypeRoutes() async throws {
        let s = try await Setup()
        for name in ["mac-warm1", "mac-warm2", "mac-warm3", "mac-od1"] {
            try await s.runVM(name)
        }

        try await s.destroy("""
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden } } }
            github:
              - { appId: 1, privateKeyPath: /dev/null, organizations: [ios], overrides: [{ runnerType: mac, warm: 2 }] }
            """)

        #expect(!s.host.isListed("mac-warm1") && !s.host.isListed("mac-warm2"))
        #expect(s.host.isRunning("mac-warm3") && s.host.isRunning("mac-od1"))
    }
}
