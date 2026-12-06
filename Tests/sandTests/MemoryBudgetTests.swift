import Foundation
import Testing
@testable import sand

private let quiet = Logger(label: "test", minimumLevel: .critical)

private final class LogFile: Sendable {
    let path: String
    let sink: LogFileSink

    init() throws {
        path = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: path)
    }

    var logger: Logger {
        Logger(label: "host.warm", minimumLevel: .info, sink: sink)
    }

    func count(_ text: String) -> Int {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains(text) }.count
    }

    func waitFor(_ text: String) async throws {
        try await waitUntil("a log line containing \(text)", every: .milliseconds(10)) { count(text) > 0 }
    }
}

private func sizes(_ view: MemoryView) -> [String] {
    view.holders.map { "\($0.name) \($0.mb) \($0.kind)" }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct MemoryBudgetTests {
    @Test func warmEntriesReserveInConfigOrderAndHoldWhatTheyAreGranted() async throws {
        let memory = MemoryBudget(budgetMb: 24576, warmReservations: [("a", 8192), ("b", 8192), ("c", 4096)])
        #expect(await memory.view().freeMb == 4096)
        #expect(await memory.view().warmMb == 20480)

        try await memory.acquireWarm("b", mb: 8192, logger: quiet)

        #expect(sizes(await memory.view()) == ["b 8192 warm", "a 8192 reserved", "c 4096 reserved"])
        #expect(await memory.view().freeMb == 4096)
    }

    @Test func aWarmEntryThatDoesNotFitWaitsLogsOnceAndIsGrantedWhenAnEarlierOneReleases() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 8192), ("c", 8192)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        try await memory.acquireWarm("b", mb: 8192, logger: quiet)
        let third = Task { try await memory.acquireWarm("c", mb: 8192, logger: log.logger) }
        try await log.waitFor("waiting for memory")

        await memory.release(.warm("a"))
        try await third.value

        #expect(sizes(await memory.view()) == ["b 8192 warm", "c 8192 warm"])
        #expect(log.count("waiting for memory: c needs 8 GB; 0 GB of the 16 GB for guests is free (held by a 8 GB, b 8 GB)") == 1)
        #expect(log.count("got memory after") == 1)
    }

    @Test func aLaterSmallerWarmEntryWaitsBehindAnEarlierOneThatDoesNotFit() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 12288), ("c", 4096)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        let small = Task { try await memory.acquireWarm("c", mb: 4096, logger: log.logger) }
        try await log.waitFor("waiting for memory: c needs 4 GB; 0 GB of the 16 GB for guests is free (held by a 8 GB; reserved for b 12 GB)")
        #expect(await memory.view().holders.contains(.init(name: "c", mb: 4096, kind: .reserved)))
        small.cancel()
        await #expect(throws: CancellationError.self) { try await small.value }
    }

    @Test func aCancelledWaitHoldsNothing() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 8192, warmReservations: [("a", 8192), ("b", 8192)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        let waiting = Task { try await memory.acquireWarm("b", mb: 8192, logger: log.logger) }
        try await log.waitFor("waiting for memory")

        waiting.cancel()
        await memory.release(.warm("a"))

        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(log.count("got memory") == 0)
        #expect(await memory.view().holders == [])
        #expect(await memory.view().freeMb == 8192)
    }

    @Test func onDemandCannotTakeMemoryAWaitingOrReservedWarmEntryWants() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 4096)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)

        #expect(await !memory.takeOnDemand("ubuntu-od1", mb: 8192))
        #expect(await memory.takeOnDemand("ubuntu-od1", mb: 4096))
        #expect(await memory.takeOnDemand("ubuntu-od1", mb: 4096))
        #expect(await memory.view().freeMb == 0)

        await memory.release(.onDemand("ubuntu-od1"))

        #expect(await memory.view().freeMb == 4096)
    }

    @Test func foreignVMsCountAgainstOnDemandTakesButNotWarmOnes() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192)])
        await memory.setForeign(["dev-vm": 8192])

        #expect(await !memory.takeOnDemand("ubuntu-od1", mb: 4096))
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        #expect(sizes(await memory.view()) == ["a 8192 warm", "dev-vm 8192 foreign"])
        #expect(await memory.view().foreignMb == 8192)
        #expect(await memory.hasForeign)

        await memory.setForeign([:])

        #expect(await memory.takeOnDemand("ubuntu-od1", mb: 4096))
        #expect(await !memory.hasForeign)
    }

    @Test func keptVMsCountFirstAtTheirOwnSize() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192)])
        await memory.addKept("macos-od1", mb: 12288)
        await memory.setForeign(["macos-od1": 12288])
        let warm = Task { try await memory.acquireWarm("a", mb: 8192, logger: log.logger) }
        try await log.waitFor("waiting for memory: a needs 8 GB; 4 GB of the 16 GB for guests is free (held by macos-od1 12 GB)")

        await memory.release(.kept("macos-od1"))
        try await warm.value

        #expect(sizes(await memory.view()) == ["a 8192 warm"])
    }

    @Test func aWarmEntryWithAnUnknownSizeReservesNothingAndIsNamedUntilItIsKnown() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", nil), ("b", 4096)])
        #expect(await memory.view().warmSizeUnknown == ["a"])
        #expect(await memory.view().freeMb == 12288)

        try await memory.acquireWarm("a", mb: 8192, logger: quiet)

        #expect(await memory.view().warmSizeUnknown == [])
        #expect(await memory.view().freeMb == 4096)
    }

    @Test func aWarmEntryWaitsForMemoryItsImageGrewByAndGivesBackWhatItShrankBy() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        #expect(await memory.takeOnDemand("ubuntu-od1", mb: 6144))
        let grow = Task { try await memory.acquireWarm("a", mb: 12288, logger: log.logger) }
        try await log.waitFor("waiting for memory: the image of a now gives its guest 12 GB instead of 8 GB; 2 GB of the 16 GB for guests is free (held by ubuntu-od1 6 GB)")
        #expect(sizes(await memory.view()) == ["a 8192 warm", "ubuntu-od1 6144 onDemand", "a 4096 reserved"])
        #expect(await memory.view().warmMb == 12288)
        #expect(await !memory.takeOnDemand("ubuntu-od2", mb: 2048))

        await memory.release(.onDemand("ubuntu-od1"))
        try await grow.value
        #expect(sizes(await memory.view()) == ["a 12288 warm"])

        try await memory.acquireWarm("a", mb: 4096, logger: log.logger)

        #expect(sizes(await memory.view()) == ["a 4096 warm"])
        #expect(await memory.view().freeMb == 12288)
        #expect(log.count("got memory after") == 1)
    }

    @Test func smallOnDemandTakesCannotOutrunAGrowingWarmEntry() async throws {
        let log = try LogFile()
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192)])
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        for index in 1...4 {
            #expect(await memory.takeOnDemand("ubuntu-od\(index)", mb: 2048))
        }
        let grow = Task { try await memory.acquireWarm("a", mb: 12288, logger: log.logger) }
        try await log.waitFor("waiting for memory")

        await memory.release(.onDemand("ubuntu-od1"))
        #expect(await !memory.takeOnDemand("ubuntu-od5", mb: 2048))
        await memory.release(.onDemand("ubuntu-od2"))

        try await grow.value
        #expect(sizes(await memory.view()) == ["a 12288 warm", "ubuntu-od3 2048 onDemand", "ubuntu-od4 2048 onDemand"])
    }

    @Test func aSizeLearnedBeforeASlotWaitReservesAndAFailedPullStopsTheWaitForAnUnknownSize() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", nil), ("b", nil), ("c", 4096)])

        try await memory.setWarmSize("a", mb: 8192)

        #expect(await memory.view().warmSizeUnknown == ["b"])
        #expect(sizes(await memory.view()) == ["a 8192 reserved", "c 4096 reserved"])
        #expect(await memory.forgetUnknownSize("b"))
        #expect(await !memory.forgetUnknownSize("b"))
        #expect(await !memory.forgetUnknownSize("c"))
        #expect(await memory.view().warmSizeUnknown == [])
        #expect(await memory.view().freeMb == 4096)

        try await memory.acquireWarm("b", mb: 4096, logger: quiet)

        #expect(sizes(await memory.view()) == ["b 4096 warm", "a 8192 reserved", "c 4096 reserved"])
        await #expect(throws: MemoryNeverFits(needMb: 32768, budgetMb: 16384)) {
            try await memory.setWarmSize("d", mb: 32768)
        }
    }

    @Test func aVMCountedAsForeignAndThenKeptCountsOnce() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [])
        await memory.setForeign(["macos-od1": 8192])

        await memory.addKept("macos-od1", mb: 8192)

        #expect(sizes(await memory.view()) == ["macos-od1 8192 kept"])
        #expect(await memory.view().freeMb == 8192)
    }

    @Test func aWarmEntryLargerThanTheBudgetNeverFits() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("big", 32768)])

        await #expect(throws: MemoryNeverFits(needMb: 32768, budgetMb: 16384)) {
            try await memory.acquireWarm("big", mb: 32768, logger: quiet)
        }
    }

    @Test func withoutAdmissionWarmEntriesTakeTheirMemoryAtOnce() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 8192), ("c", 8192)], admitsWarm: false)
        try await memory.acquireWarm("a", mb: 8192, logger: quiet)
        try await memory.acquireWarm("b", mb: 8192, logger: quiet)
        try await memory.acquireWarm("c", mb: 8192, logger: quiet)
        try await memory.acquireWarm("big", mb: 32768, logger: quiet)

        #expect(sizes(await memory.view()) == ["a 8192 warm", "b 8192 warm", "c 8192 warm", "big 32768 warm"])
        #expect(MemoryBudget.admitsWarm)
    }

    @Test func aLeftoverTakesItsEntrysMemoryWhenItsPlaceLetsItAndIsKeptOtherwise() async throws {
        let memory = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 8192)])

        #expect(await memory.adoptLeftover("b", mb: 8192) == .warm("b"))
        #expect(sizes(await memory.view()) == ["b 8192 warm", "a 8192 reserved"])

        let crowded = MemoryBudget(budgetMb: 16384, warmReservations: [("a", 8192), ("b", 8192)])
        await crowded.addKept("macos-od1", mb: 8192)

        #expect(await crowded.adoptLeftover("b", mb: 8192) == .kept("b"))
        #expect(sizes(await crowded.view()) == ["macos-od1 8192 kept", "b 8192 kept", "a 8192 reserved"])

        await crowded.release(.kept("b"))

        #expect(sizes(await crowded.view()) == ["macos-od1 8192 kept", "a 8192 reserved", "b 8192 reserved"])
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct CoreBudgetTests {
    @Test func warmEntriesReserveCoresInConfigOrderBesideMemory() async throws {
        let log = try LogFile()
        let budget = MemoryBudget(budgetMb: 65536, coreBudget: 6, warmReservations: [("a", 8602), ("b", 8602)], warmCores: ["a": 4, "b": 4])
        try await budget.acquireWarm("a", mb: 8602, cores: 4, logger: quiet)

        let view = await budget.view()
        #expect(view.coreBudget == 6)
        #expect(view.warmCores == 8)
        #expect(view.freeCores == -2)
        #expect(await !budget.takeOnDemand("ubuntu-od1", mb: 4301, cores: 1))

        let b = Task { try await budget.acquireWarm("b", mb: 8602, cores: 4, logger: log.logger) }
        try await log.waitFor("waiting for cores")
        #expect(log.count("waiting for cores: b needs 4 cores; 2 of the 6 cores for guests are free (held by a 4)") == 1)
        await budget.release(.warm("a"))
        try await b.value
        #expect(await budget.view().holders.map(\.cores) == [4])
    }

    @Test func aLeftoverKeptBesideItsEntryHoldsItsOwnCores() async throws {
        let budget = MemoryBudget(budgetMb: 20000, coreBudget: 8, warmReservations: [("a", 10000), ("b", 10000)], warmCores: ["a": 4, "b": 4])
        try await budget.acquireWarm("b", mb: 10000, cores: 4, logger: quiet)

        #expect(await budget.adoptLeftover("a", mb: 15000, cores: 6) == .kept("a"))
        #expect(await budget.view().holders.first { $0.kind == .kept }?.cores == 6)
        #expect(await budget.view().freeCores == -2)
    }

    @Test func aLeftoverWithoutAReservationIsKeptWhenItsCoresDoNotFit() async {
        let budget = MemoryBudget(budgetMb: 65536, coreBudget: 8, warmReservations: [])
        #expect(await budget.takeOnDemand("ubuntu-od1", mb: 4301, cores: 6))

        #expect(await budget.adoptLeftover("d", mb: 4301, cores: 2) == .warm("d"))
        #expect(await budget.adoptLeftover("c", mb: 4301, cores: 1) == .kept("c"))
    }

    @Test func aWarmEntryWithMoreCoresThanTheBudgetNeverFits() async throws {
        let budget = MemoryBudget(budgetMb: 65536, coreBudget: 6, warmReservations: [("a", 8602)])

        await #expect(throws: CoresNeverFit(need: 8, budget: 6)) { try await budget.acquireWarm("a", mb: 8602, cores: 8, logger: quiet) }
    }

    @Test func onDemandBootsTakeOnlyFreeCoresAndForeignVMsHoldThemBack() async {
        let budget = MemoryBudget(budgetMb: 65536, coreBudget: 8, warmReservations: [])

        #expect(await budget.takeOnDemand("ubuntu-od1", mb: 4301, cores: 4))
        await budget.setForeign(["dev-vm": 4301], cores: ["dev-vm": 2])
        #expect(await !budget.takeOnDemand("ubuntu-od2", mb: 4301, cores: 4))
        #expect(await budget.takeOnDemand("ubuntu-od2", mb: 4301, cores: 2))
        await budget.release(.onDemand("ubuntu-od1"))
        #expect(await budget.view().freeCores == 4)
    }

    @Test func withMemoryUnlimitedOnlyCoresAreLimited() async throws {
        let budget = MemoryBudget(budgetMb: nil, coreBudget: 4, warmReservations: [])

        #expect(!budget.limitsMemory)
        #expect(await budget.takeOnDemand("ubuntu-od1", mb: 1 << 30, cores: 4))
        #expect(await !budget.takeOnDemand("ubuntu-od2", mb: 0, cores: 1))
    }
}
