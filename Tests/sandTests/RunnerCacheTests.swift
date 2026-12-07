import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import sand

private final class FakeDownloader: @unchecked Sendable {
    private let lock = NSLock()
    private let payload: Data
    private let delayNanoseconds: UInt64
    private var urls: [URL] = []

    init(payload: Data, delayNanoseconds: UInt64 = 0) {
        self.payload = payload
        self.delayNanoseconds = delayNanoseconds
    }

    var requested: [URL] {
        lock.withLock { urls }
    }

    func download(_ url: URL) async throws -> URL {
        lock.withLock { urls.append(url) }
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        let file = TemporaryFolders.path("download")
        try payload.writeUnsynced(to: file)
        return file
    }
}

/// Each unpack call: where it unpacked, and whether the tree's final name existed while it ran.
private final class UnpackLog: Sendable {
    private let state = Mutex<[(destination: String, finalExisted: Bool)]>([])

    var count: Int {
        state.withLock { $0.count }
    }

    var destinations: [String] {
        state.withLock { $0.map(\.destination) }
    }

    var finalExisted: [Bool] {
        state.withLock { $0.map(\.finalExisted) }
    }

    func record(_ destination: String, finalExisted: Bool) {
        state.withLock { $0.append((destination, finalExisted)) }
    }
}

private final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { gate -> Bool in
                if gate.open {
                    return true
                }
                gate.waiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func open() {
        let waiters = state.withLock { gate -> [CheckedContinuation<Void, Never>] in
            gate.open = true
            let waiting = gate.waiters
            gate.waiters = []
            return waiting
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private func offline(_ url: URL) async throws -> URL {
    throw URLError(.notConnectedToInternet)
}

@Suite(.removesTemporaryFolders)
struct RunnerCacheTests {
    private let payload = Data("runner tarball".utf8)
    private var digest: String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    private func makeDirectory() throws -> String {
        try TemporaryFolders.make("cache").path
    }

    private func write(_ contents: String, to directory: String, _ name: String) throws {
        try Data(contents.utf8).writeUnsynced(to: URL(fileURLWithPath: (directory as NSString).appendingPathComponent(name)))
    }

    @Test func platformMapping() {
        #expect(RunnerAsset.platform(os: "Darwin", arch: "arm64") == "osx-arm64")
        #expect(RunnerAsset.platform(os: "Linux", arch: "aarch64") == "linux-arm64")
        #expect(RunnerAsset.platform(os: "Linux", arch: "x86_64") == "linux-x64")
        #expect(RunnerAsset.platform(os: "FreeBSD", arch: "amd64") == nil)
        #expect(RunnerAsset(platform: "osx-arm64", version: "2.331.0").url.absoluteString == "https://github.com/actions/runner/releases/download/v2.331.0/actions-runner-osx-arm64-2.331.0.tar.gz")
    }

    @Test func downloadsVerifiesAndReusesTarball() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let downloader = FakeDownloader(payload: payload)
        let cache = RunnerCache(download: downloader.download)
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.331.0")

        let first = try await cache.verifiedTarball(directory: directory, asset: asset, digest: digest)
        let second = try await cache.verifiedTarball(directory: directory, asset: asset, digest: digest)

        #expect(first == (directory as NSString).appendingPathComponent(asset.name))
        #expect(second == first)
        #expect(downloader.requested == [asset.url])
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)) == payload)
        #expect(try String(contentsOfFile: first + ".sha256", encoding: .utf8) == digest)
    }

    @Test func digestMismatchLeavesNothingInCache() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let cache = RunnerCache(download: FakeDownloader(payload: Data("tampered".utf8)).download)
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.331.0")

        do {
            _ = try await cache.verifiedTarball(directory: directory, asset: asset, digest: digest)
            Issue.record("expected digest mismatch")
        } catch RunnerCacheError.digestMismatch {
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory) == [])
    }

    @Test func tamperedCachedTarballIsReplaced() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.331.0")
        try write("tampered", to: directory, asset.name)
        try write(digest, to: directory, asset.name + ".sha256")
        let downloader = FakeDownloader(payload: payload)

        let path = try await RunnerCache(download: downloader.download).verifiedTarball(directory: directory, asset: asset, digest: digest)

        #expect(downloader.requested.count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == payload)
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let downloader = FakeDownloader(payload: payload, delayNanoseconds: 100_000_000)
        let cache = RunnerCache(download: downloader.download)
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.331.0")
        let digest = digest

        let paths = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask { try await cache.verifiedTarball(directory: directory, asset: asset, digest: digest) }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }

        #expect(Set(paths).count == 1)
        #expect(downloader.requested.count == 1)
    }

    @Test func newestVerifiedTarballSkipsUnverifiedEntries() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try write("runner tarball", to: directory, "actions-runner-osx-arm64-2.330.0.tar.gz")
        try write(digest, to: directory, "actions-runner-osx-arm64-2.330.0.tar.gz.sha256")
        try write("guest written", to: directory, "actions-runner-osx-arm64-2.331.0.tar.gz")
        try write("runner tarball", to: directory, "actions-runner-osx-arm64-2.332.0.tar.gz")
        try write(digest, to: directory, "actions-runner-osx-arm64-2.332.0.tar.gz.sha256")
        try write("other platform", to: directory, "actions-runner-linux-x64-2.340.0.tar.gz")

        let newest = RunnerCache.newestVerifiedTarball(directory: directory, platform: "osx-arm64")
        #expect(newest?.version == "2.332.0")

        try write("tampered", to: directory, "actions-runner-osx-arm64-2.332.0.tar.gz")
        #expect(RunnerCache.newestVerifiedTarball(directory: directory, platform: "osx-arm64")?.version == "2.330.0")
        #expect(RunnerCache.newestVerifiedTarball(directory: directory, platform: "osx-x64") == nil)
    }

    @Test func prunesOlderVersionsOfSamePlatform() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        for version in ["2.327.0", "2.328.0", "2.329.0", "2.330.0"] {
            try write("old", to: directory, "actions-runner-osx-arm64-\(version).tar.gz")
            try write("old", to: directory, "actions-runner-osx-arm64-\(version).tar.gz.sha256")
        }
        try write("other", to: directory, "actions-runner-linux-x64-2.300.0.tar.gz")
        let cache = RunnerCache(download: FakeDownloader(payload: payload).download)

        _ = try await cache.verifiedTarball(directory: directory, asset: RunnerAsset(platform: "osx-arm64", version: "2.331.0"), digest: digest)

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: directory))
        #expect(remaining == [
            "actions-runner-osx-arm64-2.331.0.tar.gz", "actions-runner-osx-arm64-2.331.0.tar.gz.sha256",
            "actions-runner-osx-arm64-2.330.0.tar.gz", "actions-runner-osx-arm64-2.330.0.tar.gz.sha256",
            "actions-runner-osx-arm64-2.329.0.tar.gz", "actions-runner-osx-arm64-2.329.0.tar.gz.sha256",
            "actions-runner-linux-x64-2.300.0.tar.gz"
        ])
    }

    private func entries(_ cache: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted()
    }

    private func treePath(_ cache: URL, _ tarball: VerifiedTarball) -> String {
        cache.appendingPathComponent(RunnerCache.treeName(platform: tarball.platform, version: tarball.version, digest: tarball.digest)).path
    }

    @Test func unpackedTreeIsMadeOnceAtomicallyAndReused() async throws {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("tree"))
        let tarball = try verifiedTarball(in: cache)
        let final = treePath(cache, tarball)
        let log = UnpackLog()
        let runnerCache = RunnerCache(download: offline, unpack: { archive, destination in
            log.record(destination, finalExisted: FileManager.default.fileExists(atPath: final))
            try await RunnerCache.unpack(archive, destination)
        })

        let first = try await runnerCache.unpackedTree(directory: cache.path, tarball: tarball)
        let second = try await runnerCache.unpackedTree(directory: cache.path, tarball: tarball)

        #expect(first == final)
        #expect(second == final)
        #expect(log.count == 1)
        #expect(log.finalExisted == [false])
        for destination in log.destinations {
            #expect((destination as NSString).deletingLastPathComponent == cache.path)
            #expect((destination as NSString).lastPathComponent.hasPrefix("."))
        }
        #expect(try String(contentsOfFile: final + "/bin/Runner.Listener", encoding: .utf8) == "bin/Runner.Listenerosx-arm64\n")
        #expect(try entries(cache).filter { $0.hasPrefix(".") } == [])
    }

    @Test func aTreeIsKeyedByTheArchiveDigest() async throws {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("tree"))
        let runnerCache = RunnerCache(download: offline)
        let old = try await runnerCache.unpackedTree(directory: cache.path, tarball: try verifiedTarball(in: cache))
        let archive = cache.appendingPathComponent(RunnerAsset(platform: "osx-arm64", version: "2.330.0").name)
        try await makeRunnerArchive(at: archive, marker: "rebuilt")
        try Data(try RunnerCache.sha256(ofFileAt: archive.path).utf8).writeUnsynced(to: URL(fileURLWithPath: archive.path + ".sha256"))

        let new = try await runnerCache.unpackedTree(directory: cache.path, tarball: try verifiedTarball(in: cache))

        #expect(new != old)
        #expect(!FileManager.default.fileExists(atPath: old))
        #expect(try String(contentsOfFile: new + "/bin/Runner.Listener", encoding: .utf8) == "bin/Runner.Listenerrebuilt\n")
    }

    @Test func concurrentBootsUnpackOnce() async throws {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("tree"))
        let tarball = try verifiedTarball(in: cache)
        let log = UnpackLog()
        let gate = Gate()
        let runnerCache = RunnerCache(download: offline, unpack: { archive, destination in
            log.record(destination, finalExisted: false)
            await gate.wait()
            try await RunnerCache.unpack(archive, destination)
        })
        let directory = cache.path

        let first = Task { try await runnerCache.unpackedTree(directory: directory, tarball: tarball) }
        while log.count == 0 {
            await Task.yield()
        }
        let second = Task { try await runnerCache.unpackedTree(directory: directory, tarball: tarball) }
        for _ in 0..<10_000 where log.count < 2 {
            await Task.yield()
        }
        gate.open()
        let paths = [try await first.value, try await second.value]

        #expect(log.count == 1)
        #expect(Set(paths) == [treePath(cache, tarball)])
    }

    @Test func aTreeAnotherProcessFinishedFirstIsUsed() async throws {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("tree"))
        let tarball = try verifiedTarball(in: cache)
        let final = treePath(cache, tarball)
        let runnerCache = RunnerCache(download: offline, unpack: { archive, destination in
            try await RunnerCache.unpack(archive, destination)
            try FileManager.default.createDirectory(atPath: final, withIntermediateDirectories: false)
            try await RunnerCache.unpack(archive, final)
            try Data("theirs".utf8).writeUnsynced(to: URL(fileURLWithPath: final + "/marker"))
        })

        let path = try await runnerCache.unpackedTree(directory: cache.path, tarball: tarball)

        #expect(path == final)
        #expect(try String(contentsOfFile: final + "/marker", encoding: .utf8) == "theirs")
        #expect(try entries(cache).filter { $0.hasPrefix(".") } == [])
    }

    @Test(arguments: ["externals", "bin"])
    func aDamagedTreeIsMadeAgain(removed: String) async throws {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("tree"))
        let tarball = try verifiedTarball(in: cache)
        let log = UnpackLog()
        let runnerCache = RunnerCache(download: offline, unpack: { archive, destination in
            log.record(destination, finalExisted: false)
            try await RunnerCache.unpack(archive, destination)
        })
        let made = try await runnerCache.unpackedTree(directory: cache.path, tarball: tarball)
        try FileManager.default.removeItem(atPath: made + "/" + removed)

        let path = try await runnerCache.unpackedTree(directory: cache.path, tarball: tarball)

        #expect(path == made)
        #expect(log.count == 2)
        for entry in ["bin/Runner.Listener", "run.sh", "externals/node24/bin/node"] {
            #expect(FileManager.default.fileExists(atPath: path + "/" + entry))
        }
        #expect(try entries(cache).filter { $0.hasPrefix(".") } == [])
    }

    // The first archive is not gzip at all; the second unpacks but has no externals folder.
    @Test(arguments: [false, true])
    func anArchiveThatIsNotARunnerLeavesNoTree(unpacks: Bool) async throws {
        let cache = try verifiedRunnerCache(in: try TemporaryFolders.make("tree"))
        let archive = cache.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz")
        if unpacks {
            try await makeRunnerArchive(at: archive, files: ["run.sh", "bin/Runner.Listener"])
            try Data(try RunnerCache.sha256(ofFileAt: archive.path).utf8).writeUnsynced(to: URL(fileURLWithPath: archive.path + ".sha256"))
        }
        let tarball = try verifiedTarball(in: cache)

        await #expect(throws: RunnerCacheError.self) {
            _ = try await RunnerCache(download: offline).unpackedTree(directory: cache.path, tarball: tarball)
        }
        #expect(try entries(cache) == ["actions-runner-osx-arm64-2.330.0.tar.gz", "actions-runner-osx-arm64-2.330.0.tar.gz.sha256"])
    }

    @Test func aPrunedArchiveTakesItsTreeWithIt() async throws {
        let directory = try TemporaryFolders.make("tree")
        var cache = directory
        var trees: [String: String] = [:]
        let runnerCache = RunnerCache(download: offline)
        for version in ["2.330.0", "2.331.0", "2.332.0"] {
            cache = try await runnerArchiveCache(in: directory, version: version)
            trees[version] = try await runnerCache.unpackedTree(directory: cache.path, tarball: try verifiedTarball(in: cache, version: version))
        }
        let newest = TemporaryFolders.path("newest")
        try await makeRunnerArchive(at: newest, marker: "2.333.0")
        let payload = try Data(contentsOf: newest)
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.333.0")

        _ = try await RunnerCache(download: FakeDownloader(payload: payload).download)
            .verifiedTarball(directory: cache.path, asset: asset, digest: try RunnerCache.sha256(ofFileAt: newest.path))

        #expect(!FileManager.default.fileExists(atPath: cache.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz").path))
        #expect(!FileManager.default.fileExists(atPath: cache.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz.sha256").path))
        #expect(!FileManager.default.fileExists(atPath: try #require(trees["2.330.0"])))
        #expect(FileManager.default.fileExists(atPath: try #require(trees["2.331.0"])))
        #expect(FileManager.default.fileExists(atPath: try #require(trees["2.332.0"])))
        #expect(try entries(cache).filter { $0.hasPrefix(".") } == [])
    }

    // An unpacked runner whose archive dropped out of the kept versions stays while a VM that Tart still lists booted
    // with it, and goes once that VM is gone.
    @Test func aTreeAVMStillUsesIsKeptUntilTheVMIsGone() async throws {
        let directory = try TemporaryFolders.make("tree")
        let listed = Mutex<Set<String>>(["slot"])
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) { listed.withLock { $0 } }
        var cache = directory
        var made: [String: String] = [:]
        let runnerCache = RunnerCache(download: offline, trees: trees)
        for version in ["2.330.0", "2.331.0", "2.332.0"] {
            cache = try await runnerArchiveCache(in: directory, version: version)
            made[version] = try await runnerCache.unpackedTree(directory: cache.path, tarball: try verifiedTarball(in: cache, version: version))
        }
        let oldest = try #require(made["2.330.0"])
        trees.cloned(vm: "slot", tree: (oldest as NSString).lastPathComponent)
        trees.cloned(vm: "gone", tree: (try #require(made["2.331.0"]) as NSString).lastPathComponent)
        let newest = TemporaryFolders.path("newest")
        try await makeRunnerArchive(at: newest, marker: "2.333.0")
        let asset = RunnerAsset(platform: "osx-arm64", version: "2.333.0")

        _ = try await RunnerCache(download: FakeDownloader(payload: try Data(contentsOf: newest)).download, trees: trees)
            .verifiedTarball(directory: cache.path, asset: asset, digest: try RunnerCache.sha256(ofFileAt: newest.path))

        #expect(!FileManager.default.fileExists(atPath: cache.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz").path))
        #expect(FileManager.default.fileExists(atPath: oldest))
        #expect(!FileManager.default.fileExists(atPath: trees.directory.appendingPathComponent("gone.json").path))

        listed.withLock { $0 = [] }
        RunnerCache.pruneTrees(directory: cache.path, platform: "osx-arm64", keep: await trees.inUse())

        #expect(!FileManager.default.fileExists(atPath: oldest))
        #expect(!FileManager.default.fileExists(atPath: trees.directory.appendingPathComponent("slot.json").path))
    }

    @Test func everyNamedTreeIsKeptWhenTartCannotBeAsked() async throws {
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) { nil }
        trees.cloned(vm: "a", tree: "tree-a")
        trees.cloned(vm: "b", tree: "tree-b")

        #expect(await trees.inUse() == ["tree-a", "tree-b"])
        trees.remove(vm: "a")
        #expect(await trees.inUse() == ["tree-b"])
    }

    // A VM between choosing its tree and its clone is not in Tart's list yet, so another boot's prune must not take
    // its tree or treat it as left over.
    @Test func aVMNotClonedYetKeepsItsTreeThroughAnotherBootsPrune() async throws {
        let listed = Mutex<Set<String>>(["other"])
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) { listed.withLock { $0 } }
        let file = trees.directory.appendingPathComponent("booting.json").path
        trees.reserve(vm: "booting", tree: "tree-a")

        #expect(await trees.inUse() == ["tree-a"])
        #expect(!FileManager.default.fileExists(atPath: file))

        listed.withLock { $0.insert("booting") }
        trees.record(vm: "booting")
        #expect(FileManager.default.fileExists(atPath: file))
        #expect(await trees.inUse() == ["tree-a"])
    }

    @Test func aReleasedTreeIsNoLongerKept() async throws {
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) { [] }
        trees.reserve(vm: "booting", tree: "tree-a")
        trees.release(vm: "booting")
        trees.record(vm: "booting")

        #expect(await trees.inUse() == [])
        #expect(!FileManager.default.fileExists(atPath: trees.directory.appendingPathComponent("booting.json").path))
    }

    // The tree file goes only once the VM is gone: after a delete, or when the VM is missing although the delete failed.
    @Test(arguments: [(false, true, false), (true, true, true), (true, false, false)])
    func theDestroyerRemovesTheTreeFileOnlyOnceTheVMIsGone(deleteFails: Bool, listed: Bool, fileKept: Bool) async throws {
        let host = FakeVMHost(vmName: "slot", tracksClones: true)
        let tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        if listed {
            try await tart.clone(source: "golden", name: "slot")
        }
        let trees = RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) { nil }
        trees.cloned(vm: "slot", tree: "tree-a")
        if deleteFails {
            host.failTart("delete", times: 1)
        }

        _ = try? await VMDestroyer(tart: tart, logger: Logger(label: "test", minimumLevel: .critical), runnerTrees: trees).destroy(name: "slot")

        #expect(FileManager.default.fileExists(atPath: trees.directory.appendingPathComponent("slot.json").path) == fileKept)
    }

    @Test func aStagingFolderIsSweptOnlyOnceItIsAnHourOld() throws {
        let cache = try TemporaryFolders.make("tree")
        let staging = cache.appendingPathComponent(".actions-runner-osx-arm64-2.330.0.unpacked-abc.\(UUID().uuidString)")
        let removing = cache.appendingPathComponent(".actions-runner-osx-arm64-2.329.0.unpacked-abc.\(UUID().uuidString).removing")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: removing, withIntermediateDirectories: false)

        RunnerCache.pruneTrees(directory: cache.path, platform: "osx-arm64", now: Date().addingTimeInterval(1_800))
        #expect(try entries(cache) == [staging.lastPathComponent])

        RunnerCache.pruneTrees(directory: cache.path, platform: "osx-arm64", now: Date().addingTimeInterval(7_200))
        #expect(try entries(cache) == [])
    }
}

extension RunnerTreeFiles {
    /// What a boot does for a VM whose clone exists: the tree reserved before the clone moves to the VM's file.
    func cloned(vm: String, tree: String) {
        reserve(vm: vm, tree: tree)
        record(vm: vm)
    }
}
