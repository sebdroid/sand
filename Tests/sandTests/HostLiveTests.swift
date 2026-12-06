import Foundation
import Testing
@testable import sand

private let quiet = Logger(label: "test", minimumLevel: .critical)

@Suite(.removesTemporaryFolders)
struct HostLiveTests {
    private let page: UInt64 = 16384

    private func pages(anonymous: UInt64, purgeable: UInt64 = 0, wired: UInt64 = 0, compressor: UInt64 = 0) -> HostPages {
        HostPages(internalPages: anonymous, purgeablePages: purgeable, wiredPages: wired, compressorPages: compressor, pageSize: page)
    }

    private func guest(_ mb: UInt64, home: VMProcess.Home = .tart, pid: Int32 = 100) -> VMProcess {
        VMProcess(pid: pid, footprintBytes: mb << 20, home: home)
    }

    @Test func memoryInUseIsAnonymousLessPurgeablePlusWiredPlusWhatTheCompressorOccupies() {
        let reading = pages(anonymous: 318_630, purgeable: 890, wired: 181_102, compressor: 283_059)

        #expect(OutsideUse.mb(pages: reading, processes: []) == 12_217)
    }

    @Test func theFootprintOfEveryVMProcessThatMayBeTartsIsSubtracted() {
        let reading = pages(anonymous: 1_048_576)

        #expect(OutsideUse.mb(pages: reading, processes: []) == 16_384)
        #expect(OutsideUse.mb(pages: reading, processes: [guest(8192)]) == 8192)
        #expect(OutsideUse.mb(pages: reading, processes: [guest(4096, home: .unknown)]) == 12_288)
        #expect(OutsideUse.mb(pages: reading, processes: [guest(4096, home: .elsewhere)]) == 16_384)
    }

    @Test func itIsNeverBelowZero() {
        #expect(OutsideUse.mb(pages: pages(anonymous: 64), processes: [guest(8192)]) == 0)
        #expect(OutsideUse.mb(pages: pages(anonymous: 10, purgeable: 20), processes: []) == 0)
    }

    // A guest's compressed pages stay in its footprint at full size and leave the anonymous count for the fewer pages
    // the compressor holds them in, so compressing a guest lowers the figure.
    @Test func aGuestsCompressionGrowingBetweenTwoReadingsNeverRaisesIt() {
        let guestPages: UInt64 = 8161 * 64
        let other: UInt64 = 2560 * 64
        let before = OutsideUse.mb(pages: pages(anonymous: guestPages + other), processes: [guest(8161)])
        let compressed: UInt64 = 3000 * 64
        let after = OutsideUse.mb(pages: pages(anonymous: guestPages - compressed + other, compressor: compressed / 2), processes: [guest(8161)])

        #expect(before == 2560)
        #expect(after <= before)
    }

    @Test func theOwnersExampleLeavesTenGBWhenOtherWorkAndTheReserveAddUp() {
        let limit = MemoryLimit(physicalMb: 20480, useMb: 15360, reserveMb: 2048)

        #expect(limit.ceilingMb(outsideMb: 8192) == 10240)
        #expect(limit.ceilingMb(outsideMb: 1024) == 15360)
        #expect(limit.ceilingMb(outsideMb: nil) == 15360)
        #expect(limit.ceilingMb(outsideMb: 30000) == 0)
    }

    @Test func withTheDefaultsTwoMacOSGuestsFitBesideMacOSOnTwentyFourGBAndNotAThirdGuestOfFourGB() {
        let mac24 = MemoryLimit(physicalMb: 24576)
        let ceiling = mac24.ceilingMb(outsideMb: 2560)
        let macOS = MemoryLimit.counted(8192)

        #expect(ceiling == 19968)
        #expect(2 * macOS <= ceiling)
        #expect(2 * macOS + MemoryLimit.counted(4096) > ceiling)

        let mac16 = MemoryLimit(physicalMb: 16384).ceilingMb(outsideMb: 2560)
        #expect(macOS <= mac16)
        #expect(2 * macOS > mac16)
    }

    @Test func aReadingIsKeptForUnderASecondAndAFailedOneFallsBackToTheBudgetWithOneWarning() async throws {
        let lines = try LogLines()
        let reading = FakeHostReading(outsideMb: 4096)
        let limit = MemoryLimit(physicalMb: 24576)
        let logger = Logger(label: "test", minimumLevel: .info, sink: lines.sink)
        let live = HostLive(limit: limit, reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: logger, lifetime: .zero)

        #expect(await live.ceiling(warm: false) == (18432, 4096))
        reading.set(outsideMb: nil)
        #expect(await live.ceiling(warm: false) == (22528, nil))
        #expect(await live.ceiling(warm: true) == (22528, nil))
        #expect(lines.count("cannot read this Mac's memory statistics; sand counts only what its guests are given until it can") == 1)
        reading.set(outsideMb: 2048)
        #expect(await live.ceiling(warm: true) == (20480, 2048))

        let kept = HostLive(limit: limit, reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: quiet)
        #expect(await kept.outsideMb() == 2048)
        reading.set(outsideMb: 9000)
        #expect(await kept.outsideMb() == 2048)
    }

    @Test func liveCheckSaysWhichBootsLeaveTheOutsideUse() async {
        let reading = FakeHostReading(outsideMb: 8192)
        func ceiling(_ check: LiveCheck, warm: Bool) async -> Int {
            await HostLive(limit: MemoryLimit(physicalMb: 24576, liveCheck: check), reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: quiet).ceiling(warm: warm).mb
        }

        #expect(await ceiling(.all, warm: true) == 14336)
        #expect(await ceiling(.all, warm: false) == 14336)
        #expect(await ceiling(.onDemand, warm: true) == 22528)
        #expect(await ceiling(.onDemand, warm: false) == 14336)
        #expect(await ceiling(.off, warm: false) == 22528)
    }

    @Test func aGrantedWarmEntryFitsNowWithoutCountingItsOwnMemoryTwice() async throws {
        let budget = MemoryBudget(budgetMb: 22528, warmReservations: [("a", 8602), ("b", 8602)])
        try await budget.acquireWarm("a", mb: 8602, logger: quiet)

        #expect(await budget.fitsNow("a", mb: 8602, ceilingMb: 8602))
        #expect(await !budget.fitsNow("a", mb: 8602, ceilingMb: 8601))
        #expect(await !budget.fitsNow("b", mb: 8602, ceilingMb: 17203))
        #expect(await budget.fitsNow("b", mb: 8602, ceilingMb: 17204))
        #expect(await budget.heldBy(othersThan: "b") == 8602)
    }

    // The figure itself depends on what this Mac runs, so only its shape is checked here.
    @Test func thisMacsStatisticsAndProcessesCanBeRead() throws {
        let reading = SystemHostReading()
        let pages = try #require(reading.pages())

        #expect(pages.pageSize > 0)
        #expect(pages.usedBytes > 0)
        #expect(pages.usedBytes <= ProcessInfo.processInfo.physicalMemory * 2)
        #expect(!SystemHostReading.userPids().isEmpty)
        #expect(SystemHostReading.userPids().contains(getpid()))
        #expect(SystemHostReading.startTime(getpid()) != nil)
        #expect((SystemHostReading.footprint(getpid()) ?? 0) > 0)
        #expect(reading.vmProcesses(tartHome: URL(fileURLWithPath: "/nowhere")).allSatisfy { $0.footprintBytes > 0 })
    }

    @Test func aProcessThatHoldsAFileUnderTartsHomeIsTartsAndOneThatHoldsOthersIsNot() throws {
        let home = try TemporaryFolders.make("tart-home")
        let file = home.appendingPathComponent("vms/a/disk.img")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let resolved = SystemHostReading.realPath(home) + "/"

        #expect(SystemHostReading.home(of: getpid(), tartHome: resolved) == .tart)
        #expect(SystemHostReading.home(of: getpid(), tartHome: "/nowhere/") == .elsewhere)
        #expect(SystemHostReading.home(of: -1, tartHome: resolved) == .unknown)
    }
}
