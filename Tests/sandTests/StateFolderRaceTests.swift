import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct StateFolderRaceTests {
    private static let rounds = 100
    private static let callers = 8

    private func mode(_ path: String) throws -> mode_t {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return info.st_mode & 0o777
    }

    private func concurrently(_ callers: Int, _ body: @Sendable (Int) throws -> Void) -> [String] {
        let failures = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: callers) { index in
            do {
                try body(index)
            } catch {
                failures.withLock { $0.append(fileErrorReason(error)) }
            }
        }
        return failures.withLock { $0 }
    }

    @Test func callersPreparingTheSameNewFolderAtOnceAllSucceed() throws {
        for _ in 0..<Self.rounds {
            let directory = TemporaryFolders.path("race").appendingPathComponent("sand", isDirectory: true)
            let failures = concurrently(Self.callers) { _ in try StateFile.prepare(directory) }
            #expect(failures.isEmpty)
            #expect(try mode(directory.path) == StateFile.directoryMode)
        }
    }

    @Test func callersPreparingAFolderTwoLevelsDownWithAPrivateParentAllSucceed() throws {
        for _ in 0..<Self.rounds {
            let state = TemporaryFolders.path("race").appendingPathComponent("sand", isDirectory: true)
            let directory = state.appendingPathComponent("warm", isDirectory: true)
            let failures = concurrently(Self.callers) { _ in try StateFile.prepare(directory, privateParent: true) }
            #expect(failures.isEmpty)
            #expect(try mode(state.path) == StateFile.directoryMode)
            #expect(try mode(directory.path) == StateFile.directoryMode)
        }
    }

    @Test func twoWarmRunnersOnAFreshStateFolderBothTakeTheirLock() throws {
        for _ in 0..<Self.rounds {
            let state = TemporaryFolders.path("race").appendingPathComponent("sand", isDirectory: true)
            let directory = WarmRecords.directory(stateDirectory: state)
            let locks = [WarmVMLock(directory: directory, vm: "macos-a"), WarmVMLock(directory: directory, vm: "macos-b")]
            let outcomes = Mutex<[WarmVMLock.Outcome]>([])
            DispatchQueue.concurrentPerform(iterations: locks.count) { index in
                let outcome = locks[index].acquire()
                outcomes.withLock { $0.append(outcome) }
            }
            #expect(outcomes.withLock { $0 } == [.acquired, .acquired])
            locks.forEach { $0.release() }
        }
    }

    // Two images built at once on a fresh state folder, by one process or two, both make sand's tool-cache folder.
    @Test func twoToolCacheBuildsOnAFreshStateFolderBothTakeTheirGuardAndMakeTheirDownloads() throws {
        for _ in 0..<Self.rounds {
            let race = TemporaryFolders.path("race")
            let root = ToolCacheGuard.root(stateDirectory: race.appendingPathComponent("sand", isDirectory: true))
            let images = ["a", "b"].map { race.appendingPathComponent("images/\($0).img").path }
            let held = Mutex<[ToolCacheGuard]>([])
            let failures = concurrently(images.count) { index in
                guard case .held(let guardHeld) = ToolCacheGuard.acquire(root: root, image: images[index]) else {
                    throw StateFileError.notADirectory(path: root.path)
                }
                held.withLock { $0.append(guardHeld) }
                try ToolCacheDownloads(folder: ToolCacheFiles(image: images[index]).downloads, fetcher: ToolCacheFetcher(http: SystemToolCacheHTTP())).prepareFolder()
            }
            #expect(failures.isEmpty)
            held.withLock { $0.forEach { $0.release() } }
        }
    }

    @Test func aFileWhereTheFolderGoesIsAnErrorAndALinkToAFolderStillWorks() throws {
        let parent = try TemporaryFolders.make("race")
        let file = parent.appendingPathComponent("file")
        try Data().writeUnsynced(to: file)
        #expect(throws: StateFileError.notADirectory(path: file.path)) {
            try StateFile.prepare(file)
        }
        let lock = WarmVMLock(directory: file, vm: "macos-a")
        #expect(lock.acquire() == .failed("cannot lock \(lock.path): \(file.path) is not a directory"))

        let elsewhere = try TemporaryFolders.make("elsewhere")
        #expect(chmod(elsewhere.path, 0o755) == 0)
        let link = parent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        try StateFile.prepare(link)
        let mode = try FileManager.default.attributesOfItem(atPath: elsewhere.path)[.posixPermissions] as? NSNumber
        #expect(mode?.uint16Value == 0o700)
        #expect(WarmVMLock(directory: link, vm: "macos-a").acquire() == .acquired)

        let nowhere = parent.appendingPathComponent("nowhere")
        try FileManager.default.createSymbolicLink(atPath: nowhere.path, withDestinationPath: parent.appendingPathComponent("missing").path)
        #expect(throws: (any Error).self) {
            try StateFile.prepare(nowhere)
        }
    }

    @Test func aFolderThatCannotBeMadeThrowsWithTheReason() throws {
        let parent = try TemporaryFolders.make("race")
        #expect(chmod(parent.path, 0o500) == 0)
        let directory = parent.appendingPathComponent("sand")
        let error = #expect(throws: (any Error).self) {
            try StateFile.prepare(directory)
        }
        #expect(error.map(fileErrorReason) == "permission denied")
    }

    @Test func vmsBootingAtOnceAllGetTheirSSHFolders() throws {
        for _ in 0..<Self.rounds {
            let store = SSHFileStore(root: TemporaryFolders.path("race").appendingPathComponent("ssh"), owner: getpid())
            let failures = concurrently(Self.callers) { index in _ = try store.create(vm: "vm\(index)") }
            #expect(failures.isEmpty)
            for folder in [store.root, store.processDirectory] {
                #expect(try mode(folder.path) == SSHFileStore.directoryMode)
            }
        }
    }
}
