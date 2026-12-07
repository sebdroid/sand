import Foundation
import Synchronization
import Testing
@testable import sand

private func newStateDirectory() -> URL {
    TemporaryFolders.path("state").appendingPathComponent("sand", isDirectory: true)
}

private func removeAll(_ directory: URL) {
    try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
}

private func mode(of path: String) throws -> mode_t {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return mode_t(try #require(attributes[.posixPermissions] as? NSNumber).uint16Value) & 0o777
}

private func record(vm: String, scope: RunnerScope, runnerId: Int? = nil, app: GitHubApp = .appId(42)) -> OnDemandRecord {
    OnDemandRecord(
        vm: vm,
        route: "macos-27 on work",
        type: "macos-27",
        guest: "macos",
        apiURL: "https://api.example.ghe.com",
        app: app,
        scope: scope,
        runnerName: "macos-27-1a2b3",
        runnerId: runnerId,
        phase: "registered",
        registrationGone: false,
        createdAt: Date(timeIntervalSince1970: 1_796_000_000),
        phaseSince: Date(timeIntervalSince1970: 1_796_000_060)
    )
}

// OnDemandRecord as it was before client IDs, with the encoding Swift derives.
private struct RecordBeforeClientIds: Codable {
    let vm: String
    let route: String
    let type: String
    let guest: String
    let apiURL: String
    let appId: Int
    let scope: RunnerScope
    var runnerName: String?
    var runnerId: Int?
    var phase: String
    var registrationGone: Bool
    let createdAt: Date
    var phaseSince: Date
}

private func state(_ runners: [OnDemandRecord]) -> OnDemandState {
    OnDemandState(
        pid: getpid(),
        runners: runners,
        bootDelays: [RecordedBootDelay(route: "macos-27 on work", labels: ["macos-27", "self-hosted"], wasted: 2, until: Date(timeIntervalSince1970: 1_796_000_120))],
        backoffs: [RecordedBackoff(key: "type macos-27", failures: 3, until: Date(timeIntervalSince1970: 1_796_000_180), lastError: "tart run failed")]
    )
}

@Suite(.removesTemporaryFolders)
struct OnDemandStateStoreTests {
    // A detached task sees none of the test's bindings, as sand sees none when it runs. The calls are made on a
    // descriptor that is not open, so only calls that really sync fail.
    @Test func sandSyncsItsStateFilesAndOnlyATestSkipsTheSyncs() async {
        let outside = await Task.detached {
            (StateFileCalls.system.fullSync(-1, "none"), StateFileCalls.system.syncDirectory(-1, "none"))
        }.value

        #expect(outside == (-1, -1))
        #expect(StateFileCalls.system.fullSync(-1, "none") == 0)
        #expect(StateFileCalls.system.syncDirectory(-1, "none") == 0)
    }

    @Test func nothingInSandBindsTheStateFileCalls() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let walker = try #require(FileManager.default.enumerator(atPath: sources.path))
        var scanned = 0
        while let relative = walker.nextObject() as? String {
            guard relative.hasSuffix(".swift") else {
                continue
            }
            scanned += 1
            let text = try String(contentsOf: sources.appendingPathComponent(relative), encoding: .utf8)
            if text.contains("StateFileCalls.$system") || text.contains("$system.withValue") {
                Issue.record("Sources/\(relative) binds `StateFileCalls.system`; only tests may skip the syncs")
            }
        }
        #expect(scanned > 50)
    }

    @Test func writeSyncsTheTemporaryFileThenRenamesItThenSyncsTheDirectory() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let file = OnDemandStateStore.fileURL(directory: directory).path
        let temporary = file + ".tmp"
        let events = Mutex<[String]>([])
        let before = state([record(vm: "macos-27-od1", scope: .organization("ios"))])
        let after = state([record(vm: "macos-27-od2", scope: .repository("ios/tool"))])
        let syncing = StateFileCalls.syncing
        let calls = StateFileCalls(
            fullSync: { descriptor, path in
                let synced = try? OnDemandStateStoreTests.decode(path)
                let current = try? OnDemandStateStoreTests.decode(file)
                events.withLock { $0.append("fullSync \(URL(fileURLWithPath: path).lastPathComponent) new=\(synced == after) old=\(current == before)") }
                return syncing.fullSync(descriptor, path)
            },
            rename: { from, to in
                events.withLock { $0.append("rename \(URL(fileURLWithPath: from).lastPathComponent) \(URL(fileURLWithPath: to).lastPathComponent)") }
                return syncing.rename(from, to)
            },
            syncDirectory: { descriptor, path in
                events.withLock { $0.append("syncDirectory \(URL(fileURLWithPath: path).lastPathComponent)") }
                return syncing.syncDirectory(descriptor, path)
            }
        )
        let store = try OnDemandStateStore.open(directory: directory, calls: calls)
        try store.write(before)
        events.withLock { $0.removeAll() }

        try store.write(after)

        #expect(events.withLock { $0 } == [
            "fullSync on-demand.json.tmp new=true old=true",
            "rename on-demand.json.tmp on-demand.json",
            "syncDirectory sand",
        ])
        #expect(!FileManager.default.fileExists(atPath: temporary))
        #expect(try store.read() == after)
    }

    @Test func aFailedFullSyncLeavesTheOldFile() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        var calls = StateFileCalls.syncing
        let failing = Mutex(false)
        calls.fullSync = { descriptor, path in
            failing.withLock { $0 } ? -1 : StateFileCalls.syncing.fullSync(descriptor, path)
        }
        let store = try OnDemandStateStore.open(directory: directory, calls: calls)
        let old = state([record(vm: "macos-27-od1", scope: .organization("ios"))])
        try store.write(old)
        failing.withLock { $0 = true }

        #expect(throws: OnDemandStateError.self) {
            try store.write(state([]))
        }
        #expect(try store.read() == old)
    }

    @Test func aLeftoverTemporaryFileIsIgnored() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)
        let written = state([record(vm: "macos-27-od1", scope: .organization("ios"))])
        try store.write(written)
        let temporary = OnDemandStateStore.fileURL(directory: directory).path + ".tmp"
        try Data("{ half a write".utf8).writeUnsynced(to: URL(fileURLWithPath: temporary))

        #expect(try store.read() == written)
        #expect(try OnDemandStateStore.readWithoutLock(directory: directory) == written)

        let next = state([])
        try store.write(next)
        #expect(try store.read() == next)
    }

    @Test func theDirectoryIs0700AndTheFilesAre0600EvenAfterAChmod() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)
        try store.write(state([]))
        let file = OnDemandStateStore.fileURL(directory: directory).path
        let lock = OnDemandStateStore.lockURL(directory: directory).path

        #expect(try mode(of: directory.path) == 0o700)
        #expect(try mode(of: file) == 0o600)
        #expect(try mode(of: lock) == 0o600)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
        try Data().writeUnsynced(to: URL(fileURLWithPath: file + ".tmp"))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file + ".tmp")
        try store.write(state([]))

        #expect(try mode(of: directory.path) == 0o700)
        #expect(try mode(of: file) == 0o600)
    }

    @Test func aMissingFileReadsAsEmptyAndOpeningCreatesNoStateFile() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }

        #expect(!OnDemandStateStore.fileExists(directory: directory))
        #expect(try OnDemandStateStore.readWithoutLock(directory: directory) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let store = try OnDemandStateStore.open(directory: directory)
        let read = try store.read()

        #expect(read.runners.isEmpty)
        #expect(read.bootDelays.isEmpty)
        #expect(read.backoffs.isEmpty)
        #expect(read.version == 1)
        #expect(!OnDemandStateStore.fileExists(directory: directory))
    }

    @Test func aSecondOpenThrowsWhileTheLockIsHeldAndSucceedsAfter() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        do {
            let first = try OnDemandStateStore.open(directory: directory)
            #expect(throws: OnDemandStateError.locked(path: OnDemandStateStore.lockURL(directory: directory).path, pid: getpid())) {
                _ = try OnDemandStateStore.open(directory: directory)
            }
            withExtendedLifetime(first) {}
        }

        _ = try OnDemandStateStore.open(directory: directory)
    }

    @Test func theLockDescriptorClosesOnExec() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)

        #expect(fcntl(store.lockDescriptor, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test func runnerScopeRoundTripsInTheFile() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)
        let written = state([
            record(vm: "macos-27-od1", scope: .organization("ios"), runnerId: 17),
            record(vm: "macos-27-od2", scope: .repository("ios/tool")),
        ])
        try store.write(written)

        #expect(try store.read() == written)
        let text = try String(contentsOf: OnDemandStateStore.fileURL(directory: directory), encoding: .utf8)
        #expect(text.contains(#""organization" : "ios""#))
        #expect(text.contains(#""repository" : "ios/tool""#))
    }

    @Test func anAppNamedByNumberIsRecordedExactlyAsBeforeClientIds() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for current in [record(vm: "macos-27-od1", scope: .organization("ios"), runnerId: 17), record(vm: "macos-27-od2", scope: .repository("ios/tool"))] {
            let before = RecordBeforeClientIds(
                vm: current.vm, route: current.route, type: current.type, guest: current.guest, apiURL: current.apiURL, appId: 42,
                scope: current.scope, runnerName: current.runnerName, runnerId: current.runnerId, phase: current.phase,
                registrationGone: current.registrationGone, createdAt: current.createdAt, phaseSince: current.phaseSince
            )

            #expect(try encoder.encode(current) == encoder.encode(before))
            #expect(try decoder.decode(OnDemandRecord.self, from: encoder.encode(before)) == current)
        }
    }

    @Test func anAppNamedByClientIdIsRecordedUnderClientId() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)
        let written = state([record(vm: "macos-27-od1", scope: .organization("ios"), runnerId: 17, app: .clientId("Iv23liAbCdEfGhIjKlMn"))])
        try store.write(written)

        #expect(try store.read() == written)
        let text = try String(contentsOf: OnDemandStateStore.fileURL(directory: directory), encoding: .utf8)
        #expect(text.contains(#""clientId" : "Iv23liAbCdEfGhIjKlMn""#))
        #expect(!text.contains("appId"))
    }

    @Test func anUnknownVersionOrBrokenJSONCannotBeRead() throws {
        let directory = newStateDirectory()
        defer { removeAll(directory) }
        let store = try OnDemandStateStore.open(directory: directory)
        let file = OnDemandStateStore.fileURL(directory: directory)

        try Data(#"{"version": 2, "pid": 1, "runners": [], "bootDelays": [], "backoffs": []}"#.utf8).writeUnsynced(to: file)
        #expect(throws: OnDemandStateError.unknownVersion(path: file.path, version: 2)) {
            try store.read()
        }

        try Data("not json".utf8).writeUnsynced(to: file)
        #expect {
            try OnDemandStateStore.readWithoutLock(directory: directory)
        } throws: { error in
            guard case .unreadable(let path, _) = error as? OnDemandStateError else {
                return false
            }
            return path == file.path
        }
    }

    @Test func theDefaultDirectoryIsUnderLocalState() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

        #expect(OnDemandStateStore.defaultDirectory(home: home).path == "/Users/someone/.local/state/sand")
    }

    fileprivate static func decode(_ path: String) throws -> OnDemandState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OnDemandState.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}
