import Foundation
import Synchronization
import Testing
@testable import sand

private final class Clones: Sendable {
    private let list = Mutex<[String]>([])

    var all: [String] {
        list.withLock { $0 }
    }

    func add(_ line: String) {
        list.withLock { $0.append(line) }
    }
}

@Suite(.removesTemporaryFolders)
struct ToolCacheImageMakerTests {
    private func files() throws -> ToolCacheFiles {
        ToolCacheFiles(image: try TemporaryFolders.make("images").appendingPathComponent("cache.img").path)
    }

    private func maker(_ diskutil: FakeDiskutil, attached: Set<String> = [], timeout: TimeInterval = 5, clones: Clones? = nil) -> ToolCacheImageMaker {
        ToolCacheImageMaker(
            processRunner: diskutil,
            attachment: ToolCacheAttachment(attachedImages: { attached }),
            clone: { source, destination in
                clones?.add("\(source) -> \(destination)")
                return ToolCacheDisk.systemClone(source: source, destination: destination)
            },
            timeout: timeout
        )
    }

    @Test func diskutilMakesTheImageWithAnExactByteCountAfterTheOldPathIsGone() async throws {
        let files = try files()
        let path = files.newImage("t1")
        try Data("stale".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
        let diskutil = FakeDiskutil()

        let made = try await maker(diskutil).make(files, name: "legacy", at: path)

        guard case .diskutil = made else {
            Issue.record("expected diskutil to make the image, got \(made)")
            return
        }
        #expect(diskutil.calls == [["image", "create", "blank", "--format", "RAW", "--size", "64000000000", "--volumeName", "SandToolCache-legacy", path]])
        #expect(diskutil.pathExistedWhenCalled == [false])
        #expect(ToolCacheImageMaker.problem(path) == nil)
    }

    @Test func aFailingDiskutilGivesItsStatusItsWordsAndTheTemplateCommand() async throws {
        let files = try files()
        let diskutil = FakeDiskutil(.fails(exitCode: 1, stderr: "Could not create image: Operation not permitted\n"))
        await #expect(throws: ToolCacheImageMaker.Failure(
            reason: "diskutil image create failed (exit status 1: Could not create image: Operation not permitted)",
            hint: "diskutil image create blank --format RAW --size 64000000000 --volumeName SandToolCache-legacy '\(files.template)'"
        )) {
            try await maker(diskutil).make(files, name: "legacy", at: files.newImage("t"))
        }
        #expect(!FileManager.default.fileExists(atPath: files.newImage("t")))
    }

    @Test func aDiskutilThatHangsIsStoppedAtTheLimit() async throws {
        let files = try files()
        await #expect(throws: ToolCacheImageMaker.Failure(reason: "diskutil image create did not finish within 0s", hint: ToolCacheImageMaker.templateCommand(files, name: "legacy"))) {
            try await maker(FakeDiskutil(.hangs), timeout: 0.05).make(files, name: "legacy", at: files.newImage("t"))
        }
    }

    @Test(arguments: [(Int64(4_000_000_000), true), (ToolCacheImageMaker.bytes, false)])
    func aFileOfTheWrongSizeOrWithoutAGPTFails(bytes: Int64, gpt: Bool) async throws {
        let files = try files()
        let path = files.newImage("t")
        do {
            _ = try await maker(FakeDiskutil(.makesFile(bytes: bytes, gpt: gpt))).make(files, name: "legacy", at: path)
            Issue.record("expected a failure")
        } catch let failure as ToolCacheImageMaker.Failure {
            #expect(failure.reason.hasPrefix("diskutil image create made no usable image: "))
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func aTemplateIsClonedAndDiskutilNeverRuns() async throws {
        let files = try files()
        FakeDiskutil.makeImage(files.template)
        let diskutil = FakeDiskutil()
        let clones = Clones()
        let made = try await maker(diskutil, clones: clones).make(files, name: "legacy", at: files.newImage("t"))
        #expect(made == .template(files.template))
        #expect(diskutil.calls.isEmpty)
        #expect(clones.all == ["\(files.template) -> \(files.newImage("t"))"])
    }

    @Test func aTemplateThatIsNotAnEmptyImageFails() async throws {
        let files = try files()
        try Data("not an image".utf8).writeUnsynced(to: URL(fileURLWithPath: files.template))
        do {
            _ = try await maker(FakeDiskutil()).make(files, name: "legacy", at: files.newImage("t"))
            Issue.record("expected a failure")
        } catch let failure as ToolCacheImageMaker.Failure {
            #expect(failure.reason.hasPrefix("the template is not an empty image sand can use: "))
        }
    }

    @Test func aTemplateOrNewImageThatIsHeldCountsAsAttached() async throws {
        let files = try files()
        FakeDiskutil.makeImage(files.template)
        let held = HeldLock(files.template)
        defer { held.release() }
        await #expect(throws: ToolCacheImageMaker.Failure(reason: "the template \(files.template) is attached on this Mac (opened in Finder?); eject the volume SandToolCache-legacy", hint: nil)) {
            try await maker(FakeDiskutil()).make(files, name: "legacy", at: files.newImage("t"))
        }
        #expect(ToolCacheAttachment.flockHeld(files.template))
        held.release()
        #expect(!ToolCacheAttachment.flockHeld(files.template))
    }

    @Test func anImageHdiutilListsCountsAsAttached() throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: ["images": [["image-path": "/images/cache.img"], ["image-path": "/other.dmg"]]], format: .xml, options: 0)
        #expect(ToolCacheAttachment.images(fromInfo: plist) == ["/images/cache.img", "/other.dmg"])
        #expect(ToolCacheAttachment(attachedImages: { ["/images/cache.img"] }).isAttached("/images/cache.img"))
        #expect(!ToolCacheAttachment.flockOnly.isAttached("/images/cache.img"))
        #expect(!ToolCacheAttachment(attachedImages: { ["/images/cache.img"] }).isAttached("/images/cache.img", askHdiutil: false))
    }

    @Test func anotherProbeAtTheSameMomentIsNotAnAttachedImage() throws {
        let files = try files()
        FakeDiskutil.makeImage(files.template)
        let descriptor = open(files.template, O_RDONLY)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_SH | LOCK_NB) == 0)
        #expect(!ToolCacheAttachment.flockHeld(files.template))
    }

    @Test func aHandMadeImageIsNeverAskedOfHdiutilWhenAVMBoots() throws {
        let folder = try TemporaryFolders.make("tart")
        let image = try TemporaryFolders.make("images").appendingPathComponent("cache.img").path
        try Data(count: 2_048).writeUnsynced(to: URL(fileURLWithPath: image))
        let asked = Box(0)
        let attachment = ToolCacheAttachment(attachedImages: { asked.update { $0 += 1 }; return [image] })
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: folder), refusals: ToolCacheRefusals(), attachment: attachment, building: ToolCacheBuildStatus())
        func vm(_ build: Bool?) -> Config.VM {
            Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: .off), guest: "macos", toolCache: build == true ? .built(image) : .handMade(image))
        }
        let logger = Logger(label: "host.slot", minimumLevel: .debug, sink: try LogLines().sink)
        _ = disk.prepare(vm: "slot", config: vm(nil), logger: logger)
        #expect(asked.get == 0)
        #expect(disk.prepare(vm: "slot", config: vm(true), logger: logger).isEmpty)
        #expect(asked.get == 1)
    }

    // MARK: Linux

    @Test func theLinuxImageIsANewSparseFileOf64GiBHoldingOnlyTheMarkAndZeros() throws {
        let path = try TemporaryFolders.make("linux").appendingPathComponent("linux-arm64-ubuntu24.04.new-abc.img").path

        let value = try ToolCacheImageMaker.makeLinux(at: path)

        #expect(value.count == 32 && value.allSatisfy(\.isHexDigit))
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_size == 68_719_476_736)
        #expect(Int64(info.st_blocks) * 512 < 1_048_576)
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let head = try #require(try handle.read(upToCount: 1_048_576))
        #expect(head.prefix(54) == Data("SAND-TOOL-CACHE-EMPTY \(value)".utf8))
        #expect(head.dropFirst(54).allSatisfy { $0 == 0 })
        try handle.seek(toOffset: 68_719_476_736 - 1_048_576)
        #expect(try #require(try handle.read(upToCount: 1_048_576)).allSatisfy { $0 == 0 })
        #expect(try ToolCacheImageMaker.makeLinux(at: TemporaryFolders.make("linux").appendingPathComponent("other.img").path) != value)
    }

    @Test func theLinuxImageIsNeverMadeOverAFileThatIsThere() throws {
        let path = try TemporaryFolders.make("linux").appendingPathComponent("linux-arm64-ubuntu24.04.new-abc.img").path
        try Data("someone's".utf8).writeUnsynced(to: URL(fileURLWithPath: path))

        #expect(throws: ToolCacheImageMaker.Failure.self) { try ToolCacheImageMaker.makeLinux(at: path) }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "someone's")
    }
}
