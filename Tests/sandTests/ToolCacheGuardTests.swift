import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ToolCacheGuardTests {
    private struct Place {
        let root: URL
        let image: String
        let host: FakeVMHost
        let lines: LogLines

        init() throws {
            root = try TemporaryFolders.make("state").appendingPathComponent("tool-cache")
            image = try TemporaryFolders.make("images").appendingPathComponent("cache.img").path
            host = FakeVMHost(vmName: "slot", tracksClones: true, tartHome: try TemporaryFolders.make("tart"))
            lines = try LogLines()
        }

        var files: ToolCacheFiles {
            ToolCacheFiles(image: image)
        }

        var directory: URL {
            ToolCacheGuard.directory(root: root, image: image)
        }

        var leftovers: ToolCacheLeftovers {
            ToolCacheLeftovers(
                root: root,
                tart: Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical)),
                attachment: .flockOnly,
                logger: Logger(label: "host.sand", minimumLevel: .debug, sink: lines.sink),
                now: { Date(timeIntervalSince1970: 10_000) }
            )
        }

        func held() throws -> ToolCacheGuard {
            guard case .held(let held) = ToolCacheGuard.acquire(root: root, image: image) else {
                throw CancellationError()
            }
            return held
        }

        func leaveABuild() throws {
            host.place(ToolCacheBuildSpec.builderVM(image: image), running: true)
            try Data("half".utf8).writeUnsynced(to: URL(fileURLWithPath: files.newImage("abc")))
            try FileManager.default.createDirectory(at: files.share("abc"), withIntermediateDirectories: true)
            try Data("old".utf8).writeUnsynced(to: URL(fileURLWithPath: image))
        }
    }

    @Test func aSecondOpenOfTheGuardCannotTakeItWhileTheFirstHoldsIt() throws {
        let p = try Place()
        let first = try p.held()
        guard case .busy(let record) = ToolCacheGuard.acquire(root: p.root, image: p.image) else {
            Issue.record("the second open must find the guard busy")
            return
        }
        #expect(record?.pid == getpid())
        #expect(record?.builderVM == ToolCacheBuildSpec.builderVM(image: p.image))
        #expect(ToolCacheGuard.holder(p.directory)?.pid == getpid())
        first.release()
        #expect(ToolCacheGuard.holder(p.directory) == nil)
        let again = try p.held()
        again.release()
    }

    @Test func theGuardFolderIsPrivateAndNamedFromTheImagesRealPath() throws {
        let p = try Place()
        let held = try p.held()
        defer { held.release() }
        var info = stat()
        stat(p.directory.path, &info)
        #expect(info.st_mode & 0o777 == 0o700)
        let link = try TemporaryFolders.make("link").appendingPathComponent("images")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: p.image).deletingLastPathComponent())
        #expect(ToolCacheBuildSpec.id(image: link.appendingPathComponent("cache.img").path) == ToolCacheBuildSpec.id(image: p.image))
    }

    @Test func aRecordOfAProcessThatEndedIsNoHolder() throws {
        let p = try Place()
        try StateFile.prepare(p.directory, privateParent: true)
        let record = ToolCacheGuard.Record(pid: 999_999, processStart: 1, image: p.image, builderVM: "vm", since: Date(timeIntervalSince1970: 1_000))
        try OnDemandStateStore.encoder().encode(record).writeUnsynced(to: p.directory.appendingPathComponent("guard"))
        #expect(ToolCacheGuard.read(p.directory) == record)
        #expect(ToolCacheGuard.holder(p.directory) == nil)
    }

    // MARK: Leftovers

    @Test func cleanupRemovesTheBuilderVMTheNewImageAndTheShare() async throws {
        let p = try Place()
        try p.leaveABuild()
        let held = try p.held()
        defer { held.release() }

        let removed = await p.leftovers.clean(image: p.image, listed: nil)

        #expect(!p.host.isListed(ToolCacheBuildSpec.builderVM(image: p.image)))
        #expect(!FileManager.default.fileExists(atPath: p.files.newImage("abc")))
        #expect(!FileManager.default.fileExists(atPath: p.files.share("abc").path))
        #expect(FileManager.default.fileExists(atPath: p.image))
        #expect(removed.count == 3)
        #expect(p.lines.count("tool cache build: removed what a stopped build left: VM \(ToolCacheBuildSpec.builderVM(image: p.image))") == 1)
    }

    @Test func cleanupAtStartLeavesABuildAnotherProcessHolds() async throws {
        let p = try Place()
        try p.leaveABuild()
        let other = try p.held()
        defer { other.release() }

        await p.leftovers.cleanAll(listed: nil)

        #expect(p.host.isListed(ToolCacheBuildSpec.builderVM(image: p.image)))
        #expect(FileManager.default.fileExists(atPath: p.files.newImage("abc")))
    }

    @Test func cleanupAtStartReachesAnImageTheConfigNoLongerNames() async throws {
        let p = try Place()
        try p.leaveABuild()
        let held = try p.held()
        held.release()

        await p.leftovers.cleanAll(listed: nil)

        #expect(!p.host.isListed(ToolCacheBuildSpec.builderVM(image: p.image)))
        #expect(!FileManager.default.fileExists(atPath: p.files.newImage("abc")))
    }

    @Test func cleanupRemovesTheSealingBuilderAStoppedBuildLeftAndLeavesOneAnotherProcessHolds() async throws {
        let p = try Place()
        let sealer = ToolCacheBuildSpec.sealerVM(builder: ToolCacheBuildSpec.builderVM(image: p.image))
        p.host.place(sealer, running: true)
        let other = try p.held()

        await p.leftovers.cleanAll(listed: nil)

        #expect(p.host.isListed(sealer))
        other.release()
        let held = try p.held()
        defer { held.release() }

        let removed = await p.leftovers.clean(image: p.image, listed: nil, keep: .claims)

        #expect(!p.host.isListed(sealer))
        #expect(removed == ["VM \(sealer)"])
    }

    @Test func aBuilderVMNoImageKnowsIsDeletedAtStart() async throws {
        let p = try Place()
        p.host.place("sand-tool-cache-0123456789ab", running: true)
        p.host.place("someone-else", running: true)
        await p.leftovers.cleanAll(listed: nil)
        #expect(!p.host.isListed("sand-tool-cache-0123456789ab"))
        #expect(p.host.isListed("someone-else"))
    }

    @Test func aBuilderVMWhoseBuildStartedAfterTheListWasReadIsLeftAlone() async throws {
        let p = try Place()
        let vm = ToolCacheBuildSpec.builderVM(image: p.image)
        p.host.place(vm, running: true)
        let other = try p.held()
        defer { other.release() }
        // A state folder that cannot be listed stands for one another process made after the known images were read.
        chmod(p.root.path, 0o311)
        defer { chmod(p.root.path, 0o700) }
        #expect(ToolCacheGuard.knownImages(root: p.root).isEmpty)

        await p.leftovers.cleanAll(listed: nil)

        #expect(p.host.isListed(vm))
    }

    // MARK: A build that stopped

    private func attempt(_ p: Place, startedAt: Date = Date(timeIntervalSince1970: 5_000), newImage: String? = nil, newInode: UInt64? = nil) throws {
        try StateFile.prepare(p.directory, privateParent: true)
        try ToolCacheAttempt(image: p.image, state: .running, fingerprint: "f", startedAt: startedAt, pid: 1, builderVM: "vm", step: "install Node 24.23.0", newImage: newImage, newInode: newInode).write(p.directory)
    }

    private func lock(_ p: Place, inode: UInt64, builtAt: Date) throws {
        try ToolCacheLock(
            fingerprint: "f", contentKey: "k", image: .init(inode: inode, bytes: 1), builtAt: builtAt, checkedAt: builtAt,
            writer: .init(pid: 1), builder: .init(source: "golden", vm: "vm"), defaults: .init(value: "github"),
            tools: [], removed: [], skipped: [], actions: .init(release: nil, removed: [], added: [], skipped: [])
        ).write(to: p.files.lockFile)
    }

    @Test func aRunningAttemptBecomesAFailureThatBacksOff() async throws {
        let p = try Place()
        try attempt(p)
        let held = try p.held()
        defer { held.release() }
        await p.leftovers.clean(image: p.image, listed: [])
        let settled = try #require(ToolCacheAttempt.read(p.directory))
        #expect(settled.state == .failed)
        #expect(settled.reason == "sand stopped during the build")
        #expect(settled.failures == 1)
        #expect(settled.retryAt == Date(timeIntervalSince1970: 10_600))
    }

    @Test func aKillBetweenTheLockFileAndTheRenameIsFinished() async throws {
        let p = try Place()
        try Data("old".utf8).writeUnsynced(to: URL(fileURLWithPath: p.image))
        let newImage = p.files.newImage("abc")
        try Data("new".utf8).writeUnsynced(to: URL(fileURLWithPath: newImage))
        let inode = try #require(toolCacheFileIdentity(newImage)).inode
        try lock(p, inode: inode, builtAt: Date(timeIntervalSince1970: 6_000))
        try attempt(p, newImage: newImage, newInode: inode)
        let held = try p.held()
        defer { held.release() }

        await p.leftovers.clean(image: p.image, listed: [])

        #expect(try String(contentsOfFile: p.image, encoding: .utf8) == "new")
        #expect(toolCacheFileIdentity(p.image)?.inode == inode)
        #expect(ToolCacheAttempt.read(p.directory) == nil)
    }

    @Test func aKillAfterTheRenameLeavesNoFailure() async throws {
        let p = try Place()
        try Data("built".utf8).writeUnsynced(to: URL(fileURLWithPath: p.image))
        try lock(p, inode: try #require(toolCacheFileIdentity(p.image)).inode, builtAt: Date(timeIntervalSince1970: 6_000))
        try attempt(p)
        let held = try p.held()
        defer { held.release() }
        await p.leftovers.clean(image: p.image, listed: [])
        #expect(ToolCacheAttempt.read(p.directory) == nil)
    }
}
