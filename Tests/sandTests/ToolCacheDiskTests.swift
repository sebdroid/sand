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

    init(imageContents: String = "tool cache image", imageName: String = "tool-cache.img") throws {
        try self.init(imageData: Data(imageContents.utf8), imageName: imageName)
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

    var logger: Logger {
        Logger(label: "host.slot", minimumLevel: .debug, sink: lines.sink)
    }

    var disk: ToolCacheDisk {
        ToolCacheDisk(detector: GuestOSDetector(tartHome: tartHome))
    }

    func clone(_ vm: String) -> String {
        tartHome.appendingPathComponent("vms/\(vm)/\(ToolCacheDisk.cloneName(image: image))").path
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

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct ToolCacheDiskTests {
    // MARK: The clone

    @Test func theCloneLivesInTheVMsTartDirectoryWithAndWithoutTartHome() {
        let set = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "/Volumes/vms/tart"]))
        #expect(set.clonePath(vm: "macos-od1", image: "/i/tool-cache.img") == "/Volumes/vms/tart/vms/macos-od1/sand-tool-cache.img")
        let unset = ToolCacheDisk(detector: GuestOSDetector(environment: [:]))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(unset.clonePath(vm: "slot", image: "/i/tool-cache.img") == "\(home)/.tart/vms/slot/sand-tool-cache.img")
    }

    @Test func aRelativeTartHomeGivesAnAbsoluteClonePath() {
        let disk = ToolCacheDisk(detector: GuestOSDetector(environment: ["TART_HOME": "tart"]))
        #expect(disk.clonePath(vm: "slot", image: "/i/tool-cache.img").hasPrefix("/"))
    }

    @Test func theCloneKeepsTheImagesExtension() throws {
        #expect(ToolCacheDisk.cloneName(image: "/i/tools.asif") == "sand-tool-cache.asif")
        #expect(ToolCacheDisk.cloneName(image: "/i/tools.dmg") == "sand-tool-cache.dmg")
        #expect(ToolCacheDisk.cloneName(image: "/i/tools") == "sand-tool-cache")
        let h = try ToolCacheHost(imageName: "tool-cache.asif")
        try h.makeVMDirectory("slot")

        let clone = h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)

        #expect(clone?.path == h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache.asif").path)
        #expect(h.exists(h.tartHome.appendingPathComponent("vms/slot/sand-tool-cache.asif").path))
    }

    @Test func prepareClonesTheImageIntoTheVMDirectoryAndLogsTheSource() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")

        let clone = h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)

        #expect(clone?.path == h.clone("slot"))
        #expect(try String(contentsOfFile: h.clone("slot"), encoding: .utf8) == "tool cache image")
        try Data("written by a job".utf8).write(to: URL(fileURLWithPath: h.clone("slot")))
        #expect(try String(contentsOfFile: h.image, encoding: .utf8) == "tool cache image")
        #expect(h.lines.count("[info] host.slot VM slot tool cache: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aMissingImageIsOneWarningThatTheCacheIsNotReady() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try FileManager.default.removeItem(atPath: h.image)

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: the image \(h.image) is not ready (it does not exist yet)") == 1)
        #expect(h.lines.lines.count == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func aCloneThatFailsIsOneWarningAndNeverACopy() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        chmod(h.image, 0)
        defer { chmod(h.image, 0o644) }

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.lines.count == 1)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: cannot clone \(h.image) to \(h.clone("slot")): Permission denied") == 1)
        #expect(!h.exists(h.clone("slot")))
    }

    @Test func theReasonForAnotherVolumeOrNoCloneSupportIsSaid() {
        #expect(ToolCacheDisk.reason(EXDEV, vmsDirectory: "/t/vms") == "the image is not on the same volume as Tart's VMs in /t/vms, and sand never makes a full copy")
        #expect(ToolCacheDisk.reason(ENOTSUP, vmsDirectory: "/t/vms") == "the volume does not support copy-on-write clones, and sand never makes a full copy")
    }

    @Test func aMissingVMDirectoryIsNeverCreated() throws {
        let h = try ToolCacheHost()

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: its Tart directory \(h.tartHome.path)/vms/slot does not exist") == 1)
        #expect(!h.exists(h.tartHome.appendingPathComponent("vms/slot").path))
    }

    @Test func aTartHomeWithAColonIsOneWarningAndNoClone() throws {
        let h = try ToolCacheHost()
        let home = h.tartHome.appendingPathComponent("a:b")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("vms/slot"), withIntermediateDirectories: true)
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: home)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(calls.value == 0)
        #expect(h.lines.count("contains ':', which Tart reads as the start of disk options; move TART_HOME") == 1)
    }

    @Test func aLinuxGuestOrAnOptOutGetsNoCloneAndNoLine() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let calls = Calls()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in calls.add(); return 0 }

        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger) == nil)
        let source = Config.VMSource(type: .local, image: nil, name: "golden")
        let optedOut = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, toolCaches: [])
        #expect(disk.prepare(vm: "slot", config: optedOut, logger: h.logger) == nil)
        // The implicit github waits for the safeguards that decide which images may take it.
        let implicit = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, resolvedToolCaches: [.built(h.image)])
        #expect(disk.prepare(vm: "slot", config: implicit, logger: h.logger) == nil)
        #expect(disk.prepare(vm: "slot", config: h.vm(guest: "linux", toolCache: .handMade(h.image + ".missing")), logger: h.logger) == nil)
        let failing = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome)) { _, _ in EXDEV }
        #expect(failing.prepare(vm: "slot", config: h.vm(guest: "linux"), logger: h.logger) == nil)
        #expect(calls.value == 0)
        #expect(h.lines.lines.isEmpty)
    }

    @Test func aVMWhoseOwnConfigSaysLinuxGetsNoCloneAndNoLine() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        try Data(#"{"os": "linux"}"#.utf8).write(to: h.tartHome.appendingPathComponent("vms/slot/config.json"))

        #expect(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(!h.exists(h.clone("slot")))
        #expect(h.lines.lines.isEmpty)
    }

    @Test func aReadOnlyImageGivesAWritableCloneAndTheImageStaysReadOnly() async throws {
        let h = try ToolCacheHost()
        chmod(h.image, 0o444)
        try h.makeVMDirectory("slot")

        let clone = try #require(h.disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)?.path)

        #expect(access(clone, W_OK) == 0)
        #expect(access(h.image, W_OK) != 0)

        let host = FakeVMHost(vmName: "warm", tartHome: h.tartHome)
        try await makeRunner(host: host, provisionerRun: "./job.sh", toolCache: .handMade(h.image)).run()
        #expect(host.runArguments("warm")?.suffix(2) == ["--disk", "\(h.clone("warm")):sync=none"])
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
            seen.withLock { $0 = try? String(contentsOfFile: h.clone("slot"), encoding: .utf8) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        #expect(host.runArguments("slot") == ["run", "slot", "--no-graphics", "--disk", "\(h.clone("slot")):sync=none"])
        #expect(seen.withLock { $0 } == "tool cache image")
        #expect(h.lines.count("VM slot tool cache: \(h.clone("slot")) cloned from \(h.image)") == 1)
    }

    @Test func aLinuxWarmVMGetsNoCloneNoDiskAndNoWarning() async throws {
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
        #expect(h.lines.count("tool cache") == 0)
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
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: ") == 1)
        #expect(h.lines.count("tool cache") == 1)
    }

    @Test func aLeftoverVMsOldCloneIsDeletedWithItBeforeTheNewCloneIsMade() async throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot", withClone: true)
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        let seen = Mutex<String?>(nil)
        host.onStart("job.sh") { _ in
            seen.withLock { $0 = try? String(contentsOfFile: h.clone("slot"), encoding: .utf8) }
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
        #expect(h.lines.count("[warning] host.slot VM slot boots without the tool cache: tart run ended before the VM was ready with \(h.clone("slot")) attached (tart exited with code 1: \(refusal)); starting slot again without it") == 1)
        #expect(h.lines.count("[warning] host.slot tool cache image \(h.image): Tart refused it as a disk, so macOS VMs boot without the tool cache for an hour, or until the file changes or sand starts again") == 1)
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
        let first = try #require(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger))
        try FileManager.default.removeItem(atPath: first.path)
        #expect(refusals.record(first))

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger) == nil)
        #expect(h.lines.count("[debug] host.slot VM slot boots without the tool cache: Tart refused \(h.image) as a disk, and the file has not changed since; sand tries it again an hour after the refusal") == 1)
        now.advance(.seconds(3_600))

        #expect(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger)?.path == h.clone("slot"))
        #expect(h.lines.count("cloned from \(h.image)") == 2)
    }

    @Test func anImageReplacedByAnotherFileWithTheSameSizeAndTimeIsNotTheOneLeftOff() throws {
        let h = try ToolCacheHost()
        let refusals = ToolCacheRefusals()
        let before = try #require(ToolCacheDisk.stamp(of: h.image))
        _ = refusals.record(.init(path: "/t/vms/a/sand-tool-cache.img", image: h.image, stamp: before))
        let replacement = h.image + ".new"
        try Data("tool cache image".utf8).write(to: URL(fileURLWithPath: replacement))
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
        let built = h.vm(toolCache: .built(h.image))
        #expect(built.toolCache?.builds == true)
        let first = try #require(disk.prepare(vm: "slot", config: built, logger: h.logger))
        try FileManager.default.removeItem(atPath: first.path)
        #expect(refusals.record(first))
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger) == nil)

        let files = ToolCacheFiles(image: h.image)
        let new = files.newImage("build")
        try Data("tool cache image".utf8).write(to: URL(fileURLWithPath: new))
        var times = [
            timespec(tv_sec: first.stamp.modifiedSeconds, tv_nsec: first.stamp.modifiedNanoseconds),
            timespec(tv_sec: first.stamp.modifiedSeconds, tv_nsec: first.stamp.modifiedNanoseconds),
        ]
        #expect(utimensat(AT_FDCWD, new, &times, 0) == 0)
        #expect(chmod(new, 0o444) == 0)
        #expect(rename(new, h.image) == 0)

        let second = try #require(disk.prepare(vm: "slot", config: built, logger: h.logger))
        #expect(second.stamp.size == first.stamp.size && second.stamp.modifiedSeconds == first.stamp.modifiedSeconds)
        #expect(second.stamp.inode != first.stamp.inode)
        try FileManager.default.removeItem(atPath: second.path)
        #expect(refusals.record(second))
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger) == nil)
        now.advance(ToolCacheRefusals.lifetime)
        #expect(disk.prepare(vm: "slot", config: built, logger: h.logger)?.path == h.clone("slot"))
    }

    @Test func anImageReplacedWhileItsCloneIsMadeIsNotTheOneLeftOff() throws {
        let h = try ToolCacheHost()
        try h.makeVMDirectory("slot")
        let refusals = ToolCacheRefusals()
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: h.tartHome), clone: { source, destination in
            let result = ToolCacheDisk.systemClone(source: source, destination: destination)
            try? Data("a rebuilt tool cache image".utf8).write(to: URL(fileURLWithPath: source))
            return result
        }, refusals: refusals)

        let attached = try #require(disk.prepare(vm: "slot", config: h.vm(), logger: h.logger))
        #expect(refusals.record(attached))

        #expect(!refusals.contains(h.image, stamp: try #require(ToolCacheDisk.stamp(of: h.image))))
    }

    @Test func aRefusedImageStaysOffUntilTheFileChanges() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: refusal) { $0.contains("--disk") }
        host.onStart("job.sh") { call in
            if call == 2 {
                try? Data("a rebuilt tool cache image".utf8).write(to: URL(fileURLWithPath: h.image))
            }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }

        try await makeRunner(host: host, provisionerRun: "./job.sh", stopAfter: 3, logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image)).run()

        // Refused and started again, then started once without the disk, then the changed image refused and started again.
        #expect(host.runCount("slot") == 5)
        #expect(h.lines.count("cloned from \(h.image)") == 2)
        #expect(h.lines.count("[debug] host.slot VM slot boots without the tool cache: Tart refused \(h.image) as a disk, and the file has not changed since") == 1)
        #expect(h.lines.count("tart run ended before the VM was ready") == 2)
        #expect(h.lines.count("Tart refused it as a disk") == 2)
    }

    @Test func aVMThatAlsoEndsEarlyWithoutTheDiskIsStartedOnceMoreAndTheImageIsNotLeftOff() async throws {
        let h = try ToolCacheHost()
        let host = FakeVMHost(vmName: "slot", tartHome: h.tartHome)
        host.endTartRun(stderr: "Error: something else") { _ in true }
        let runner = makeRunner(host: host, provisionerRun: "./job.sh", logLevel: .debug, logSink: h.lines.sink, toolCache: .handMade(h.image))

        #expect(await earlyEndReason(runner) == .ipNotReady)
        #expect(host.runCount("slot") == 2)
        #expect(!h.exists(h.clone("slot")))
        #expect(!ToolCacheRefusals.shared.contains(h.image, stamp: try #require(ToolCacheDisk.stamp(of: h.image))))
        #expect(h.lines.count("Tart refused it as a disk") == 0)
    }

    @Test func aVMWithoutTheDiskThatEndsEarlyIsNotStartedTwice() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.endTartRun(stderr: "Error: something else") { _ in true }

        #expect(await earlyEndReason(makeRunner(host: host, provisionerRun: "./job.sh")) == .ipNotReady)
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
        #expect(h.lines.count("[warning] host.\(vm) VM \(vm) boots without the tool cache: tart run ended before the VM was ready with \(h.clone(vm)) attached (tart exited with code 1: \(refusal)); starting \(vm) again without it") == 1)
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

        #expect(await earlyEndReason(runner) == .sshNotReady)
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
        try Data("tool cache image".utf8).write(to: URL(fileURLWithPath: image))
        let types = SchedulerFixture.defaultTypes.replacingOccurrences(of: "cache: { host: CACHE }", with: "cache: { host: CACHE }\n      toolCaches: [hand]")
        let f = try await SchedulerFixture(yaml: "toolCaches: { hand: { image: \(image) } }\n" + types + "\n" + SchedulerFixture.defaultGitHub)
        let vm = "macos-27-od1"
        let clone = try #require(f.host.vmDirectory(vm)).appendingPathComponent(ToolCacheDisk.cloneName(image: image)).standardizedFileURL.path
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
        let clone = try #require(f.host.vmDirectory(od1)).appendingPathComponent(ToolCacheDisk.cloneName(image: "tool-cache.img"))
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
        .init(severity: .warning, message: "tool cache image \(image): \(problem), so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no SandToolCache volume on it; make it with diskutil image create blank --format RAW as How sand works describes.")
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
            message: "tool cache image \(image.path): it has no GPT header at byte 512, so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no SandToolCache volume on it; delete it, and sand builds it again."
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
