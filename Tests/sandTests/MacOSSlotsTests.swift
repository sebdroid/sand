import Foundation
import Synchronization
import Testing
@testable import sand

private let quietLogger = Logger(label: "test", minimumLevel: .critical)

private final class LogFile: Sendable {
    let path: String
    let sink: LogFileSink

    init() throws {
        let directory = try TemporaryFolders.make("log")
        path = directory.appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: path)
    }

    var lines: [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func count(_ text: String) -> Int {
        lines.filter { $0.contains(text) }.count
    }

    func waitFor(_ text: String) async throws {
        try await waitUntil("a log line containing \(text)", every: .milliseconds(10)) { count(text) > 0 }
    }
}

/// A provisioner command that ends with exit 0 once the test opens it.
private final class Gate: Sendable {
    private let opened = Mutex(false)

    func open() {
        opened.withLock { $0 = true }
    }

    func handle() -> ProcessHandle {
        ProcessHandle(
            waitAsync: { [self] in
                while !opened.withLock({ $0 }) {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                return succeeded()
            },
            terminate: {}
        )
    }
}

private final class Events: Sendable {
    private let recorded = Mutex<[String]>([])

    var all: [String] { recorded.withLock { $0 } }

    func append(_ event: String) {
        recorded.withLock { $0.append(event) }
    }
}

private func names(_ holders: [MacOSSlots.Holder]) -> String {
    holders.map(\.name).joined(separator: ",")
}

@Suite(.removesTemporaryFolders)
final class MacOSSlotsTests {
    private let tartHome: URL
    private let detector: GuestOSDetector
    private static let image = "ghcr.io/acme/macos:latest"

    deinit {
        try? FileManager.default.removeItem(at: tartHome)
    }

    init() throws {
        tartHome = TemporaryFolders.path("tart")
        let path = try #require(GuestOSDetector.ociCachePath(Self.image))
        let directory = path.reduce(tartHome.appendingPathComponent("cache/OCIs")) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"os":"darwin"}"#.write(to: directory.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        detector = GuestOSDetector(tartHome: tartHome)
    }

    private func runner(
        host: FakeVMHost,
        slots: MacOSSlots,
        stopAfter: Int,
        log: LogFile? = nil
    ) -> Runner {
        let tart = Tart(processRunner: host, logger: quietLogger)
        let vm = Config.VM(
            source: .init(type: .oci, image: Self.image, name: nil),
            hardware: nil,
            mounts: [],
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run-\(host.vmName)"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: nil
        )
        return Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quietLogger), logger: quietLogger),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: log == nil ? .critical : .info,
            logSink: log?.sink,
            sshRetryDelays: [],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            guestDetector: detector,
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
    }

    @Test func twoWarmMacOSEntriesTakeBothSlots() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b"])
        #expect(try await slots.acquireWarm("a", guest: .macos, logger: quietLogger))
        #expect(try await slots.acquireWarm("b", guest: nil, logger: quietLogger))
        #expect(await slots.holders() == [.warm("a"), .warm("b")])
        #expect(await slots.freeForOnDemand() == 0)
    }

    @Test func thirdWarmEntryWaitsLogsOnceAndStartsWhenTheFirstEnds() async throws {
        let log = try LogFile()
        let logger = Logger(label: "host.c", minimumLevel: .info, sink: log.sink)
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        _ = try await slots.acquireWarm("b", guest: .macos, logger: quietLogger)
        let third = Task { try await slots.acquireWarm("c", guest: .macos, logger: logger) }
        try await log.waitFor("waiting for a macOS slot")
        #expect(await slots.holders() == [.warm("a"), .warm("b")])

        await slots.release(.warm("a"))

        #expect(try await third.value)
        #expect(await slots.holders() == [.warm("b"), .warm("c")])
        #expect(log.count("waiting for a macOS slot: held by a, b") == 1)
        #expect(log.count("got a macOS slot after") == 1)
    }

    @Test func waitingEntryStopsWaitingWhenCancelled() async throws {
        let slots = MacOSSlots(capacity: 1, warmReservations: ["a", "b"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        let log = try LogFile()
        let waiting = Task { try await slots.acquireWarm("b", guest: .macos, logger: Logger(label: "host.b", minimumLevel: .info, sink: log.sink)) }
        try await log.waitFor("waiting for a macOS slot")
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }

    @Test func aWaitingEntryCancelledAsAnotherEntryEndsLogsNoGrantAndHoldsNoSlot() async throws {
        let log = try LogFile()
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        _ = try await slots.acquireWarm("b", guest: .macos, logger: quietLogger)
        let third = Task { try await slots.acquireWarm("c", guest: .macos, logger: Logger(label: "host.c", minimumLevel: .info, sink: log.sink)) }
        try await log.waitFor("waiting for a macOS slot")

        third.cancel()
        await slots.release(.warm("a"))

        await #expect(throws: CancellationError.self) { try await third.value }
        #expect(log.count("got a macOS slot") == 0)
        #expect(await slots.holders() == [.warm("b")])
    }

    @Test func warmEntryDetectedLinuxDropsItsReservation() async throws {
        let slots = MacOSSlots(warmReservations: ["linux", "mac", "third"])
        _ = try await slots.acquireWarm("mac", guest: .macos, logger: quietLogger)
        let third = Task { try await slots.acquireWarm("third", guest: .macos, logger: quietLogger) }

        #expect(try await slots.acquireWarm("linux", guest: .linux, logger: quietLogger) == false)

        #expect(try await third.value)
        #expect(await slots.holders() == [.warm("mac"), .warm("third")])
    }

    @Test func linuxReservationFreesASlotForOnDemand() async throws {
        let slots = MacOSSlots(warmReservations: ["linux"])
        #expect(await slots.freeForOnDemand() == 1)
        #expect(try await slots.acquireWarm("linux", guest: .linux, logger: quietLogger) == false)
        #expect(await slots.freeForOnDemand() == 2)
        #expect(await slots.holders().isEmpty)
    }

    @Test func onDemandCannotTakeASlotAWaitingWarmEntryWants() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        let waiting = Task { try await slots.acquireWarm("c", guest: .macos, logger: quietLogger) }
        #expect(await slots.takeOnDemand("od1") == false)
        await slots.release(.warm("b"))
        #expect(try await waiting.value)
        #expect(await slots.takeOnDemand("od1") == false)
    }

    @Test func onDemandCannotTakeTheOnlyFreeSlotWhileItIsReserved() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        #expect(await slots.freeForOnDemand() == 0)
        #expect(await slots.takeOnDemand("od1") == false)
        await slots.release(.warm("b"))
        #expect(await slots.takeOnDemand("od1"))
        #expect(await slots.holders() == [.warm("a"), .onDemand("od1")])
    }

    @Test func onDemandCannotTakeASlotAForeignVMUses() async throws {
        let slots = MacOSSlots(warmReservations: ["a"])
        _ = try await slots.acquireWarm("a", guest: .macos, logger: quietLogger)
        await slots.setForeign(["by-hand", "a"])
        #expect(await slots.holders() == [.warm("a"), .foreign("by-hand")])
        #expect(await slots.takeOnDemand("od1") == false)
        await slots.setForeign([])
        #expect(await slots.takeOnDemand("od1"))
    }

    @Test func foreignVMsDoNotHoldBackWarmEntries() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b"])
        await slots.setForeign(["x", "y"])
        #expect(try await slots.acquireWarm("a", guest: .macos, logger: quietLogger))
        #expect(try await slots.acquireWarm("b", guest: .macos, logger: quietLogger))
    }

    @Test func keptVMCountsBeforeWarmReservations() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b"])
        await slots.addKept("macos-od1")
        #expect(try await slots.acquireWarm("a", guest: .macos, logger: quietLogger))
        let second = Task { try await slots.acquireWarm("b", guest: .macos, logger: quietLogger) }
        #expect(await slots.takeOnDemand("od2") == false)

        await slots.release(.kept("macos-od1"))

        #expect(try await second.value)
        #expect(await slots.holders() == [.warm("a"), .warm("b")])
    }

    @Test func aLeftoverTakesItsEntrysOwnSlotSoASecondWarmEntryStillBoots() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b"])

        try #require(await slots.adoptLeftover("a") == .warm("a"))
        #expect(try await slots.acquireWarm("b", guest: .macos, logger: quietLogger))
        #expect(try await slots.acquireWarm("a", guest: .macos, logger: quietLogger))

        #expect(await slots.holders() == [.warm("a"), .warm("b")])
        #expect(await slots.freeForOnDemand() == 0)
    }

    @Test func aLeftoverPastItsEntrysPlaceIsKeptWithoutCountingTwiceAndConfigOrderHolds() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        try #require(await slots.adoptLeftover("a") == .warm("a"))
        try #require(await slots.adoptLeftover("b") == .warm("b"))
        try #require(await slots.adoptLeftover("c") == .kept("c"))
        #expect(await slots.freeForOnDemand() == 0)
        await slots.release(.warm("a"))
        #expect(await slots.freeForOnDemand() == 0)
        #expect(await slots.takeOnDemand("od1") == false)

        await slots.release(.kept("c"))

        #expect(await slots.freeForOnDemand() == 0)
        #expect(try await slots.acquireWarm("c", guest: .macos, logger: quietLogger))
        #expect(await slots.holders() == [.warm("b"), .warm("c")])
    }

    @Test func aKeptLeftoverDoesNotHoldItsReservationAsWell() async throws {
        let slots = MacOSSlots(warmReservations: ["a", "c"])
        await slots.addKept("macos-od1")
        #expect(await slots.adoptLeftover("c") == .kept("c"))
        await slots.release(.kept("macos-od1"))

        #expect(try await slots.acquireWarm("a", guest: .linux, logger: quietLogger) == false)

        #expect(await slots.holders() == [.kept("c")])
        #expect(await slots.freeForOnDemand() == 1)
    }

    @Test func anAdoptedSlotGoesWhenTheEntrysImageTurnsOutToBeLinux() async throws {
        let slots = MacOSSlots(warmReservations: ["a"])
        #expect(await slots.adoptLeftover("a") == .warm("a"))

        #expect(try await slots.acquireWarm("a", guest: .linux, logger: quietLogger) == false)

        #expect(await slots.holders().isEmpty)
        #expect(await slots.freeForOnDemand() == 2)
    }

    @Test func everyReleaseIsAChange() async throws {
        let slots = MacOSSlots(warmReservations: [])
        let changes = await slots.changes()
        #expect(await slots.takeOnDemand("od1"))
        await slots.release(.onDemand("od1"))
        await slots.release(.onDemand("od1"))
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        #expect(await iterator.next() != nil)
    }

    @Test func runnerTakesItsSlotOnceAfterThePullAndBeforeTheClone() async throws {
        let host = FakeVMHost(vmName: "mac1")
        let slots = MacOSSlots(capacity: 1, warmReservations: ["mac1"])
        let events = Events()
        host.onTart("pull") { _ in
            events.append("pull: \(names(await slots.holders()))")
        }
        host.onTart("clone") { _ in
            events.append("clone: \(names(await slots.holders()))")
            // Released from outside: a runner that asked again would hold it at the next clone.
            await slots.release(.warm("mac1"))
        }

        try await runner(host: host, slots: slots, stopAfter: 3).run()

        #expect(events.all == [
            "pull: ", "clone: mac1",
            "pull: ", "clone: ",
            "pull: ", "clone: "
        ])
        #expect(await slots.holders().isEmpty)
    }

    @Test func runnerReleasesItsSlotWhenItsRunEnds() async throws {
        let host = FakeVMHost(vmName: "mac1")
        let slots = MacOSSlots(warmReservations: ["mac1"])
        try await runner(host: host, slots: slots, stopAfter: 1).run()
        #expect(await slots.holders().isEmpty)
        #expect(await slots.freeForOnDemand() == 2)
    }

    @Test func thirdStopAfterMacOSEntryWaitsInsteadOfFailingTheRun() async throws {
        let log = try LogFile()
        let slots = MacOSSlots(warmReservations: ["a", "b", "c"])
        let gates = ["a": Gate(), "b": Gate(), "c": Gate()]
        let events = Events()
        var runners: [Runner] = []
        for name in ["a", "b", "c"] {
            let host = FakeVMHost(vmName: name)
            host.onStart("run-\(name)") { _ in gates[name]!.handle() }
            host.onTart("clone") { _ in
                events.append("clone \(name) while \(names(await slots.holders()))")
            }
            runners.append(runner(host: host, slots: slots, stopAfter: 1, log: name == "c" ? log : nil))
        }
        var runs = runners.prefix(2).map { runner in Task { try await runner.run() } }
        try await waitUntil("a and b to hold their slots") { await slots.holders().count >= 2 }
        runs.append(Task { [runner = runners[2]] in try await runner.run() })
        try await log.waitFor("waiting for a macOS slot")
        #expect(Set(await slots.holders()) == [.warm("a"), .warm("b")])

        gates["a"]!.open()
        try await runs[0].value
        gates["c"]!.open()
        try await runs[2].value
        gates["b"]!.open()
        try await runs[1].value

        #expect(events.all.contains("clone c while b,c"))
        #expect(log.count("waiting for a macOS slot: held by a, b") + log.count("waiting for a macOS slot: held by b, a") == 1)
        #expect(log.count("got a macOS slot after") == 1)
        #expect(await slots.holders().isEmpty)
    }
}
