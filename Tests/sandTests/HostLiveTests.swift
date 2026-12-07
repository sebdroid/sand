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

    @Test func aGrantedEntryThatAnEarlierEntrysLaterReservationCrowdsOutQueuesAgainInConfigOrder() async throws {
        let budget = MemoryBudget(budgetMb: 20000, warmReservations: [("a", nil), ("b", nil)])
        let reading = FakeHostReading(outsideMb: 9000)
        let live = HostLive(limit: MemoryLimit(physicalMb: 22048, liveCheck: .all), reading: reading, tartHome: URL(fileURLWithPath: "/nowhere"), logger: quiet, recheck: .milliseconds(10), lifetime: .zero)
        try await budget.acquireWarm("b", mb: 12000, logger: quiet)
        let waiting = Task { try await live.waitForRoom("b", mb: 12000, budget: budget, logger: quiet) }
        defer { waiting.cancel() }
        try await waitUntil("b to read the outside use") { reading.readCount >= 2 }

        try await budget.setWarmSize("a", mb: 12000)
        reading.set(outsideMb: 0)
        try await waitUntil("b to queue behind a") { await budget.view().holders.contains { $0.name == "b" && $0.kind == .reserved } }
        try await budget.acquireWarm("a", mb: 12000, logger: quiet)
        #expect(await budget.view().holders.map(\.name) == ["a", "b"])

        await budget.release(.warm("a"))
        try await waiting.value
        #expect(await budget.view().holders == [.init(name: "b", mb: 12000, kind: .warm)])
    }

    @Test func aVMProcessIsTartsOnlyWhileItHoldsAFileUnderTartsHomeAndDeviceFilesSayNothing() {
        let home = "/Users/ci/.tart/"
        #expect(SystemHostReading.home(paths: ["/Users/ci/.tart/vms/a/disk.img", "/dev/null"], tartHome: home) == .tart)
        #expect(SystemHostReading.home(paths: ["/Users/ci/Library/other/disk.img"], tartHome: home) == .elsewhere)
        #expect(SystemHostReading.home(paths: ["/dev/null", "/dev/ttys001", ""], tartHome: home) == .unknown)
        #expect(SystemHostReading.home(paths: [], tartHome: home) == .unknown)
        #expect(SystemHostReading.home(paths: nil, tartHome: home) == .unknown)
    }

    // A tool cache builder holds the new image and its share outside Tart's home beside its own disk under it, so it is
    // one of sand's guests and the ledger counts it, not the reading of use outside them.
    @Test func aToolCacheBuilderIsOneOfSandsGuestsAndNotUseOutsideThem() {
        let paths = [
            "/Users/ci/.tart/vms/sand-tool-cache-0123456789ab/disk.img",
            "/Users/ci/.cache/sand/tool-cache/macos-arm64.new-1a2b3c4d.img",
            "/Users/ci/.cache/sand/tool-cache/macos-arm64.share-1a2b3c4d/plan.tsv",
        ]
        #expect(SystemHostReading.home(paths: paths, tartHome: "/Users/ci/.tart/") == .tart)
        let pages = HostPages(internalPages: 3 << 18, purgeablePages: 0, wiredPages: 0, compressorPages: 0, pageSize: 4096)
        #expect(OutsideUse.mb(pages: pages, processes: [VMProcess(pid: 1, footprintBytes: 2 << 30, home: .tart)]) == 1024)
    }

    @Test func aVMProcessThatReadsAsAnotherToolsBecomesTartsOnceItHoldsItsDisk() {
        let tartHome = URL(fileURLWithPath: "/nowhere/tart")
        let table = FakeProcessTable()
        table.set(pid: 100, start: 1, paths: ["/System/Library/Frameworks/Virtualization.framework/Resources/x"], footprintMb: 8192)
        let reading = SystemHostReading(table: table)
        #expect(reading.vmProcesses(tartHome: tartHome).map(\.home) == [.elsewhere])

        table.set(pid: 100, start: 1, paths: ["/nowhere/tart/vms/a/disk.img"], footprintMb: 8192)
        #expect(reading.vmProcesses(tartHome: tartHome).map(\.home) == [.tart])

        table.set(pid: 100, start: 1, paths: nil, footprintMb: 8192)
        #expect(reading.vmProcesses(tartHome: tartHome).map(\.home) == [.tart])
        #expect(table.openPathReads == 2)
    }

    @Test func aPidReusedByAnotherProcessIsReadAgain() {
        let tartHome = URL(fileURLWithPath: "/nowhere/tart")
        let table = FakeProcessTable()
        table.set(pid: 100, start: 1, paths: ["/nowhere/tart/vms/a/disk.img"], footprintMb: 4096)
        let reading = SystemHostReading(table: table)
        #expect(reading.vmProcesses(tartHome: tartHome).map(\.home) == [.tart])

        table.set(pid: 100, start: 2, paths: ["/Users/ci/other/disk.img"], footprintMb: 4096)
        #expect(reading.vmProcesses(tartHome: tartHome).map(\.home) == [.elsewhere])
    }

    // The figure itself depends on what this Mac runs, so only its shape is checked here.
    @Test func thisMacsStatisticsAndProcessesCanBeRead() throws {
        let reading = SystemHostReading()
        let pages = try #require(reading.pages())

        #expect(pages.pageSize > 0)
        #expect(pages.usedBytes > 0)
        #expect(pages.usedBytes <= ProcessInfo.processInfo.physicalMemory * 2)
        #expect(LibprocTable.userPids().contains(getpid()))
        #expect(LibprocTable().startTime(getpid()) != nil)
        #expect((LibprocTable().footprint(getpid()) ?? 0) > 0)
        #expect(reading.vmProcesses(tartHome: URL(fileURLWithPath: "/nowhere")).allSatisfy { $0.footprintBytes > 0 })
    }

    @Test func aProcessIsNamedAfterTheFileItRuns() throws {
        let executable = try #require(Bundle.main.executableURL)

        #expect(LibprocTable.executableName(getpid()) == URL(fileURLWithPath: SystemHostReading.realPath(executable)).lastPathComponent)
        #expect(LibprocTable.executableName(-1) == nil)
    }

    @Test func theOpenFilesOfAProcessShowAFileUnderTartsHome() throws {
        let home = try TemporaryFolders.make("tart-home")
        let file = home.appendingPathComponent("vms/a/disk.img")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("disk".utf8).writeUnsynced(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let resolved = SystemHostReading.realPath(home) + "/"
        let paths = LibprocTable().openPaths(getpid())

        #expect(SystemHostReading.home(paths: paths, tartHome: resolved) == .tart)
        #expect(SystemHostReading.home(paths: paths, tartHome: "/nowhere/") == .elsewhere)
        #expect(LibprocTable().openPaths(-1) == nil)
    }
}
