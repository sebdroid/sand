import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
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
        let made = Mutex<[AppIdentity]>([])

        init() async throws {
            host = FakeVMHost(vmName: "unused", tracksClones: true, log: log)
            tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
            registrations = FakeRegistrations(log: log)
            directory = TemporaryFolders.path("destroy").appendingPathComponent("sand")
            try await tart.clone(source: "golden", name: "warm")
        }

        func runVM(_ name: String) async throws {
            try await tart.clone(source: "golden", name: name)
            _ = try tart.run(name: name)
        }

        func writeState(_ state: OnDemandState) throws {
            try OnDemandStateStore.open(directory: directory).write(state)
        }

        func destroy(_ yaml: String = DestroyTests.warmEntry, validationErrors: [String] = [], logger: Logger = Logger(label: "test", minimumLevel: .critical)) async throws {
            let config = try Config.load(path: writeTempFile(contents: yaml).path)
            try await Destroy.destroy(
                config: config,
                validationErrors: validationErrors,
                tart: tart,
                stateDirectory: directory,
                registrations: { app in
                    self.made.withLock { $0.append(app) }
                    return self.registrations
                },
                logger: logger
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
        #expect(s.made.withLock { $0 }.isEmpty)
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

    // A tree file keeps its runner tree for as long as it names it, so every VM destroy deletes goes with its file.
    @Test func eachVMItDeletesTakesItsRunnerTreeFileWithIt() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        let trees = RunnerTreeFiles.standard(stateDirectory: s.directory, tart: s.tart)
        for vm in ["warm", Self.od1, "kept"] {
            trees.reserve(vm: vm, tree: "osx-arm64-2.330.0-abc")
            trees.record(vm: vm)
        }
        try await s.tart.clone(source: "golden", name: "kept")

        try await s.destroy()

        #expect(!s.host.isListed("warm") && !s.host.isListed(Self.od1))
        let files = try FileManager.default.contentsOfDirectory(atPath: trees.directory.path)
        #expect(files == ["kept.json"])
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
        #expect(s.made.withLock { $0 }.isEmpty)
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

    @Test func theRegistrationsOfAnAppAreMadeOnceAtItsFirstRequestAndOnlyForAnAppAskedAbout() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try await s.runVM("macos-27-od2")
        try s.writeState(OnDemandState(pid: 1, runners: [
            SchedulerFixture.record(Self.od1),
            SchedulerFixture.record("macos-27-od2", runnerName: "macos-27-3c4d5", runnerId: 43),
        ]))

        try await s.destroy()

        #expect(s.made.withLock { $0 } == [AppIdentity(apiURL: "https://api.github.com", app: .appId(1))])
        #expect(s.log.count("DELETE 42") == 1 && s.log.count("DELETE 43") == 1)
    }

    @Test func recordsThatNeedNoRequestLoadNoKey() async throws {
        let s = try await Setup()
        try await s.runVM(Self.od1)
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1, registrationGone: true)]))

        try await s.destroy()

        #expect(!s.host.isListed(Self.od1))
        #expect(s.made.withLock { $0 }.isEmpty)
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
        let lines = try LogLines()

        let error = await #expect(throws: DestroyError.self) { try await s.destroy(logger: Logger(label: "test", minimumLevel: .debug, sink: lines.sink)) }

        #expect(error == .recordsLeft([Self.od1]))
        #expect(lines.count("of \(Self.od1) is busy: Runner macos-27-0a1b2 is currently running a job") == 1)
        #expect(lines.count("keeping VM") == 0)
        #expect(s.host.isRunning(Self.od1))
        #expect(s.log.count("tart stop \(Self.od1)") == 0)
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.directory)?.runners.first?.phase == "kept")
    }

    private static func warmRecordOfEntry(phase: String = "registered") -> OnDemandRecord {
        warmRecord(vm: "warm", name: "warm-0a1b2", phase: phase, scope: .organization("ios"))
    }

    @Test func aWarmRecordWithAnIdleRunnerIsDeletedBeforeItsVMGoesAndItsFileIsRemoved() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        let url = try writeWarmRecord(Self.warmRecordOfEntry(), in: WarmRecords.directory(stateDirectory: s.directory))

        try await s.destroy()

        #expect(try s.index("DELETE 42") < s.index("tart stop warm"))
        #expect(!s.host.isListed("warm"))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!OnDemandStateStore.fileExists(directory: s.directory))
    }

    @Test func aWarmRecordWhoseRunnerIsBusyKeepsItsVMAndDestroyExitsOneNamingIt() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        s.registrations.onDelete(.busy("Runner warm-0a1b2 is currently running a job and cannot be deleted."))
        let url = try writeWarmRecord(Self.warmRecordOfEntry(), in: WarmRecords.directory(stateDirectory: s.directory))

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .recordsLeft(["warm"]))
        #expect(String(describing: error!) == "these runners are still recorded: warm; run sand destroy again once their jobs end")
        #expect(s.host.isRunning("warm"))
        #expect(s.log.count("tart stop warm") == 0 && s.log.count("tart delete warm") == 0)
        #expect(try WarmRecords.read(url).phase == "kept")
    }

    @Test func aWarmRecordWhoseAppTheConfigDoesNotNameKeepsItsVMAndSendsNothing() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        let url = try writeWarmRecord(warmRecord(vm: "warm", name: "warm-0a1b2", app: .appId(99), scope: .organization("ios")), in: WarmRecords.directory(stateDirectory: s.directory))

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .recordsLeft(["warm"]))
        #expect(s.host.isRunning("warm"))
        #expect(s.log.count("DELETE") == 0 && s.log.count("tart stop warm") == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aWarmRecordOfAVMTheConfigDoesNotNameIsLeft() async throws {
        let s = try await Setup()
        let url = try writeWarmRecord(warmRecord(vm: "old", name: "old-0a1b2", scope: .organization("ios")), in: WarmRecords.directory(stateDirectory: s.directory))

        try await s.destroy()

        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(s.log.count("DELETE") == 0 && s.made.withLock { $0 }.isEmpty)
        #expect(!s.host.isListed("warm"))
    }

    @Test func warmRecordsARunningSandHoldsAreLeftWithTheirVM() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        let directory = WarmRecords.directory(stateDirectory: s.directory)
        let url = try writeWarmRecord(Self.warmRecordOfEntry(), in: directory)
        let holder = WarmVMLock(directory: directory, vm: "warm")
        #expect(holder.acquire() == .acquired)

        let error = await #expect(throws: DestroyError.self) { try await s.destroy() }

        #expect(error == .runLocked(pid: getpid()))
        #expect(s.host.isRunning("warm"))
        #expect(s.log.count("DELETE") == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(s.made.withLock { $0 }.isEmpty)
        holder.release()
    }

    @Test func aWarmVMWithoutARecordWhoseLockARunningSandHoldsIsLeftAndNamed() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        let holder = WarmVMLock(directory: WarmRecords.directory(stateDirectory: s.directory), vm: "warm")
        #expect(holder.acquire() == .acquired)
        let lines = try LogLines()

        let error = await #expect(throws: DestroyError.self) { try await s.destroy(logger: Logger(label: "test", minimumLevel: .debug, sink: lines.sink)) }

        #expect(error == .runLocked(pid: getpid()))
        #expect(s.host.isRunning("warm"))
        #expect(s.log.count("tart stop warm") == 0 && s.log.count("tart delete warm") == 0)
        #expect(lines.count("[warning] test leaving VM warm alone: sand run (pid \(getpid())) holds it") == 1)
        holder.release()
    }

    @Test func aWarmVMWhoseLockFileNoSandHoldsGoesUnderTheLockWhichIsGivenBackAfter() async throws {
        let s = try await Setup()
        s.host.place("warm", running: true)
        let directory = WarmRecords.directory(stateDirectory: s.directory)
        let earlier = WarmVMLock(directory: directory, vm: "warm")
        #expect(earlier.acquire() == .acquired)
        earlier.release()
        let heldWhileDeleted = Mutex<WarmVMLock.Outcome?>(nil)
        s.host.onTart("delete") { _ in
            let probe = WarmVMLock(directory: directory, vm: "warm")
            heldWhileDeleted.withLock { $0 = probe.acquire() }
            probe.release()
        }

        try await s.destroy()

        #expect(!s.host.isListed("warm"))
        #expect(heldWhileDeleted.withLock { $0 } == .held(pid: getpid()))
        let after = WarmVMLock(directory: directory, vm: "warm")
        #expect(after.acquire() == .acquired)
        after.release()
        #expect(s.made.withLock { $0 }.isEmpty)
    }

    @Test func itDestroysTheVMsOfScriptEntriesAndLeavesOneARunningSandHolds() async throws {
        let s = try await Setup()
        for name in ["pool-1", "pool-2", "pool-3"] {
            try await s.runVM(name)
        }
        let holder = WarmVMLock(directory: WarmRecords.directory(stateDirectory: s.directory), vm: "pool-2")
        #expect(holder.acquire() == .acquired)

        let error = await #expect(throws: DestroyError.self) {
            try await s.destroy("""
                runnerTypes:
                  - { name: agent, vm: { source: { type: local, name: golden } } }
                script:
                  - { name: pool, runnerType: agent, run: x, warm: 2 }
                """)
        }

        #expect(error == .runLocked(pid: getpid()))
        #expect(!s.host.isListed("pool-1"))
        #expect(s.host.isRunning("pool-2") && s.host.isRunning("pool-3"))
        holder.release()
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
