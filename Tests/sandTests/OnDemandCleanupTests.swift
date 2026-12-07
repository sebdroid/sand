import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandCleanupTests {
    private static let od1 = "macos-27-od1"
    private static let runnerName = "macos-27-0a1b2"

    @Test func aRecordWithAnIDIsDeletedBeforeItsVMStops() async throws {
        let state = OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)])
        let f = try await SchedulerFixture(state: state)
        try await f.runVM(Self.od1)
        let kept = RecordCleanup.keptSlots(state: state, listed: try await Tart(processRunner: f.host, logger: Logger(label: "test", minimumLevel: .critical)).list())
        #expect(kept == [Self.od1])
        await f.slots.addKept(Self.od1)

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }
        work.cancel()
        await work.value

        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od1)"))
        #expect(!f.host.isListed(Self.od1))
        #expect(await f.slots.holders().isEmpty)
    }

    @Test func aRecordWithOnlyANameIsLookedUpAndItsMatchDeletedBeforeTheStop() async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1, runnerId: nil, phase: "registering")]))
        try await f.runVM(Self.od1)
        f.registrations.onFind(.found([42]), .none)

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }
        work.cancel()
        await work.value

        let events = f.events.filter { !$0.hasPrefix("tart ") || $0.hasPrefix("tart stop") }
        #expect(events == ["find \(Self.runnerName)", "DELETE 42", "find \(Self.runnerName)", "tart stop \(Self.od1)"])
    }

    @Test func aBusyRecordWithARunningVMIsKeptWithItsSlot() async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        try await f.runVM(Self.od1)
        await f.slots.addKept(Self.od1)
        f.registrations.onDelete(.busy("Runner macos-27-0a1b2 is currently running a job and cannot be deleted."))

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the kept record") { (try? f.recorded(Self.od1))?.phase == "kept" }

        #expect(f.log.count("tart stop") == 0)
        #expect(f.host.isRunning(Self.od1))
        #expect(await f.slots.holders() == [.kept(Self.od1)])

        f.registrations.onDelete(.deleted)
        try await f.advance(.seconds(30))
        try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }
        #expect(f.log.count("DELETE 42") == 2)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od1)"))
        work.cancel()
        await work.value
    }

    @Test func aMissingCloningVMIsCheckedAgainFiveMinutesAfterStart() async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1, runnerName: nil, runnerId: nil, phase: "cloning")]))

        let work = Task { await f.scheduler.run() }
        try await f.waitForPhase(Self.od1, "destroying")
        try await f.advance(.seconds(299))
        #expect(f.log.count("tart stop \(Self.od1)") == 0 && f.log.count("tart delete \(Self.od1)") == 0)
        #expect(try f.recorded(Self.od1) != nil)

        // A clone that a killed sand left running finishes in the meantime.
        try await f.runVM(Self.od1)
        try await f.advance(.seconds(1))
        try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }
        work.cancel()
        await work.value

        #expect(!f.host.isListed(Self.od1))
        #expect(f.log.count("DELETE") == 0 && f.log.count("find") == 0)
    }

    @Test func aShutdownDuringTheWaitForAMissingCloneKeepsTheRecordForTheNextStart() async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1, runnerName: nil, runnerId: nil, phase: "cloning")]))

        let work = Task { await f.scheduler.run() }
        try await f.waitForPhase(Self.od1, "destroying")
        f.manual.advance(by: .seconds(60))
        work.cancel()
        await work.value

        #expect(try f.recorded(Self.od1) != nil)
        #expect(f.log.count("tart stop \(Self.od1)") == 0 && f.log.count("tart delete \(Self.od1)") == 0)
    }

    @Test func aKeptSlotCountedWithoutATartListIsReleasedWithItsRecord() async throws {
        let state = OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)])
        let f = try await SchedulerFixture(state: state)
        try await Tart(processRunner: f.host, logger: Logger(label: "test", minimumLevel: .critical)).clone(source: "golden", name: Self.od1)
        for vm in RecordCleanup.keptSlots(state: state, listed: nil) {
            await f.slots.addKept(vm)
        }

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }

        #expect(await f.slots.holders().isEmpty)
        #expect(await f.slots.freeForOnDemand() == 2)
        #expect(try f.index("DELETE 42") < f.index("tart delete \(Self.od1)"))
        work.cancel()
        await work.value
    }

    @Test func aRecordWhoseAppTheConfigNoLongerNamesIsKeptAndRepeatsItsError() async throws {
        let record = SchedulerFixture.record(Self.od1, apiURL: "https://api.example.ghe.com", app: .appId(9))
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [record]))
        try await f.runVM(Self.od1)
        let error = "record \(Self.od1) needs App 9 on https://api.example.ghe.com, which this config does not name"

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the error") { f.lines.count(error) == 1 }
        try await f.advance(.seconds(540))
        #expect(f.lines.count(error) == 1)
        try await f.advance(.seconds(60))
        #expect(f.lines.count(error) == 2)
        work.cancel()
        await work.value

        #expect(f.log.count("DELETE") == 0 && f.log.count("find") == 0)
        #expect(f.log.count("tart stop") == 0)
        #expect(f.host.isRunning(Self.od1))
        #expect(try f.recorded(Self.od1) == record)
    }

    @Test func anUnrecordedVMThatLooksOnDemandIsLeftAloneWithAWarning() async throws {
        let f = try await SchedulerFixture()
        try await f.runVM("macos-27-od7")
        try await f.runVM("macos-27-odd")

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the warning") { f.lines.count("VM macos-27-od7 looks like an on-demand VM but has no record; sand leaves it alone") == 1 }
        work.cancel()
        await work.value

        #expect(f.lines.count("VM macos-27-odd looks like") == 0)
        #expect(f.host.isRunning("macos-27-od7"))
        #expect(f.log.count("tart stop") == 0)
    }

    @Test func warmRunnersStartBeforeTheCleanupEnds() async throws {
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]))
        try await f.runVM(Self.od1)
        let open = Mutex(false)
        f.registrations.holdDeletes {
            while !open.withLock({ $0 }) {
                await pauseIgnoringCancellation(for: .milliseconds(2))
            }
        }
        let warmHost = FakeVMHost(vmName: "warm")
        warmHost.onStart("echo warm") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let warm = makeRunner(host: warmHost, provisionerRun: "echo warm")

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await f.scheduler.run() }
            group.addTask { try await warm.run() }
            _ = try await group.next()

            #expect(warmHost.callCount("echo warm") == 1)
            #expect(try f.recorded(Self.od1) != nil)
            try await f.waitFor("the held delete") { f.log.count("DELETE 42") == 1 }
            #expect(try f.recorded(Self.od1) != nil)

            open.withLock { $0 = true }
            try await f.waitFor("the record to go") { (try? f.recorded(Self.od1)) == nil }
            group.cancelAll()
        }
    }

    @Test func aWarmOnlySchedulerReturnsOnceItsRecordsAreCleanedUp() async throws {
        let f = try await SchedulerFixture(
            yaml: """
                runners:
                  - name: mac-warm
                    vm: { source: { type: local, name: golden } }
                    provisioner:
                      type: github
                      config: { appId: 1, organization: ios, privateKeyPath: /dev/null, runnerName: mac-warm }
                """,
            clientEntries: [],
            state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(Self.od1)]),
            sleep: { _ in try await Task.sleep(nanoseconds: 2_000_000) }
        )
        try await f.runVM(Self.od1)

        await f.scheduler.run()

        #expect(try f.recorded(Self.od1) == nil)
        #expect(try f.index("DELETE 42") < f.index("tart stop \(Self.od1)"))
    }
}
