import Darwin
import Foundation
import Testing
@testable import sand

private let gib = 1 << 30
private let quiet = Logger(label: "test", minimumLevel: .critical)

@Suite(.removesTemporaryFolders)
struct HostDiskTests {
    private let tartHome = TemporaryFolders.path("tart")

    private func disk(free: Int, use: Int? = nil, reserve: Int = DiskLimit.defaultReserveBytes, reading: FakeDiskReading? = nil, caches: [URL] = [], lifetime: Duration = HostDisk.holdingsLifetime) -> (HostDisk, FakeDiskReading) {
        let reading = reading ?? FakeDiskReading(freeBytes: free)
        return (HostDisk(limit: DiskLimit(useBytes: use, reserveBytes: reserve), reading: reading, tartHome: tartHome, caches: { caches }, recheck: .milliseconds(20), lifetime: lifetime), reading)
    }

    @Test func theFloorDefaultsToFiveGBOfAThousandMBAndTheHostSectionSetsBoth() throws {
        #expect(DiskLimit(nil, totalBytes: 500_000_000_000) == DiskLimit(useBytes: nil, reserveBytes: 5_000_000_000))
        #expect(DiskLimit(.init(use: "40GB", reserve: "10 gb"), totalBytes: 500_000_000_000) == DiskLimit(useBytes: 40_000_000_000, reserveBytes: 10_000_000_000))
        #expect(DiskLimit(.init(use: "50%", reserve: "1GiB"), totalBytes: 500_000_000_000) == DiskLimit(useBytes: 250_000_000_000, reserveBytes: gib))
        let runner = ConfigYAML.script()
        let unlimited = try Config.load(path: writeTempFile(contents: runner + "host: { disk: unlimited }\n").path)
        #expect(unlimited.diskLimit(totalBytes: 1) == nil)
        #expect(try Config.load(path: writeTempFile(contents: runner).path).diskLimit(totalBytes: 1) == DiskLimit())
    }

    @Test func diskSizesReadInGBOfAThousandMB() {
        #expect(DiskText.describe(5_000_000_000) == "5 GB")
        #expect(DiskText.describe(5_600_000_000) == "5.6 GB")
        #expect(DiskText.describe(gib) == "1.1 GB")
        #expect(DiskText.describe(231_400_000_000) == "231 GB")
        #expect(DiskText.describe(0) == "0 GB")
    }

    @Test func aBootIsCountedAtItsAllowanceUntilItSettlesSoTwoBootsNeverSpendTheSameSpace() async {
        let (disk, _) = disk(free: DiskLimit.defaultReserveBytes + gib + gib / 2)

        #expect(await disk.admitBoot("a", warm: false) == .fits)
        #expect(await disk.admitBoot("b", warm: true) == .floor(volume: "/System/Volumes/Data", freeBytes: DiskLimit.defaultReserveBytes + gib / 2, runnerCache: false))
        await disk.settle("a")
        #expect(await disk.admitBoot("b", warm: true) == .fits)
        await disk.forget("b")
        #expect(await disk.view().freeBytes == DiskLimit.defaultReserveBytes + gib + gib / 2)
    }

    @Test func onDemandAllowancesEndOnceTheirRunnerStartsAndWarmOnesStay() async {
        let (disk, _) = disk(free: 100 * gib)
        _ = await disk.admitBoot("od1", warm: false)
        _ = await disk.admitBoot("od2", warm: false)
        _ = await disk.admitBoot("warm", warm: true)

        await disk.syncOnDemand(booting: ["od2"], alive: ["od1", "od2"])

        #expect(await disk.view().freeBytes == 100 * gib - 2 * gib)
    }

    @Test func aRunnerCacheOnAnotherVolumeNeedsTheFloorThere() async throws {
        let other = try TemporaryFolders.make("cache-volume").path
        let reading = FakeDiskReading(freeBytes: 100 * gib)
        reading.setOtherVolume(other, freeBytes: 4_200_000_000)
        let (disk, _) = disk(free: 0, reading: reading)

        #expect(await disk.admitBoot("a", warm: false, runnerCache: other + "/runner") == .floor(volume: other, freeBytes: 4_200_000_000, runnerCache: true))
        #expect(await disk.admitBoot("a", warm: false, runnerCache: tartHome.path) == .fits)
        reading.setOtherVolume(other, freeBytes: 6_000_000_000)
        #expect(await disk.admitBoot("b", warm: false, runnerCache: other + "/runner") == .fits)
    }

    @Test func theBudgetCountsCachedImagesCachesAndSandsVMsAsMeasuredAndAShortfallIsAWait() async {
        let reading = FakeDiskReading(freeBytes: 200 * gib)
        let caches = URL(fileURLWithPath: "/Users/admin/.cache/sand/actions-runner")
        reading.setAllocated(35 * gib, under: tartHome.appendingPathComponent("cache/OCIs/ghcr.io/a"))
        reading.setAllocated(gib, under: caches)
        let (disk, _) = disk(free: 0, use: 40 * gib, reading: reading, caches: [caches], lifetime: .zero)

        #expect(await disk.admitBoot("a", warm: false) == .fits)
        #expect(await disk.admitBoot("b", warm: false) == .fits)
        reading.setPrivate(gib, under: tartHome.appendingPathComponent("vms/a"))
        await disk.settle("a")
        await disk.settle("b")
        reading.setPrivate(3 * gib, under: tartHome.appendingPathComponent("vms/b"))
        let held = DiskHoldings(imagesBytes: 35 * gib, vmsBytes: 4 * gib, cachesBytes: gib)
        #expect(await disk.admitBoot("c", warm: false) == .budget(takenBytes: 40 * gib, holdings: held))
        #expect(disk.describe(.budget(takenBytes: 40 * gib, holdings: held)) == "sand takes 42.9 GB of its 42.9 GB (cached images 37.6 GB, VMs 4.3 GB, caches 1.1 GB)")

        await disk.forget("b")
        #expect(await disk.admitBoot("c", warm: false) == .fits)
    }

    @Test func theCacheWalkIsReadAtMostOnceAMinute() async {
        let reading = FakeDiskReading(freeBytes: 200 * gib)
        reading.setAllocated(10 * gib, under: tartHome.appendingPathComponent("cache/a"))
        let (disk, _) = disk(free: 0, use: 100 * gib, reading: reading)

        #expect(await disk.view().holdings.imagesBytes == 10 * gib)
        reading.setAllocated(50 * gib, under: tartHome.appendingPathComponent("cache/b"))
        #expect(await disk.view().holdings.imagesBytes == 10 * gib)
    }

    @Test func aFirstPullNeedsOnlyTheAllowanceAndARefreshNeedsRoomForASecondCopy() async throws {
        let image = "ghcr.io/acme/macos:latest"
        let cached = tartHome.appendingPathComponent("cache/OCIs/ghcr.io/acme/macos/latest")
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes + 2 * gib)
        let (disk, _) = disk(free: 0, reading: reading)

        #expect(await disk.admitPull(image) == nil)
        try FileManager.default.createDirectory(at: cached, withIntermediateDirectories: true)
        reading.setAllocated(30 * gib, under: cached.resolvingSymlinksInPath())
        #expect(await disk.admitPull(image) == "not pulling ghcr.io/acme/macos:latest yet: a refresh needs 32.2 GB beside the cached copy, and /System/Volumes/Data has 2.1 GB free above host.disk.reserve 5 GB")
        reading.set(freeBytes: DiskLimit.defaultReserveBytes + 31 * gib)
        #expect(await disk.admitPull(image) == nil)
        reading.set(freeBytes: DiskLimit.defaultReserveBytes)
        #expect(await disk.admitPull("ghcr.io/acme/new:latest") == "not pulling ghcr.io/acme/new:latest yet: /System/Volumes/Data has 0 GB free above host.disk.reserve 5 GB")
    }

    @Test func aWarmBootWaitsForTheFloorLogsOnceAndGoesWhenSpaceReturns() async throws {
        let lines = try LogLines()
        let logger = Logger(label: "test", minimumLevel: .info, sink: lines.sink)
        let (disk, reading) = disk(free: DiskLimit.defaultReserveBytes)
        let wait = Task { try await disk.waitForBoot("a", runnerCache: nil, logger: logger) }

        try await waitUntil("the wait line") { lines.count("waiting for disk: /System/Volumes/Data has 5 GB free and host.disk.reserve 5 GB stays free") == 1 }
        let reads = reading.freeReads
        try await waitUntil("three more readings") { reading.freeReads >= reads + 3 }
        #expect(lines.count("waiting for disk") == 1)
        reading.set(freeBytes: 20 * gib)
        try await wait.value
        #expect(lines.count("waiting for disk") == 1)
        #expect(lines.count("disk is free again after") == 1)
    }

    @Test func aPullUnderWayHoldsWhatItWasAdmittedForUntilItEnds() async throws {
        let (disk, _) = disk(free: DiskLimit.defaultReserveBytes + gib * 3 / 2)

        #expect(await disk.beginPull("ghcr.io/acme/a:latest") == nil)
        #expect(await disk.view().freeBytes == DiskLimit.defaultReserveBytes + gib / 2)
        #expect(await disk.beginPull("ghcr.io/acme/b:latest") != nil)
        #expect(await disk.admitBoot("a", warm: false) != .fits)

        await disk.endPull("ghcr.io/acme/a:latest")
        #expect(await disk.beginPull("ghcr.io/acme/b:latest") == nil)
    }

    @Test func tartHoldsThePullsRoomWhileItPullsAndGivesItBackAfter() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        let (disk, _) = disk(free: 20 * gib)
        let seen = EventLog()
        host.onTart("pull") { _ in seen.append("free \(await disk.view().freeBytes)") }
        host.cacheOCI([])

        try await Tart(processRunner: host, logger: quiet, pullGate: disk).pull(source: "ghcr.io/acme/a:latest")

        #expect(seen.entries == ["free \(19 * gib)"])
        #expect(await disk.view().freeBytes == 20 * gib)
    }

    // What a build wrote shows in the free space at once, so it holds only what it has not written yet: a boot is let in
    // on what is really free, and host.disk.use counts the image once.
    @Test func aBuildHoldsOnlyWhatItHasNotWrittenYet() async throws {
        let (disk, reading) = disk(free: 40_000_000_000, use: 100_000_000_000)
        let folder = try TemporaryFolders.make("github")
        #expect(await disk.admitBuild("builder", memoryBytes: 4_000_000_000, imageBytes: 20_000_000_000, folder: folder, newImagePrefix: "macos-arm64.new-", spareBytes: 10_000_000_000) == .fits)
        #expect(await disk.view().freeBytes == 16_000_000_000)
        let taken = await disk.view().takenBytes

        let image = folder.appendingPathComponent("macos-arm64.new-abcd.img")
        try Data().writeUnsynced(to: image)
        reading.setAllocated(12_000_000_000, under: image)
        reading.set(freeBytes: 28_000_000_000)
        #expect(await disk.view().freeBytes == 16_000_000_000)
        #expect(await disk.view().takenBytes == taken)
        #expect(await disk.admitBoot("macos-27-od1", warm: false) == .fits)

        await disk.forget("builder")
        #expect(await disk.view().freeBytes == 28_000_000_000 - DiskLimit.bootAllowanceBytes)
    }

    // The sealing builder of a cache with steps or a script runs in its build's place, under a name of its own.
    @Test func aBuildCountsWhatItsSealingBuilderWrites() async throws {
        let (disk, reading) = disk(free: 100 * gib, use: 200 * gib, lifetime: .zero)
        let folder = try TemporaryFolders.make("github")
        let builder = "sand-tool-cache-0123456789ab"
        #expect(await disk.admitBuild(builder, memoryBytes: gib, imageBytes: gib, folder: folder, newImagePrefix: "macos-arm64.new-", spareBytes: gib) == .fits)
        #expect(await disk.view().holdings.vmsBytes == 0)

        reading.setPrivate(2 * gib, under: tartHome.appendingPathComponent("vms/\(ToolCacheBuildSpec.sealerVM(builder: builder))"))

        #expect(await disk.view().holdings.vmsBytes == 2 * gib)
        await disk.forget(builder)
        #expect(await disk.view().holdings.vmsBytes == 0)
    }

    // The image goes on the volume of host.caches.tools, which is checked on its own when it is not Tart's.
    @Test func aBuildWhoseImageIsOnAnotherVolumeNeedsRoomThere() async throws {
        let (disk, reading) = disk(free: 100_000_000_000)
        let folder = try TemporaryFolders.make("caches")
        reading.setOtherVolume(folder.path, freeBytes: 15_000_000_000)
        let verdict = await disk.admitBuild("builder", memoryBytes: 4_000_000_000, imageBytes: 20_000_000_000, folder: folder, newImagePrefix: "macos-arm64.new-", spareBytes: 10_000_000_000)
        #expect(verdict == .floor(volume: folder.path, freeBytes: 15_000_000_000, runnerCache: false))

        reading.setOtherVolume(folder.path, freeBytes: 40_000_000_000)
        #expect(await disk.admitBuild("builder", memoryBytes: 4_000_000_000, imageBytes: 20_000_000_000, folder: folder, newImagePrefix: "macos-arm64.new-", spareBytes: 10_000_000_000) == .fits)
        #expect(await disk.view().freeBytes == 96_000_000_000)
    }

    @Test func aVMWithoutACacheKeyCountsTheDefaultRunnerFolder() throws {
        let config = try Config.load(path: writeTempFile(contents: ConfigYAML.script(vm: "{ source: { type: local, name: golden }, guest: linux }")).path)

        #expect(HostDisk.caches(config: config, only: [], detector: GuestOSDetector(tartHome: tartHome), facts: nil) == [URL(fileURLWithPath: Config.expandPath(HostConfig.Caches.defaultRunner))])
    }

    // host.disk.use counts what sand keeps for an image it builds next to the image, script entries' VMs included.
    @Test func anImageSandBuildsCountsItsDownloadsAndTemplateAndAHandMadeOneOnlyItself() throws {
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { runner: /tmp/runner, tools: /tmp/tc } }
            toolCaches:
              hand: { image: /tmp/hand.img }
            runnerTypes:
              - name: agent
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github] }
              - name: box
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [hand] }
            script:
              - { name: pool, runnerType: agent, run: ./agent.sh }
              - { name: slot, runnerType: box, run: "true" }
            """).path)

        #expect(HostDisk.caches(config: config, only: [], detector: GuestOSDetector(tartHome: tartHome), facts: nil).map(\.path) == [
            "/tmp/hand.img", "/tmp/runner", "/tmp/tc/github/downloads", "/tmp/tc/github/macos-arm64.empty.img", "/tmp/tc/github/macos-arm64.img",
        ])
    }

    // A local Linux image, noble, in this suite's Tart home, served by a type that takes github and a hand-made cache.
    private func linuxCaches(tools: String = "/tmp/tc", host: String = "") throws -> (config: Config, detector: GuestOSDetector, facts: ImageFactsStore, key: String) {
        let folder = tartHome.appendingPathComponent("vms/noble", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"os\":\"linux\"}".utf8).writeUnsynced(to: folder.appendingPathComponent("config.json"))
        let detector = GuestOSDetector(tartHome: tartHome)
        let key = try #require(ImageFactsStore.key(for: .init(type: .local, image: nil, name: "noble"), detector: detector))
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { runner: /tmp/runner, tools: \(tools) }\(host) }
            toolCaches:
              hand: { image: /tmp/hand.img }
            runnerTypes:
              - name: ubuntu
                vm: { source: { type: local, name: noble }, toolCaches: [github, hand] }
            script:
              - { name: pool, runnerType: ubuntu, run: ./agent.sh }
            """).path)
        return (config, detector, ImageFactsStore(directory: try TemporaryFolders.make("facts"), sandVersion: "test"), key)
    }

    // A Linux VM clones the image of the Ubuntu version its image's facts name, and a hand-made image is a macOS disk.
    @Test(.timeLimit(.minutes(5))) func aLinuxVMCountsTheImageOfItsUbuntuVersionOnceItsFactsNameIt() throws {
        let (config, detector, facts, key) = try linuxCaches()
        #expect(HostDisk.caches(config: config, only: [], detector: detector, facts: facts).map(\.path) == ["/tmp/runner"])

        _ = facts.update(key) { $0.os = "ubuntu 24.04"; $0.sudo = true }

        #expect(HostDisk.caches(config: config, only: [], detector: detector, facts: facts).map(\.path) == [
            "/tmp/runner", "/tmp/tc/github/downloads", "/tmp/tc/github/linux-arm64-ubuntu24.04.img",
        ])
    }

    @Test(.timeLimit(.minutes(5))) func aLinuxImageWhoseFactsArriveAfterTheStartCountsTowardHostDiskUse() async throws {
        let (config, detector, facts, key) = try linuxCaches()
        let reading = FakeDiskReading(freeBytes: 200_000_000_000)
        reading.setAllocated(20_000_000_000, under: URL(fileURLWithPath: "/tmp/tc/github/linux-arm64-ubuntu24.04.img"))
        let disk = HostDisk(
            limit: DiskLimit(useBytes: 100_000_000_000, reserveBytes: DiskLimit.defaultReserveBytes), reading: reading, tartHome: tartHome,
            caches: { HostDisk.caches(config: config, only: [], detector: detector, facts: facts) }, lifetime: .zero
        )
        #expect(await disk.view().holdings.cachesBytes == 0)

        _ = facts.update(key) { $0.os = "ubuntu 24.04"; $0.sudo = true }

        let view = await disk.view()
        #expect(view.holdings.cachesBytes == 20_000_000_000)
        #expect(view.takenBytes == 20_000_000_000)
    }

    // A refresh gives the image a key no boot has recorded facts for yet, and the images it built stay on disk.
    @Test(.timeLimit(.minutes(5))) func aLinuxVMWithoutFactsCountsTheUbuntuImagesAlreadyInItsCacheFolder() throws {
        let tools = try TemporaryFolders.make("tools")
        let github = tools.appendingPathComponent("github", isDirectory: true)
        try FileManager.default.createDirectory(at: github, withIntermediateDirectories: true)
        for name in ["linux-arm64-ubuntu22.04.img", "linux-arm64-ubuntu24.04.img", "linux-arm64-ubuntu24.04.img.lock.json", "linux-arm64-ubuntu.img", "macos-arm64.img"] {
            try Data().writeUnsynced(to: github.appendingPathComponent(name))
        }
        let (config, detector, facts, _) = try linuxCaches(tools: tools.path)

        #expect(HostDisk.caches(config: config, only: [], detector: detector, facts: facts).map(\.path) == [
            "/tmp/runner", github.appendingPathComponent("downloads").path,
            github.appendingPathComponent("linux-arm64-ubuntu22.04.img").path, github.appendingPathComponent("linux-arm64-ubuntu24.04.img").path,
        ].sorted())
    }

    @Test func aRefusedPullThroughTartStartsNoTartPull() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "a", log: log)
        let (disk, _) = disk(free: DiskLimit.defaultReserveBytes)
        let tart = Tart(processRunner: host, logger: quiet, pullGate: disk)

        await #expect(throws: PullRefused.self) { try await tart.pull(source: "ghcr.io/acme/new:latest") }
        #expect(log.count("tart pull") == 0)
    }

    // On APFS: what a fresh clone holds of its own, and how the cache walk counts links. The files are synced, so
    // their blocks are counted as they are on disk.
    @Test func aCloneHoldsNearlyNothingOfItsOwnUntilItIsWrittenAndHardLinksCountOnce() throws {
        let folder = try TemporaryFolders.make("disk")
        let original = folder.appendingPathComponent("disk.img")
        try Data(repeating: 7, count: 4 << 20).write(to: original)
        let clone = folder.appendingPathComponent("clone/disk.img")
        try FileManager.default.createDirectory(at: clone.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard clonefile(original.path, clone.path, 0) == 0 else {
            Issue.record("clonefile is not available on this volume")
            return
        }
        let reading = SystemDiskReading()

        #expect(reading.privateBytes(under: clone.deletingLastPathComponent()) < 1 << 20)
        let handle = try FileHandle(forWritingTo: clone)
        try handle.write(contentsOf: Data(repeating: 9, count: 2 << 20))
        try handle.synchronize()
        try handle.close()
        #expect(reading.privateBytes(under: clone.deletingLastPathComponent()) >= 2 << 20)

        let walk = folder.appendingPathComponent("walk")
        try FileManager.default.createDirectory(at: walk, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1 << 20).write(to: walk.appendingPathComponent("blob"))
        try FileManager.default.linkItem(at: walk.appendingPathComponent("blob"), to: walk.appendingPathComponent("hard"))
        try FileManager.default.createSymbolicLink(at: walk.appendingPathComponent("tag"), withDestinationURL: original)
        let one = reading.allocatedBytes(under: walk.appendingPathComponent("blob"))
        #expect(one >= 1 << 20)
        #expect(reading.allocatedBytes(under: walk) == one)

        #expect(reading.device(of: walk) == reading.device(of: folder))
        #expect((reading.freeBytes(at: folder) ?? 0) > 0)
        #expect((reading.totalBytes(at: folder) ?? 0) >= (reading.freeBytes(at: folder) ?? 0))
        #expect(reading.volumePath(of: folder) != nil)
    }
}
