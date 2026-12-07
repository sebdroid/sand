import Foundation
import Synchronization
import Testing
@testable import sand

/// Every folder a test makes under the user's temp folder comes from here and is removed when the test ends,
/// by the `.removesTemporaryFolders` trait every suite carries. Names start with `sand-tests-<pid>-`, so what is
/// left can be told apart from other programs' folders and traced to its process.
enum TemporaryFolders {
    static var namePrefix: String {
        "sand-tests-\(getpid())-"
    }

    @TaskLocal fileprivate static var current: Registry?

    // Work a test left running, such as a VM still booting in a scheduler, can write into a folder after the test
    // removed it, so every folder handed out is removed once more when the process ends.
    private static let everything: Registry = {
        atexit { TemporaryFolders.everything.removeAll() }
        return Registry()
    }()

    /// A new, empty folder.
    static func make(_ label: String = "folder") throws -> URL {
        let url = path(label)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A path in the temp folder that nothing has made yet, removed with the test if something makes it.
    static func path(_ label: String = "folder", sourceLocation: SourceLocation = #_sourceLocation) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(namePrefix)\(label)-\(UUID().uuidString)")
        everything.add(url)
        if let current {
            current.add(url)
        } else {
            Issue.record("\(url.lastPathComponent) is made outside a test that removes its temporary folders", sourceLocation: sourceLocation)
        }
        return url
    }

    /// Runs `body` and then removes every folder it made. Returns the paths it handed out.
    @discardableResult
    static func removingAfterwards(_ body: () async throws -> Void) async throws -> [URL] {
        let registry = Registry()
        let result: Result<Void, any Error>
        do {
            try await $current.withValue(registry) {
                try await body()
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await registry.removeAllOffThePool()
        try result.get()
        return registry.all
    }

    fileprivate final class Registry: Sendable {
        private let urls = Mutex<[URL]>([])

        var all: [URL] {
            urls.withLock { $0 }
        }

        func add(_ url: URL) {
            urls.withLock { $0.append(url) }
        }

        func removeAll() {
            for url in all {
                remove(url)
            }
        }

        // Removing a tree waits on the disk, and Swift's shared pool has only as many threads as the Mac has cores.
        // Unlike offThePool, this waits for as long as the removal takes.
        func removeAllOffThePool() async {
            guard !all.isEmpty else {
                return
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread {
                    self.removeAll()
                    continuation.resume()
                }
            }
        }

        // Most folders are writable, so the walk that makes a folder writable is only for what a first try leaves.
        private func remove(_ url: URL) {
            if (try? FileManager.default.removeItem(at: url)) != nil {
                return
            }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                return
            }
            makeWritable(url)
            try? FileManager.default.removeItem(at: url)
        }

        // A test can leave a folder it made read-only, which would keep its contents from being removed.
        private func makeWritable(_ url: URL) {
            guard let walker = FileManager.default.enumerator(atPath: url.path) else {
                return
            }
            chmod(url.path, 0o700)
            while let relative = walker.nextObject() as? String {
                let path = url.appendingPathComponent(relative).path
                var info = stat()
                if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    chmod(path, 0o700)
                }
            }
        }
    }
}

/// Also binds `StateFileCalls.system` to `.unsynced`: a test's state files go with its folders, so sand's writes in
/// it skip the syncs that make them survive a power cut. A test that checks those syncs builds its calls from
/// `StateFileCalls.syncing`.
struct RemovesTemporaryFolders: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool {
        true
    }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await StateFileCalls.$system.withValue(.unsynced) {
            try await TemporaryFolders.removingAfterwards(function)
        }
    }
}

extension StateFileCalls {
    static let unsynced = StateFileCalls(
        fullSync: { _, _ in 0 },
        rename: { from, to in Darwin.rename(from, to) },
        syncDirectory: { _, _ in 0 }
    )
}

extension Trait where Self == RemovesTemporaryFolders {
    static var removesTemporaryFolders: Self {
        Self()
    }
}
