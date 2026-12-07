import Darwin
import Foundation
import Synchronization
import Testing
@testable import sand

/// A Tart home whose VM folders the fake host makes and deletes, and a tool cache image beside it.
private struct ToolCacheHost {
    let tartHome: URL
    let image: String
    let lines: LogLines

    // Padded to whole sectors past the ext4 magic, since an image that cannot be a raw disk is left off.
    init(imageContents: String = "tool cache image", imageName: String = "tool-cache.img") throws {
        try self.init(imageData: ToolCacheHost.sectors(imageContents), imageName: imageName)
    }

    init(imageData: Data, imageName: String = "tool-cache.img") throws {
        tartHome = try TemporaryFolders.make("tart")
        let images = try TemporaryFolders.make("images")
        image = images.appendingPathComponent(imageName).path
        try imageData.write(to: URL(fileURLWithPath: image))
        lines = try LogLines()
    }

    /// The first sectors of a raw disk image with a GPT partition map: a protective MBR, then the GPT header.
    static var partitioned: Data {
        var data = Data(count: 4_096)
        data.replaceSubrange(512..<520, with: Data("EFI PART".utf8))
        return data
    }

    static func sectors(_ text: String) -> Data {
        var data = Data(text.utf8)
        data.append(Data(count: (512 - data.count % 512) % 512))
        data.append(Data(count: max(0, 1_536 - data.count)))
        return data
    }

    // The text a file holds, without the padding.
    func text(_ path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    var logger: Logger {
        Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
    }

    /// The lines logged, without their times.
    var said: [String] {
        lines.lines.map { String($0.split(separator: " ", maxSplits: 1).last ?? "") }
    }

    var disk: ToolCacheDisk {
        ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome))
    }

    func clone(_ vm: String, name: String = "tools") -> String {
        tartHome.appendingPathComponent("vms/\(vm)/\(ToolCacheDisk.cloneName(name: name, image: image))").path
    }

    func makeVMDirectory(_ vm: String, withClone: Bool = false) throws {
        let directory = tartHome.appendingPathComponent("vms/\(vm)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if withClone {
            try Data("clone".utf8).write(to: URL(fileURLWithPath: clone(vm)))
        }
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func vm(guest: String? = nil, toolCache: Config.ToolCache? = nil) -> Config.VM {
        Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
            guest: guest, toolCache: toolCache ?? .handMade(image)
        )
    }
}

private func coordinator(_ host: FakeVMHost) -> VMShutdownCoordinator {
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: host, logger: logger)
    return VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger)
}

private let refusal = "Error: The operation couldn't be completed. Operation not supported"

private final class Now: Sendable {
    private let instant = Mutex(ContinuousClock.now)

    var value: ContinuousClock.Instant {
        instant.withLock { $0 }
    }

    func advance(_ duration: Duration) {
        instant.withLock { $0 += duration }
    }
}

private final class Calls: Sendable {
    private let count = Mutex(0)

    var value: Int {
        count.withLock { $0 }
    }

    func add() {
        count.withLock { $0 += 1 }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheDiskTests {
    // MARK: The clone

    @Test func theCloneLivesInTheVMsTartDirectoryWithAndWithoutTartHome() {
        let set = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "/Volumes/vms/tart"]))
        #expect(set.clonePath(vm: "macos-od1", name: "github", image: "/i/tool-cache.img") == "/Volumes/vms/tart/vms/macos-od1/sand-tool-cache-github.img")
        let unset = ToolCacheDisk(detector: GuestOSDetector(environment: [:]))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(unset.clonePath(vm: "slot", name: "github", image: "/i/tool-cache.img") == "\(home)/.tart/vms/slot/sand-tool-cache-github.img")
    }

    @Test func aRelativeTartHomeGivesAnAbsoluteClonePath() {
        let disk = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "tart"]))
        #expect(disk.clonePath(vm: "slot", name: "github", image: "/i/tool-cache.img").hasPrefix("/"))
    }

    @Test func theCloneKeepsTheImagesExtension() throws {
        #expect(ToolCacheDisk.cloneName(name: "tools", image: "/i/tools.asif") == "sand-tool-cache-tools.asif")
        #expect(ToolCacheDisk.cloneName(name: "tools", image: "/i/tools.dmg") == "sand-tool-cache-tools.dmg")
        #expect(ToolCacheDisk.cloneName(name: "tools", image: "/i/tools") == "sand-tool-cache-tools")
        let h = try ToolCacheHost(imageName: "tool-cache.asif")
        try h.makeVMDirectory("slot")

        let clone = h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)

        #expect(clone.map(\.path) == [h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache-tools.asif").path])
        #expect(h.exists(h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache-tools.asif").path))
    }

    @Test func prepareClonesTheImageIntoTheVMDirectoryAndLogsTheSource() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")

        let clone = h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)

        #expect(clone.map(\.path) == [h.clone("slot")])
        #expect(h.text(h.clone("slot")) == "tool cache image")
        try Data("written by a job".utf8).write(to: URL(fileURLWithPath: h.clone("slot")))
        #expect(h.text(h.image) == "tool cache image")
        #expect(h.lines.count("[info] host.slot VM slot tool cache tools: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aMissingImageIsOneWarningThatTheCacheIsNotReady() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try FileManager.default.removeItem(atPath: h.image)

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: the image \(h.image) is not ready (it does not exist yet)") == 1)
        #expect(h.lines.lines.count == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aCloneThatFailsIsOneWarningAndNeverACopy() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        chmod(h.image, 0)
        defer { chmod(h.image, 0o644) }

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(h.lines.lines.count == 1)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: cannot clone \(h.image) to \(h.clone("slot")): Permission denied") == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func theReasonForAnotherVolumeOrNoCloneSupportIsSaid() {
        #expect(ToolCacheDisk.reason(EXDEV, vmsDirectory: "/t/vms") == "the image is not on the same volume as Tart's VMs in /t/vms, and sand never makes a full copy")
        #expect(ToolCacheDisk.reason(ENOTSUP, vmsDirectory: "/t/vms") == "the volume does not support copy-on-write clones, and sand never makes a full copy")
    }

    @Test func aMissingVMDirectoryIsNeverCreated() throws {
        let h = try ToolCacheHost()

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: its Tart directory \(h.tartHome.path)/vms/slot does not exist") == 1)
        #expect(!h.exists(h.tartHome.appendingPathComponent("vms/slot").path))
    }

    @Test func aTartHomeWithAColonIsOneWarningAndNoClone() throws {
        let h = try ToolCacheHost()
        let home = h.tartHome.appendingPathComponent("a:b")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: home)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.lines.count("contains ':', which Tart reads as the start of disk options; move TART_HOME") == 1)
    }

    @Test func aLinuxGuestOfAnImageNoBootHasShownOrAnOptOutGetsNoCloneAndNoLineAboveDebug() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger).isEmpty)
        let source = Config.VMSource(type: .local, image: nil, name: "golden")
        let optedOut = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, toolCaches: [])
        #expect(disk.prepare(vm: "slot", config: optedOut, logger: h.logger).isEmpty)
        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux", toolCache: .handMade(h.image + ".missing")), logger: h.logger).isEmpty)
        let failing = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in EXDEV }
        #expect(failing.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.lines.lines.count == 3)
        #expect(h.lines.count("[debug] host.slot VM slot: sand does not know yet which Linux image golden is; it boots without tool caches until a boot of it finds out") == 3)
    }

    @Test func aVMWhoseOwnConfigSaysLinuxGetsNoCloneAndNoLineAboveDebug() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try Data(#"{"os": "linux"}"#.utf8).write(to: h.tartHome.appendingPathComponent("vms/slot/config.json"))

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(!h.exists(h.clone("slot")))
        #expect(h.lines.lines == h.lines.lines.filter { $0.contains("[debug] host.slot VM slot: ") && $0.contains(" boots without tool caches ") })
        #expect(h.lines.lines.count == 1)
    }

    @Test func aReadOnlyImageGivesAWritableCloneAndTheImageStaysReadOnly() async throws {
        let h = try ToolCacheHost()
        chmod(h.image, 0o444)
        try h.makeVMDirectory("slot")

        let clone = try #require(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).first?.path)

        #expect(access(clone, W_OK) == 0)
        #expect(access(h.image, W_OK) != 0)

        let host = FakeVMHost(vmName: "warm", tartHome: h.tartHome)
        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: .handMade(h.image)).run()
        #expect(host.runArguments("warm")?.suffix(2) == ["--disk", "\(h.clone("warm")):sync=none"])
    }

    // MARK: Several caches and the safeguards

    private func source() -> Config.VMSource {
        .init(type: .local, image: nil, name: "golden")
    }

    /// A VM that takes the caches given, from a list it writes or as the default it takes when it writes none.
    private func vm(_ caches: [Config.ToolCache], listed: Bool = true) -> Config.VM {
        Config.VM(source: source(), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "macos", toolCaches: listed ? caches.map(\.name) : nil, resolvedToolCaches: caches)
    }

    @Test func twoCachesGiveTwoClonesInTheListsOrderEachNamedAfterItsCache() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let other = h.image.replacingOccurrences(of: "tool-cache.img", with: "other.asif")
        try ToolCacheHost.sectors("other").write(to: URL(fileURLWithPath: other))

        let attached = h.disk.prepare(vm: "slot", config: vm([.handMade(other, name: "second"), .handMade(h.image, name: "first")]), logger: h.logger)

        #expect(attached.map(\.name) == ["second", "first"])
        #expect(attached.map(\.path) == [h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache-second.asif").path, h.clone("slot", name: "first")])
        #expect(h.text(attached[0].path) == "other" && h.text(attached[1].path) == "tool cache image")
    }

    @Test func aSuspectLeftOffForAnotherReasonLeavesTheOneSuspectPlaceToTheNext() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let other = h.image.replacingOccurrences(of: "tool-cache.img", with: "other.img")
        try ToolCacheHost.sectors("other").write(to: URL(fileURLWithPath: other))
        let first = try #require(ToolCacheDisk.stamp(of: h.image))
        let second = try #require(ToolCacheDisk.stamp(of: other))
        let refusals = ToolCacheRefusals()
        refusals.suspect([.init(path: "", image: h.image, stamp: first), .init(path: "", image: other, stamp: second)])
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), refusals: refusals, hostOSBuild: "25A1")
        let facts = ImageFacts(toolCacheMount: [h.image: .init(result: "failed: no volume", image: first, hostOSBuild: "25A1")])

        let attached = disk.prepare(vm: "slot", config: vm([.handMade(h.image, name: "s1"), .handMade(other, name: "s2")]), facts: facts, logger: h.logger)

        #expect(attached.map(\.name) == ["s2"])
        #expect(h.lines.count("attaches one of those at a time") == 0)
    }

    @Test func oneMissingImageIsOneWarningAndTheOtherCacheAttaches() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let missing = h.image + ".missing"

        let attached = h.disk.prepare(vm: "slot", config: vm([.built(missing, name: "dotnet"), .handMade(h.image)]), logger: h.logger)

        #expect(attached.map(\.name) == ["tools"])
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache dotnet: its image for macos-arm64 is not built yet") == 1)
    }

    @Test func theDefaultGithubWaitsForWhatTheImagesFirstBootShows() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = Config.ToolCache.built(h.image)

        #expect(h.disk.prepare(vm: "slot", config: vm([github], listed: false), logger: h.logger).isEmpty)
        #expect(h.lines.count("[debug] host.slot VM slot boots without the default github tool cache: sand does not know yet whether image golden can grow its own disk with a cache attached; this boot finds out") == 1)
        #expect(h.lines.count("[warning]") == 0)
        #expect(!h.exists(h.clone("slot", name: "github")))
        // A list that names github takes it on an image no VM has booted yet.
        #expect(h.disk.prepare(vm: "slot", config: vm([github]), logger: h.logger).map(\.name) == ["github"])
    }

    @Test(arguments: [
        (ImageFacts(sudo: false), "no passwordless sudo"),
        (ImageFacts(sudo: true, grow: "sudo -n does not work"), "sudo -n does not work"),
        (ImageFacts(sudo: true, grow: "disk0s3 (Apple_APFS_Recovery) follows the APFS container disk0s2, so it cannot grow"), "disk0s3 (Apple_APFS_Recovery) follows the APFS container disk0s2, so it cannot grow"),
    ])
    func theDefaultGithubIsLeftOffAnImageThatCannotGrowItsDiskButAListedOneIsNot(facts: ImageFacts, note: String) throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = Config.ToolCache.built(h.image)

        #expect(h.disk.prepare(vm: "slot", config: vm([github], listed: false), facts: facts, logger: h.logger).isEmpty)
        #expect(h.lines.count("[info] host.slot VM slot boots without the default github tool cache: image golden cannot grow its own disk with a cache attached (\(note)), and the default never shrinks a VM's disk; list github in vm.toolCaches to take it anyway") == 1)
        #expect(h.disk.prepare(vm: "slot", config: vm([github]), facts: facts, logger: h.logger).map(\.name) == ["github"])
    }

    @Test(arguments: [
        ImageFacts(sudo: true),
        ImageFacts(sudo: true, grow: "ok"),
        ImageFacts(sudo: true, grow: "the APFS physical store of / cannot be found"),
        ImageFacts(sudo: true, grow: "diskutil apfs resizeContainer disk0s2 0 failed"),
    ])
    func theDefaultGithubAttachesToAnImageThatCanGrowOrFailedToOnceForAReasonTheNextBootMayNotRepeat(facts: ImageFacts) throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")

        #expect(h.disk.prepare(vm: "slot", config: vm([.built(h.image)], listed: false), facts: facts, logger: h.logger).map(\.name) == ["github"])
    }

    @Test func theDefaultGithubNotBuiltYetIsAnInfoLineAndAListedOneAWarning() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = Config.ToolCache.built(h.image + ".missing")

        #expect(h.disk.prepare(vm: "slot", config: vm([github], listed: false), facts: ImageFacts(sudo: true), logger: h.logger).isEmpty)
        #expect(h.disk.prepare(vm: "slot", config: vm([github]), logger: h.logger).isEmpty)
        #expect(h.lines.count("[info] host.slot VM slot boots without the tool cache github: its image for macos-arm64 is not built yet") == 1)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache github: its image for macos-arm64 is not built yet") == 1)
    }

    @Test func anImageThatIsNotWholeSectorsIsLeftOffBeforeAnyBoot() throws {
        let h = try ToolCacheHost(imageData: Data(count: 1_000))
        try h.makeVMDirectory("slot")
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.lines.lines.count == 1, "\(h.lines.lines)")
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: the image \(h.image) cannot be a raw disk: its size, 1000 bytes, is not a whole number of 512-byte sectors") == 1)
    }

    @Test(arguments: [false, true], [0, 512])
    func aMacOSImageTooShortForAGPTHeaderIsLeftOffBeforeAnyBoot(built: Bool, size: Int) throws {
        let h = try ToolCacheHost(imageData: Data(count: size))
        try h.makeVMDirectory("slot")
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }
        let cache = built ? Config.ToolCache.built(h.image) : .handMade(h.image)

        #expect(disk.prepare(vm: "slot", config: vm([cache]), logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.said == ["[warning] host.slot VM slot boots without the tool cache \(cache.name): the image \(h.image) cannot be a raw disk: its size, \(size) bytes, is too short: it has no GPT header at byte 512"])
    }

    @Test(arguments: [0, 1_024])
    func aLinuxImageTooShortForTheExt4MagicIsLeftOffBeforeAnyBoot(size: Int) throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"), imageData: Data(count: size))
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: linuxVM([github.cache]), facts: Self.ubuntu, logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.said == ["[warning] host.slot VM slot boots without the tool cache github: the image \(github.image) cannot be a raw disk: its size, \(size) bytes, is too short: it has no ext4 superblock magic at byte 1080"])
    }

    @Test func anEnvHoldingTheTokenKeepsTheCacheOffAndIsSaidOnceAsAWarning() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let token = try TemporaryFolders.make("token").appendingPathComponent("dotcom")
        try Data("ghp_secretvalue\n".utf8).write(to: token)
        let cache = Config.ToolCache(name: "hand", definition: .init(env: ["FEED": "https://x:ghp_secretvalue@example.test"], image: h.image), image: h.image, dotComTokenPath: token.path)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), tokenChecks: ToolCacheTokenChecks())

        #expect(disk.prepare(vm: "slot", config: vm([cache]), logger: h.logger).isEmpty)
        #expect(disk.prepare(vm: "slot", config: vm([cache]), logger: h.logger).isEmpty)
        let line = "VM slot boots without the tool cache hand: toolCaches.hand.env: FEED holds the token from host.caches.dotComTokenPath; a cache's env reaches every job, so it cannot hold a token"
        #expect(h.lines.count("[warning] host.slot \(line)") == 1)
        #expect(h.lines.count("[debug] host.slot \(line)") == 1)
        #expect(h.lines.count("ghp_secretvalue") == 0)
        let clean = Config.ToolCache(name: "hand", definition: .init(env: ["FEED": "https://example.test"], image: h.image), image: h.image, dotComTokenPath: token.path)
        #expect(disk.prepare(vm: "slot", config: vm([clean]), logger: h.logger).map(\.name) == ["hand"])
    }

    @Test func tartsOutputNamesAClonePathOnlyWhenNothingContinuesIt() {
        let a = "/vms/slot/sand-tool-cache-a"
        let output = "Error: the disk \"/vms/slot/sand-tool-cache-a-b\" cannot be opened"

        #expect(!ToolCacheDisk.names(output, path: a))
        #expect(ToolCacheDisk.names(output, path: a + "-b"))
        #expect(ToolCacheDisk.names("cannot open \(a)", path: a))
        #expect(ToolCacheDisk.names("cannot open \(a).", path: a))
        #expect(ToolCacheDisk.names("\(a)-b and \(a): refused", path: a))
        #expect(!ToolCacheDisk.names("\(a).asif refused", path: a))
    }

    @Test func theTokenCheckFollowsAChangedEnvAndAReplacedTokenFileInTheSameRun() throws {
        let h = try ToolCacheHost()
        let token = try TemporaryFolders.make("token").appendingPathComponent("dotcom")
        try Data("ghp_first\n".utf8).write(to: token)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), tokenChecks: ToolCacheTokenChecks())
        func cache(_ feed: String) -> Config.ToolCache {
            Config.ToolCache(name: "hand", definition: .init(env: ["FEED": feed], image: h.image), image: h.image, dotComTokenPath: token.path)
        }
        func attaches(_ cache: Config.ToolCache, vm name: String) throws -> Bool {
            try h.makeVMDirectory(name)
            return !disk.prepare(vm: name, config: vm([cache]), logger: h.logger).isEmpty
        }

        #expect(try attaches(cache("https://x:ghp_second@example.test"), vm: "a"))
        #expect(try !attaches(cache("https://x:ghp_first@example.test"), vm: "b"))
        try Data("ghp_second\n".utf8).write(to: token)
        #expect(try attaches(cache("https://x:ghp_first@example.test"), vm: "c"))
        #expect(try !attaches(cache("https://x:ghp_second@example.test"), vm: "d"))
    }

    @Test func aBuiltImageGivesTheGuestOnlyWhatItsLockFileRecordsAndAnyOtherImageEverything() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let cache = Config.ToolCache.built(h.image, name: "github", definition: .init(env: ["GOFLAGS": "-mod=mod"], commands: ["node": "${volume}/node/bin/node"]))
        let stamp = try #require(ToolCacheDisk.stamp(of: h.image))
        func tool(_ tool: ToolCacheBuildSpec.Tool, _ version: String) -> ToolCacheLock.Tool {
            .init(tool: tool, version: version, pattern: "*", from: "github", url: "https://example.test/\(version)", bytes: 1, sha256: "", digestChecked: true)
        }
        var lock = ToolCacheLock(
            fingerprint: "f", contentKey: "c", image: .init(inode: stamp.inode, bytes: stamp.size), builtAt: Date(), checkedAt: Date(),
            writer: .init(pid: 1, config: nil), builder: .init(source: "golden", vm: "b"), defaults: .init(value: "github"),
            tools: [tool(.node, "24.23.0"), tool(.python, "3.14.10"), tool(.python, "3.13.5")], removed: [], skipped: [],
            actions: .init(release: nil, removed: [], added: [], skipped: [])
        )
        try lock.write(to: ToolCacheFiles(image: h.image).lockFile)

        let built = try #require(h.disk.prepare(vm: "slot", config: vm([cache]), logger: h.logger).first)

        #expect(built.cache == ToolCacheGuest.Cache(
            name: "github", entries: ["node/24.23.0/arm64", "Python/3.14.10/arm64", "Python/3.13.5/arm64"],
            frameworks: ["Python.framework/3.13", "Python.framework/3.14"], env: ["GOFLAGS": "-mod=mod"], commands: ["node": "${volume}/node/bin/node"]
        ))
        lock.image.inode += 1
        try lock.write(to: ToolCacheFiles(image: h.image).lockFile)
        #expect(ToolCacheDisk.lock(of: cache, image: h.image, stamp: stamp) == nil)
        #expect(ToolCacheDisk.guestCache(cache, lock: nil, platform: .macOS).entries == nil)
        #expect(ToolCacheDisk.lock(of: .handMade(h.image), image: h.image, stamp: stamp) == nil)
    }

    // MARK: Linux guests

    private static let ubuntu = ImageFacts(os: "ubuntu 24.04", sudo: true)
    private static let uuid = "0B6C3F5E-2A41-4C8E-9D17-5E0F7A3B9C21"

    /// A cache sand builds, with its Ubuntu 24.04 image beside where its macOS image goes, and a lock file for that
    /// image as it is now unless the test says otherwise.
    private func linuxCache(_ name: String, in folder: URL, uuid: String? = ToolCacheDiskTests.uuid, inodeOffset: UInt64 = 0, toolCache: [ToolCacheLock.Entry] = [], imageData: Data? = nil) throws -> (cache: Config.ToolCache, image: String) {
        let cache = Config.ToolCache.built(folder.appendingPathComponent("\(name)/macos-arm64.img").path, name: name)
        let image = try #require(cache.image(for: .ubuntu("24.04")))
        try FileManager.default.createDirectory(atPath: (image as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (imageData ?? ToolCacheHost.sectors("ext4 \(name)")).write(to: URL(fileURLWithPath: image))
        let stamp = try #require(ToolCacheDisk.stamp(of: image))
        var lock = ToolCacheLock(
            fingerprint: "f", contentKey: "c", image: .init(inode: stamp.inode + inodeOffset, bytes: stamp.size), builtAt: Date(), checkedAt: Date(),
            writer: .init(pid: 1, config: nil), builder: .init(source: "noble", vm: "b"), defaults: .init(value: "github"),
            tools: [], removed: [], skipped: [], actions: .init(release: nil, removed: [], added: [], skipped: [])
        )
        lock.platform = ToolCachePlatform.ubuntu("24.04").stem
        lock.uuid = uuid
        lock.toolCache = toolCache
        try lock.write(to: ToolCacheFiles(image: image).lockFile)
        return (cache, image)
    }

    private func linuxVM(_ caches: [Config.ToolCache]) -> Config.VM {
        Config.VM(source: source(), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux", toolCaches: caches.map(\.name), resolvedToolCaches: caches)
    }

    @Test func aLinuxVMWithAnImageAndALockCarryingAUUIDGetsOneClonePerCacheInOrder() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let folder = try TemporaryFolders.make("caches")
        let dotnet = try linuxCache("dotnet", in: folder, toolCache: [.init(entry: "node/24.23.0/arm64", minimumOS: "13.5", madeBy: "steps")])
        let github = try linuxCache("github", in: folder, toolCache: [.init(entry: "Python/3.13.5/arm64", madeBy: "tools")])

        let attached = h.disk.prepare(vm: "slot", config: linuxVM([dotnet.cache, github.cache]), facts: Self.ubuntu, logger: h.logger)

        #expect(attached.map(\.name) == ["dotnet", "github"])
        #expect(attached.map(\.path) == ["dotnet", "github"].map { h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache-\($0).img").path })
        #expect(attached.map(\.image) == [dotnet.image, github.image])
        #expect(attached.allSatisfy { $0.platform == .ubuntu("24.04") })
        #expect(h.text(attached[0].path) == "ext4 dotnet" && h.text(attached[1].path) == "ext4 github")
        // No minimum and no framework reaches a Linux guest, and the UUID is in the form udev names the disk by.
        #expect(attached[0].cache == ToolCacheGuest.Cache(name: "dotnet", entries: ["node/24.23.0/arm64"], uuid: Self.uuid.lowercased()))
        #expect(attached[1].cache == ToolCacheGuest.Cache(name: "github", entries: ["Python/3.13.5/arm64"], uuid: Self.uuid.lowercased()))
        #expect(h.lines.count("[info] host.slot VM slot tool cache dotnet: \(attached[0].path) cloned from \(dotnet.image)") == 1)
    }

    @Test func aLinuxCloneIsPassedToTartCachedAndAMacOSOneIsNot() {
        #expect(Tart.Disk(path: "/t/vms/slot/sand-tool-cache-github.img", syncNone: true, cached: true).runArgument == "/t/vms/slot/sand-tool-cache-github.img:sync=none,caching=cached")
        #expect(Tart.Disk(path: "/t/vms/slot/sand-tool-cache-github.img", syncNone: true).runArgument == "/t/vms/slot/sand-tool-cache-github.img:sync=none")
        #expect(Tart.Disk(path: "/images/new.img", syncNone: false, cached: true).runArgument == "/images/new.img:caching=cached")
    }

    @Test(arguments: [
        (nil as ImageFacts?, "[debug] host.slot VM slot: sand does not know yet which Linux image golden is; it boots without tool caches until a boot of it finds out"),
        (ImageFacts(os: "debian 12", sudo: true), "[info] host.slot VM slot: Linux tool caches need an Ubuntu guest, and image golden is debian 12; it boots without them"),
        (ImageFacts(os: "arch", sudo: true), "[info] host.slot VM slot: Linux tool caches need an Ubuntu guest, and image golden is arch; it boots without them"),
        (ImageFacts(os: "ubuntu 24.04", sudo: false), "[info] host.slot VM slot: image golden has no passwordless sudo, which a Linux guest needs to mount tool caches; it boots without them"),
        (ImageFacts(os: "ubuntu 24.04"), "[debug] host.slot VM slot: sand does not know yet which Linux image golden is; it boots without tool caches until a boot of it finds out"),
    ])
    func aLinuxImageThatIsNotKnownToBeUbuntuWithSudoGetsNoCacheAndOneLine(facts: ImageFacts?, line: String) throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"))
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: linuxVM([github.cache]), facts: facts, logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.said == [line])
    }

    @Test func aHandMadeImageIsAMacOSDiskThatALinuxVMLeavesOffWhileItsOtherCacheAttaches() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"))

        let attached = h.disk.prepare(vm: "slot", config: linuxVM([.handMade(h.image), github.cache]), facts: Self.ubuntu, logger: h.logger)

        #expect(attached.map(\.name) == ["github"])
        #expect(!h.exists(h.clone("slot")))
        #expect(h.lines.count("[debug] host.slot VM slot boots without the tool cache tools: its image \(h.image) is a macOS disk, which Ubuntu 24.04 guests cannot use") == 1)
        #expect(h.lines.count("[warning]") == 0)
    }

    @Test(arguments: [
        (nil as String?, UInt64(0), "the lock file of IMAGE records no volume UUID, which a Linux guest mounts it by"),
        ("not-a-uuid", 0, "the lock file of IMAGE records no volume UUID, which a Linux guest mounts it by"),
        (ToolCacheDiskTests.uuid, 1, "no lock file describes its image IMAGE as it is now, so a guest would not know what to mount"),
    ])
    func aLockWithoutAUUIDOrForAnotherInodeLeavesTheLinuxCacheOffWithOneDebugLine(uuid: String?, inodeOffset: UInt64, reason: String) throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"), uuid: uuid, inodeOffset: inodeOffset)
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: linuxVM([github.cache]), facts: Self.ubuntu, logger: h.logger).isEmpty)
        #expect(calls.value == 0)
        #expect(h.said == ["[debug] host.slot VM slot boots without the tool cache github: \(reason.replacingOccurrences(of: "IMAGE", with: github.image))"])
    }

    @Test func aLinuxImageWithNoLockFileIsLeftOffAtDebugAndOneNotBuiltYetAsOnMacOS() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"))
        try FileManager.default.removeItem(atPath: ToolCacheFiles(image: github.image).lockFile)

        #expect(h.disk.prepare(vm: "slot", config: linuxVM([github.cache]), facts: Self.ubuntu, logger: h.logger).isEmpty)
        try FileManager.default.removeItem(atPath: github.image)
        #expect(h.disk.prepare(vm: "slot", config: linuxVM([github.cache]), facts: Self.ubuntu, logger: h.logger).isEmpty)
        #expect(h.said == [
            "[debug] host.slot VM slot boots without the tool cache github: no lock file describes its image \(github.image) as it is now, so a guest would not know what to mount",
            "[warning] host.slot VM slot boots without the tool cache github: its image for linux-arm64-ubuntu24.04 is not built yet",
        ])
    }

    @Test func aMacOSVMTakesTheMacOSImageAndNotTheLinuxOneBesideIt() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let github = try linuxCache("github", in: try TemporaryFolders.make("caches"))
        try ToolCacheHost.sectors("apfs").write(to: URL(fileURLWithPath: github.cache.image))

        let attached = try #require(h.disk.prepare(vm: "slot", config: vm([github.cache]), logger: h.logger).first)

        #expect(attached.image == github.cache.image)
        #expect(attached.platform == .macOS)
        #expect(attached.cache.uuid == nil)
        #expect(h.text(attached.path) == "apfs")
    }

    // MARK: tart run

    @Test func theDiskIsPassedAfterTheSharesWithoutSync() throws {
        let host = FakeVMHost(vmName: "slot")
        let tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        var options = Tart.RunOptions(directoryMounts: [Tart.DirectoryMount(hostPath: "/src", name: "src", readOnly: true)], noAudio: false, noGraphics: true, noClipboard: false, nested: false)
        options.disks = [Tart.Disk(path: "/t/vms/slot/sand-tool-cache.img", syncNone: true), Tart.Disk(path: "/images/new.img", syncNone: false)]
        _ = try tart.run(name: "slot", options: options)
        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics", "--dir", "src:/src:ro", "--disk", "/t/vms/slot/sand-tool-cache.img:sync=none", "--disk", "/images/new.img"])

        _ = try tart.run(name: "slot")
        #expect(host.runArguments("slot")?.contains("--disk") == false)
    }

    // MARK: Warm VMs

    @Test func aWarmMacOSVMBootsWithItsCloneAttached() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let seen = Mutex<String?>(nil)
        host.onStart("job.sh") { _ in
            seen.withLock { $0 = h.text(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics", "--disk", "\(h.clone("slot")):sync=none"])
        #expect(seen.withLock { $0 } == "tool cache image")
        #expect(h.lines.count("VM slot tool cache tools: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aLinuxWarmVMOfAnImageNoBootHasShownGetsNoCloneNoDiskAndNoLineAboveDebug() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onStart("job.sh") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, guest: "linux", toolCache: .handMade(h.image)).run()

        #expect(host.runArguments("slot")?.contains("--disk") == false)
        #expect(!cloned.withLock { $0 })
        #expect(h.lines.count("tool cache") == 1)
        #expect(h.lines.count("[debug] host.slot VM slot: sand does not know yet which Linux image golden is; it boots without tool caches until a boot of it finds out") == 1)
    }

    @Test(arguments: [false, true])
    func aMissingImageOrAFailedCloneIsOneWarningAndANormalBoot(failClone: Bool) async throws {
        let h = try ToolCacheHost()
        if failClone {
            chmod(h.image, 0)
        } else {
            try FileManager.default.removeItem(atPath: h.image)
        }
        defer { chmod(h.image, 0o644) }
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let ran = Calls()
        host.onStart("job.sh") { _ in
            ran.add()
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        // With stopAfter 1, a run that charged a restart backoff ends run() with an error instead.
        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        #expect(ran.value == 1)
        #expect(host.runArguments("slot")?.contains("--disk") == false)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: ") == 1)
        #expect(h.lines.count("tool cache") == 1)
    }

    @Test func aLeftoverVMsOldCloneIsDeletedWithItBeforeTheNewCloneIsMade() async throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot", withClone: true)
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let seen = Mutex<String?>(nil)
        host.onStart("job.sh") { _ in
            seen.withLock { $0 = h.text(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: .handMade(h.image)).run()

        #expect(seen.withLock { $0 } == "tool cache image")
    }

    // MARK: A disk Tart refuses

    @Test func aWarmVMWhoseDiskTartRefusesStartsAgainWithoutItAndRunsTheJob() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: refusal) { $0.contains("--disk") }
        let cloned = Mutex<Bool?>(nil)
        host.onStart("job.sh") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        // With stopAfter 1, a run that charged a restart backoff ends run() with an error instead.
        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        #expect(host.runCount("slot") == 2)
        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics"])
        #expect(cloned.withLock { $0 } == false)
        #expect(host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.isEmpty)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache tools: tart run ended before the VM was ready with \(h.clone("slot")) attached (tart exited with code 1: \(refusal)); starting slot again without it") == 1)
        #expect(h.lines.count("[warning] host.slot tool cache image \(h.image): Tart refused it as a disk, so macOS VMs boot without the tool cache tools for an hour, or until the file changes or sand starts again") == 1)
        #expect(h.lines.count(refusal) == 1)
    }

    @Test func aRefusalIsRecordedOncePerVersionOfTheImage() {
        let refusals = ToolCacheRefusals()
        let first = ToolCacheDisk.Attached(path: "/t/vms/a/sand-tool-cache.img", image: "/i/tools.img", stamp: .init(size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0))
        let sameVersion = ToolCacheDisk.Attached(path: "/t/vms/b/sand-tool-cache.img", image: first.image, stamp: first.stamp)
        let rebuilt = ToolCacheDisk.Attached(path: first.path, image: first.image, stamp: .init(size: 1, modifiedSeconds: 1, modifiedNanoseconds: 1))

        #expect(refusals.record(first))
        #expect(!refusals.record(sameVersion))
        #expect(refusals.contains(first.image, stamp: first.stamp))
        #expect(!refusals.contains(first.image, stamp: rebuilt.stamp))
        #expect(refusals.record(rebuilt))
        #expect(!refusals.contains(first.image, stamp: first.stamp))
    }

    @Test func aRefusalLastsAnHourAndOneAfterThatIsRecordedAgain() {
        let now = Now()
        let refusals = ToolCacheRefusals(now: { now.value })
        let disk = ToolCacheDisk.Attached(path: "/t/vms/a/sand-tool-cache.img", image: "/i/tools.img", stamp: .init(size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0))

        #expect(ToolCacheRefusals.lifetime == .seconds(3_600))
        #expect(refusals.record(disk))
        now.advance(.seconds(3_599))
        #expect(refusals.contains(disk.image, stamp: disk.stamp))
        #expect(!refusals.record(disk))
        now.advance(.seconds(3_599))
        #expect(refusals.contains(disk.image, stamp: disk.stamp))
        now.advance(.seconds(1))
        #expect(!refusals.contains(disk.image, stamp: disk.stamp))
        #expect(refusals.record(disk))
        #expect(refusals.contains(disk.image, stamp: disk.stamp))
    }

    @Test func aRefusedImageIsClonedAgainAnHourLater() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let now = Now()
        let refusals = ToolCacheRefusals(now: { now.value })
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), refusals: refusals)
        let first = try #require(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).first)
        try FileManager.default.removeItem(atPath: first.path)
        #expect(refusals.record(first))

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).isEmpty)
        #expect(h.lines.count("[debug] host.slot VM slot boots without the tool cache tools: Tart refused \(h.image) as a disk, and the file has not changed since; sand tries it again an hour after the refusal") == 1)
        now.advance(.seconds(3_600))

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).first?.path == h.clone("slot"))
        #expect(h.lines.count("cloned from \(h.image)") == 2)
    }

    @Test func anImageReplacedByAnotherFileWithTheSameSizeAndTimeIsNotTheOneLeftOff() throws {
        let h = try ToolCacheHost()
        let refusals = ToolCacheRefusals()
        let before = try #require(ToolCacheDisk.stamp(of: h.image))
        _ = refusals.record(.init(path: "/t/vms/a/sand-tool-cache.img", image: h.image, stamp: before))
        let replacement = h.image + ".new"
        try ToolCacheHost.sectors("tool cache image").write(to: URL(fileURLWithPath: replacement))
        var times = [
            timespec(tv_sec: before.modifiedSeconds, tv_nsec: before.modifiedNanoseconds),
            timespec(tv_sec: before.modifiedSeconds, tv_nsec: before.modifiedNanoseconds),
        ]
        #expect(utimensat(AT_FDCWD, replacement, &times, 0) == 0)
        #expect(rename(replacement, h.image) == 0)

        let after = try #require(ToolCacheDisk.stamp(of: h.image))
        #expect(after.size == before.size && after.modifiedSeconds == before.modifiedSeconds && after.modifiedNanoseconds == before.modifiedNanoseconds)
        #expect(!refusals.contains(h.image, stamp: after))
    }

    // A build renames a new, read-only file into place, which may match the old one's size and time. The refusal of
    // the old image ends at once, and one of the new image is a warning again and still lasts only an hour.
    @Test func aBuildThatRenamesANewImageIntoPlaceEndsTheRefusalOfTheOldOne() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let now = Now()
        let refusals = ToolCacheRefusals(now: { now.value })
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), refusals: refusals)
        let built = h.vm(toolCache: .built(h.image, name: "tools"))
        #expect(built.resolvedToolCaches.first?.builds == true)
        let first = try #require(disk.prepare(vm: "slot", config: built, logger: h.logger).first)
        try FileManager.default.removeItem(atPath: first.path)
        #expect(refusals.record(first))
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger).isEmpty)

        let files = ToolCacheFiles(image: h.image)
        let new = files.newImage("build")
        try ToolCacheHost.sectors("tool cache image").write(to: URL(fileURLWithPath: new))
        var times = [
            timespec(tv_sec: first.stamp.modifiedSeconds, tv_nsec: first.stamp.modifiedNanoseconds),
            timespec(tv_sec: first.stamp.modifiedSeconds, tv_nsec: first.stamp.modifiedNanoseconds),
        ]
        #expect(utimensat(AT_FDCWD, new, &times, 0) == 0)
        #expect(chmod(new, 0o444) == 0)
        #expect(rename(new, h.image) == 0)

        let second = try #require(disk.prepare(vm: "slot", config: built, logger: h.logger).first)
        #expect(second.stamp.size == first.stamp.size && second.stamp.modifiedSeconds == first.stamp.modifiedSeconds)
        #expect(second.stamp.inode != first.stamp.inode)
        try FileManager.default.removeItem(atPath: second.path)
        #expect(refusals.record(second))
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger).isEmpty)
        now.advance(ToolCacheRefusals.lifetime)
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger).first?.path == h.clone("slot"))
    }

    @Test func anImageReplacedWhileItsCloneIsMadeIsNotTheOneLeftOff() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let refusals = ToolCacheRefusals()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), clone: { source, destination in
            let result = ToolCacheDisk.systemClone(source: source, destination: destination)
            try? ToolCacheHost.sectors("a rebuilt tool cache image").write(to: URL(fileURLWithPath: source))
            return result
        }, refusals: refusals)

        let attached = try #require(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger).first)
        #expect(refusals.record(attached))

        #expect(!refusals.contains(h.image, stamp: try #require(ToolCacheDisk.stamp(of: h.image))))
    }

    @Test func aRefusedImageStaysOffUntilTheFileChanges() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: refusal) { $0.contains("--disk") }
        host.onStart("job.sh") { call in
            if call == 2 {
                try? ToolCacheHost.sectors("a rebuilt tool cache image").write(to: URL(fileURLWithPath: h.image))
            }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", stopAfter: 3, logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        // Refused and started again, then started once without the disk, then the changed image refused and started again.
        #expect(host.runCount("slot") == 5)
        #expect(h.lines.count("cloned from \(h.image)") == 2)
        #expect(h.lines.count("[debug] host.slot VM slot boots without the tool cache tools: Tart refused \(h.image) as a disk, and the file has not changed since") == 1)
        #expect(h.lines.count("tart run ended before the VM was ready") == 2)
        #expect(h.lines.count("Tart refused it as a disk") == 2)
    }

    @Test func aVMThatAlsoEndsEarlyWithoutTheDiskIsStartedOnceMoreAndTheImageIsNotLeftOff() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: "Error: something else") { _ in true }
        let runner = makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image))

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.ipNotReady)")
        #expect(host.runCount("slot") == 2)
        #expect(!h.exists(h.clone("slot")))
        #expect(!ToolCacheRefusals.shared.contains(h.image, stamp: try #require(ToolCacheDisk.stamp(of: h.image))))
        #expect(h.lines.count("Tart refused it as a disk") == 0)
    }

    @Test func aVMWithoutTheDiskThatEndsEarlyIsNotStartedTwice() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.endTartRun(stderr: "Error: something else") { _ in true }

        #expect(await firstFailure(makeRunner(host: host, provisionerRun: "./job.sh")) == "boot: \(OnDemandRunnerError.ipNotReady)")
        #expect(host.runCount("slot") == 1)
    }

    @Test func aBootCancelledWhileTartRefusesTheDiskIsNotStartedAgain() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: refusal) { arguments in
            withUnsafeCurrentTask { $0?.cancel() }
            return arguments.contains("--disk")
        }
        let runner = makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image))

        await #expect(throws: CancellationError.self) {
            try await runner.run()
        }

        #expect(host.runCount("slot") == 1)
        #expect(h.lines.count("[warning] host.slot tart run for slot exited: ") == 1)
        #expect(h.lines.count("again without it") == 0)
        #expect(!ToolCacheRefusals.shared.contains(h.image, stamp: try #require(ToolCacheDisk.stamp(of: h.image))))
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func anOnDemandVMWhoseDiskTartRefusesStartsAgainWithoutItAndTheNextVMLeavesItOff() async throws {
        let h = try ToolCacheHost()
        let vm = OnDemandFixture.vm
        let f = try await OnDemandFixture(tartHome: h.tartHome, toolCache: .handMade(h.image), logSink: h.lines.sink)
        f.host.endTartRun(stderr: refusal) { $0.contains("--disk") }

        try await f.startListening()

        #expect(f.host.runCount(vm) == 2)
        #expect(f.host.runArguments(vm)?.contains("--disk") == false)
        #expect(!h.exists(h.clone(vm)))
        #expect(h.lines.count("[warning] host.\(vm) VM \(vm) boots without the tool cache tools: tart run ended before the VM was ready with \(h.clone(vm)) attached (tart exited with code 1: \(refusal)); starting \(vm) again without it") == 1)
        #expect(h.lines.count("Tart refused it as a disk") == 1)
        #expect(h.lines.count(refusal) == 1)

        let next = try await OnDemandFixture(tartHome: try TemporaryFolders.make("tart"), toolCache: .handMade(h.image))
        next.host.endTartRun(stderr: refusal) { $0.contains("--disk") }
        try await next.startListening()

        #expect(next.host.runCount(vm) == 1)
        #expect(next.host.runArguments(vm)?.contains("--disk") == false)
        await next.tracker.shutdownTeardown()
        await f.tracker.shutdownTeardown()
    }

    // MARK: Every teardown path removes the clone

    @Test func aWarmVMsNormalEndRemovesItsClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onStart("job.sh") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: .handMade(h.image)).run()

        #expect(cloned.withLock { $0 })
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aWarmVMWhoseBootFailsLosesItsClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let cloned = Mutex(false)
        host.onExec("true") { _ in
            cloned.withLock { $0 = h.exists(h.clone("slot")) }
            throw sshFailure(exitCode: 255)
        }
        let runner = makeRunner(
            host: host, provisionerRun: "./job.sh",
            ssh: Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 1),
            toolCache: .handMade(h.image)
        )

        #expect(await firstFailure(runner) == "boot: \(OnDemandRunnerError.sshNotReady)")
        #expect(cloned.withLock { $0 })
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aSignalShutdownRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        try h.makeVMDirectory("slot", withClone: true)
        let shutdown = coordinator(host)
        await shutdown.activate(name: "slot")

        await Run.stopRunners(Task {}, slots: [WarmSlot(control: RunnerControl(), coordinator: shutdown)])

        #expect(!h.exists(h.clone("slot")))
    }

    @Test func theShutdownBeforeAReloadRestartRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let root = try TemporaryFolders.make("run")
        let key = root.appendingPathComponent("app.pem")
        try Data(testKeyPEM.utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = try Config.load(path: writeTempFile(contents: """
            toolCaches: { hand: { image: \(h.image) } }
            runners:
              - name: plain
                vm: { source: { type: local, name: golden }, toolCaches: [hand] }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyPath: \(key.path), runnerName: plain } }
            """).path)
        let host = FakeVMHost(vmName: "unused", tracksClones: true, tartHome: h.tartHome)
        let detector = GuestOSDetector(tartHome: h.tartHome)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: host,
            guestDetector: detector,
            stateDirectory: root.appendingPathComponent("state"),
            keys: try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: [], guest: { detector.guest(for: $0) })),
            demandSession: FakeGitHubSession(),
            logger: Logger(label: "sand", minimumLevel: .critical)
        )
        try h.makeVMDirectory("plain", withClone: true)
        await setup.warmSlots[0].coordinator.activate(name: "plain")

        // ServeLoop stops the setup this way before it replaces the process.
        _ = await setup.stop(Task {})

        #expect(!h.exists(h.clone("plain")))
    }

    @Test func sandDestroyRemovesTheClone() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        try h.makeVMDirectory("slot", withClone: true)
        let config = Config(runners: [Config.RunnerConfig(
            name: "slot", vm: h.vm(), provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil),
            preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )])
        let logger = Logger(label: "test", minimumLevel: .critical)

        try await Destroy.destroy(
            config: config,
            validationErrors: [],
            tart: Tart(processRunner: host, logger: logger),
            stateDirectory: TemporaryFolders.path("state"),
            registrations: { _ in FakeRegistrations(log: EventLog()) },
            logger: logger
        )

        #expect(!h.exists(h.clone("slot")))
    }

    // MARK: On-demand VMs

    @Test func anOnDemandMacOSVMBootsWithItsCloneAndItsNormalEndRemovesIt() async throws {
        let h = try ToolCacheHost()
        let f = try await OnDemandFixture(tartHome: h.tartHome, toolCache: .handMade(h.image))
        let vm = OnDemandFixture.vm

        try await f.startListening()
        #expect(f.host.runArguments(vm)?.suffix(2) == ["--disk", "\(h.clone(vm)):sync=none"])
        #expect(h.exists(h.clone(vm)))
        f.listener.print("Running job: build")
        try await f.waitForPhase("busy")
        f.listener.end(exitCode: 0)
        try await f.waitForPhase("gone")

        #expect(!h.exists(h.clone(vm)))
    }

    @Test func anOnDemandVMStoppedAtShutdownLosesItsClone() async throws {
        let h = try ToolCacheHost()
        let f = try await OnDemandFixture(tartHome: h.tartHome, toolCache: .handMade(h.image))
        try await f.startListening()
        #expect(h.exists(h.clone(OnDemandFixture.vm)))

        // The scheduler's shutdown, for a signal or a reload, ends with this for every runner it tracks.
        await f.tracker.shutdownTeardown()

        #expect(!h.exists(h.clone(OnDemandFixture.vm)))
    }

    @Test func anOnDemandVMTheSchedulerBootsGetsItsCloneAndTheGuestStepAndLosesTheCloneWhenItEnds() async throws {
        let image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try ToolCacheHost.sectors("tool cache image").write(to: URL(fileURLWithPath: image))
        let types = SchedulerFixture.defaultTypes.replacingOccurrences(of: "cache: { host: CACHE }", with: "cache: { host: CACHE }\n      toolCaches: [hand]")
        let f = try await SchedulerFixture(yaml: "toolCaches: { hand: { image: \(image) } }\n" + types + "\n" + SchedulerFixture.defaultGitHub)
        let vm = "macos-27-od1"
        let clone = try #require(f.host.vmDirectory(vm)).appendingPathComponent(ToolCacheDisk.cloneName(name: "hand", image: image)).standardizedFileURL.path
        f.host.onExec("SAND_TC_ROOT") { [log = f.log] _ in
            log.append("tool cache step")
            return succeeded("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 failed=0\n")
        }
        f.demand.setJobs([f.job(7001)])

        await f.scheduler.step()
        try await f.listen(session: 1, vm: vm)

        #expect(f.host.runArguments(vm)?.suffix(2) == ["--disk", "\(clone):sync=none"])
        #expect(FileManager.default.fileExists(atPath: clone))
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
        #expect(try f.index("tart run \(vm)") < f.index("tool cache step"))
        #expect(try f.index("tool cache step") < f.index("run.sh started"))
        f.sessions.session(1).print("Running job: build")
        try await f.waitForPhase(vm, "busy")
        f.demand.setJobs([])
        f.sessions.session(1).end(exitCode: 0)
        try await f.waitForPhase(vm, nil)
        try await f.waitFor("the clone to go with the VM") { !FileManager.default.fileExists(atPath: clone) }
    }

    @Test func theCleanupOfARecordedVMAtStartRemovesItsClone() async throws {
        let od1 = "macos-27-od1"
        let f = try await SchedulerFixture(state: OnDemandState(pid: 1, runners: [SchedulerFixture.record(od1)]))
        try await f.runVM(od1)
        let clone = try #require(f.host.vmDirectory(od1)).appendingPathComponent(ToolCacheDisk.cloneName(name: "github", image: "tool-cache.img"))
        try Data("clone left by a killed sand".utf8).write(to: clone)
        await f.slots.addKept(od1)

        let work = Task { await f.scheduler.run() }
        try await f.waitFor("the record to go") { (try? f.recorded(od1)) == nil }
        work.cancel()
        await work.value

        #expect(!FileManager.default.fileExists(atPath: clone.path))
    }

    // MARK: sand doctor

    private func doctorLines(image: String, disk: ToolCacheDisk, guest: String = "macos") async throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let path = try writeTempFile(contents: """
            toolCaches: { hand: { image: \(image) } }
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, guest: \(guest), toolCaches: [hand] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path
        let lines = Mutex<[String]>([])
        let issues = try await Doctor.parse(["--config", path]).checkConfig(.given(path), toolCacheDisk: disk) { line in
            lines.withLock { $0.append(line) }
        }
        return (lines.withLock { $0 }.filter { $0.contains("tool cache image") }, issues.filter { $0.message.contains("tool cache image") })
    }

    @Test func doctorSaysAnImageOnTartsVolumeCanBeCloned() async throws {
        let h = try ToolCacheHost(imageData: ToolCacheHost.partitioned)
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.lines == ["- tool cache image \(h.image): exists and can be cloned into \(h.tartHome.path)/vms"])
        #expect(checked.issues.isEmpty)
    }

    @Test func theVolumeOfAFolderNotMadeYetIsTheVolumeOfItsNearestParent() throws {
        let folder = try TemporaryFolders.make("volume")
        #expect(ToolCacheDisk.device(of: folder.path) != nil)
        #expect(ToolCacheDisk.device(of: folder.appendingPathComponent("vms/not-yet").path) == ToolCacheDisk.device(of: folder.path))
    }

    @Test func doctorSaysAMissingImageDoesNotExistYet() async throws {
        let h = try ToolCacheHost()
        try FileManager.default.removeItem(atPath: h.image)
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.lines == ["- tool cache image \(h.image): does not exist yet; macOS VMs boot without the tool cache until it does"])
        #expect(checked.issues.isEmpty)
    }

    @Test func doctorSaysNothingAboutAnImageOnlyALinuxVMNames() async throws {
        let h = try ToolCacheHost()
        try FileManager.default.removeItem(atPath: h.image)
        let checked = try await doctorLines(image: h.image, disk: h.disk, guest: "linux")
        #expect(checked.lines.isEmpty)
        #expect(checked.issues.isEmpty)
    }

    @Test func doctorSaysAnImageOnAnotherVolumeCannotBeClonedAndWarns() async throws {
        let h = try ToolCacheHost(imageData: ToolCacheHost.partitioned)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), volume: { path in
            path.hasPrefix(h.tartHome.path) ? 2 : 1
        })
        let checked = try await doctorLines(image: h.image, disk: disk)
        let line = "tool cache image \(h.image): exists, but it is not on the same volume as Tart's VMs in \(h.tartHome.path)/vms, so it cannot be cloned there"
        #expect(checked.lines == ["- \(line)"])
        #expect(checked.issues == [.init(severity: .warning, message: "\(line); macOS VMs boot without the tool cache.")])
    }

    private static func formatWarning(_ image: String, _ problem: String) -> ConfigValidationIssue {
        .init(severity: .warning, message: "tool cache image \(image): \(problem), so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no SandToolCache-hand volume on it; make it with diskutil image create blank --format RAW as How sand works describes.")
    }

    @Test func doctorWarnsAboutAnImageWhoseSizeIsNotWholeSectors() async throws {
        let h = try ToolCacheHost(imageData: ToolCacheHost.partitioned + Data(count: 100))
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.lines == ["- tool cache image \(h.image): exists and can be cloned into \(h.tartHome.path)/vms"])
        #expect(checked.issues == [Self.formatWarning(h.image, "its size, 4196 bytes, is not a whole number of 512-byte sectors")])
    }

    @Test(arguments: [0, 512, 4_096])
    func doctorWarnsAboutAnImageWithNoGPTHeader(size: Int) async throws {
        let h = try ToolCacheHost(imageData: Data(count: size))
        let checked = try await doctorLines(image: h.image, disk: h.disk)
        #expect(checked.issues == [Self.formatWarning(h.image, "it has no GPT header at byte 512")])
    }

    // sand made a built image, so the way out is to have it made again, not a diskutil command.
    @Test func doctorTellsTheOwnerOfABuiltImageThatIsNoDiskImageToDeleteIt() async throws {
        let h = try ToolCacheHost()
        let tools = try TemporaryFolders.make("tool-cache")
        let image = tools.appendingPathComponent("github/macos-arm64.img")
        try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 4_096).write(to: image)
        let path = try writeTempFile(contents: """
            host: { caches: { tools: \(tools.path) } }
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github] }
            github:
              - appId: 1
                privateKeyPath: /dev/null
                organizations: [acme]
            """).path
        let issues = try await Doctor.parse(["--config", path]).checkConfig(.given(path), toolCacheDisk: h.disk) { _ in }
        #expect(issues.filter { $0.message.contains("raw disk image") } == [.init(
            severity: .warning,
            message: "tool cache image \(image.path): it has no GPT header at byte 512, so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no SandToolCache-github volume on it; delete it, and sand builds it again."
        )])
    }

    @Test func theFormatLookReadsOnlyAndAnUnreadableImageGivesNoFormatWarning() throws {
        let h = try ToolCacheHost(imageData: Data(count: 4_096))
        let before = try #require(ToolCacheDisk.stamp(of: h.image))
        #expect(ToolCacheDisk.formatProblem(image: h.image) == "it has no GPT header at byte 512")
        #expect(ToolCacheDisk.stamp(of: h.image) == before)
        chmod(h.image, 0)
        defer { chmod(h.image, 0o644) }
        #expect(ToolCacheDisk.formatProblem(image: h.image) == nil)
        #expect(ToolCacheDisk.formatProblem(image: h.image + ".missing") == nil)
        #expect(ToolCacheDisk.formatProblem(image: h.tartHome.path) == nil)
    }
}
