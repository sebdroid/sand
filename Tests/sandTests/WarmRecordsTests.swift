import Foundation
import Synchronization
import Testing
@testable import sand

func warmRecord(
    vm: String = "slot",
    name: String? = "slot-0a1b2",
    id: Int? = 42,
    phase: String = "registered",
    registrationGone: Bool = false,
    createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
    apiURL: String = "https://api.github.com",
    app: GitHubApp = .appId(1),
    scope: RunnerScope = .organization("org"),
    guest: String = "macos"
) -> OnDemandRecord {
    OnDemandRecord(
        vm: vm, route: vm, type: "slot", guest: guest, apiURL: apiURL, app: app, scope: scope,
        runnerName: name, runnerId: id, phase: phase, registrationGone: registrationGone, createdAt: createdAt, phaseSince: createdAt
    )
}

@discardableResult
func writeWarmRecord(_ record: OnDemandRecord, in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent(WarmRecords.fileName(vm: record.vm, runnerName: record.runnerName ?? "none"))
    try WarmRecords.write(record, to: url, calls: .system)
    return url
}

private func mode(_ path: String) throws -> mode_t {
    let number = try #require(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
    return mode_t(number.uint16Value) & 0o777
}

@Suite(.removesTemporaryFolders)
struct WarmRecordsTests {
    private let state = TemporaryFolders.path("warm-state").appendingPathComponent("sand")
    private let logger = Logger(label: "test", minimumLevel: .critical)

    private var directory: URL {
        WarmRecords.directory(stateDirectory: state)
    }

    @Test func aWriteSyncsTheTemporaryFileThenRenamesItThenSyncsTheFolder() async throws {
        let url = directory.appendingPathComponent(WarmRecords.fileName(vm: "slot", runnerName: "slot-0a1b2"))
        let before = warmRecord(id: nil, phase: "registering")
        let after = warmRecord()
        let events = Mutex<[String]>([])
        let syncing = StateFileCalls.syncing
        let calls = StateFileCalls(
            fullSync: { descriptor, path in
                let synced = try? WarmRecords.read(URL(fileURLWithPath: path))
                let current = try? WarmRecords.read(url)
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
            },
            unlink: { path in
                events.withLock { $0.append("unlink \(URL(fileURLWithPath: path).lastPathComponent)") }
                return syncing.unlink(path)
            }
        )
        let store = WarmRecordStore(url: url, durable: .absent, calls: calls, logger: logger)
        #expect(await store.put(before))
        events.withLock { $0.removeAll() }

        #expect(await store.put(after))
        #expect(await store.remove(vm: "slot"))

        #expect(events.withLock { $0 } == [
            "fullSync slot.0a1b2.json.tmp new=true old=true",
            "rename slot.0a1b2.json.tmp slot.0a1b2.json",
            "syncDirectory warm",
            "unlink slot.0a1b2.json",
            "syncDirectory warm",
        ])
        #expect(await store.durable == WarmRecordStore.Durable.absent)
    }

    @Test func aFailedSyncLeavesTheOldFileAndItsDurableState() async throws {
        let url = directory.appendingPathComponent(WarmRecords.fileName(vm: "slot", runnerName: "slot-0a1b2"))
        var calls = StateFileCalls.syncing
        let failing = Mutex(false)
        calls.fullSync = { descriptor, path in
            failing.withLock { $0 } ? -1 : StateFileCalls.syncing.fullSync(descriptor, path)
        }
        let store = WarmRecordStore(url: url, durable: .absent, calls: calls, logger: logger)
        let old = warmRecord()
        #expect(await store.put(old))
        failing.withLock { $0 = true }

        var gone = old
        gone.phase = "vmGone"
        #expect(await store.put(gone) == false)

        #expect(try WarmRecords.read(url) == old)
        #expect(await store.durable == WarmRecordStore.Durable.other)
    }

    @Test func theStateFolderAndTheWarmFolderAre0700AndTheFiles0600() throws {
        let url = try writeWarmRecord(warmRecord(), in: directory)

        #expect(try mode(state.path) == 0o700)
        #expect(try mode(directory.path) == 0o700)
        #expect(try mode(url.path) == 0o600)
    }

    @Test func aLeftoverTemporaryFileIsIgnoredAndOnlyItsVMsOwnerRemovesIt() throws {
        try writeWarmRecord(warmRecord(), in: directory)
        let mine = directory.appendingPathComponent("slot.0a1b2.json.tmp")
        let theirs = directory.appendingPathComponent("other.0a1b2.json.tmp")
        try Data("{".utf8).writeUnsynced(to: mine)
        try Data("{".utf8).writeUnsynced(to: theirs)

        let scan = WarmRecords.scan(directory: directory)
        WarmRecords.removeStaleTemporaryFiles(directory: directory, vm: "slot")

        #expect(scan.found.map(\.record) == [warmRecord()])
        #expect(scan.unreadable.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: mine.path))
        #expect(FileManager.default.fileExists(atPath: theirs.path))
    }

    @Test func anUnknownVersionOrBrokenJSONIsReportedAndNeverDeleted() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = directory.appendingPathComponent("slot.11111.json")
        let broken = directory.appendingPathComponent("slot.22222.json")
        try Data(#"{"version":2,"runner":{}}"#.utf8).writeUnsynced(to: newer)
        try Data("not json".utf8).writeUnsynced(to: broken)

        let scan = WarmRecords.scan(directory: directory, vms: ["slot"])

        #expect(scan.found.isEmpty)
        #expect(scan.unreadable.map(\.path) == [newer.path, broken.path])
        #expect(scan.unreadable.first?.reason == "\(newer.path) has version 2; this sand reads version 1")
        #expect(scan.vms == ["slot"])
        #expect(FileManager.default.fileExists(atPath: newer.path) && FileManager.default.fileExists(atPath: broken.path))
    }

    @Test func theScanReturnsOnlyTheVMsAskedForAndCreatesNothing() throws {
        let missing = WarmRecords.scan(directory: directory)
        #expect(missing.found.isEmpty && !FileManager.default.fileExists(atPath: state.path))

        try writeWarmRecord(warmRecord(vm: "slot"), in: directory)
        try writeWarmRecord(warmRecord(vm: "mac.warm1", name: "mac-3fa9c"), in: directory)

        #expect(WarmRecords.scan(directory: directory, vms: ["mac.warm1"]).found.map(\.record.vm) == ["mac.warm1"])
        #expect(WarmRecords.scan(directory: directory).vms == ["slot", "mac.warm1"])
        #expect(WarmRecords.fileName(vm: "mac.warm1", runnerName: "mac-3fa9c") == "mac%2Ewarm1.3fa9c.json")
    }

    @Test func twoStoresForDifferentVMsNeverTouchEachOthersFiles() async throws {
        let first = WarmRecordStore(url: directory.appendingPathComponent(WarmRecords.fileName(vm: "a", runnerName: "a-00001")), durable: .absent, calls: .system, logger: logger)
        let second = WarmRecordStore(url: directory.appendingPathComponent(WarmRecords.fileName(vm: "b", runnerName: "b-00001")), durable: .absent, calls: .system, logger: logger)
        #expect(await first.put(warmRecord(vm: "a", name: "a-00001")))
        #expect(await second.put(warmRecord(vm: "b", name: "b-00001")))

        #expect(await first.remove(vm: "a"))

        #expect(WarmRecords.scan(directory: directory).found.map(\.record.vm) == ["b"])
        #expect(WarmRecords.scan(directory: directory, vms: ["a"]).found.isEmpty)
    }

    @Test func aVMsLockIsHeldByOneOwnerAtATime() throws {
        let first = WarmVMLock(directory: directory, vm: "slot")
        let second = WarmVMLock(directory: directory, vm: "slot")
        let other = WarmVMLock(directory: directory, vm: "other")

        #expect(first.acquire() == .acquired)
        #expect(second.acquire() == .held(pid: getpid()))
        #expect(other.acquire() == .acquired)
        #expect(try mode(first.path) == 0o600)
        #expect(try String(contentsOfFile: first.path, encoding: .utf8) == "\(getpid())\n")

        first.release()
        #expect(second.acquire() == .acquired)
        #expect(first.acquire() == .failed("sand is stopping"))
        #expect(second.isHeld)
    }

    @Test func theLockDescriptorClosesOnExec() throws {
        let lock = WarmVMLock(directory: directory, vm: "slot")
        #expect(lock.acquire() == .acquired)
        let descriptor = try #require(lock.descriptorForTests)

        #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test func aRecordWhoseContentNamesAnotherVMIsReportedAndNeverActedOn() throws {
        let url = directory.appendingPathComponent(WarmRecords.fileName(vm: "slot", runnerName: "slot-0a1b2"))
        try WarmRecords.write(warmRecord(vm: "other"), to: url, calls: .system)

        let scan = WarmRecords.scan(directory: directory)

        #expect(scan.found.isEmpty)
        #expect(scan.unreadable == [WarmRecords.Unreadable(path: url.path, vm: "slot", reason: "it names VM other, not slot")])
    }

    @Test func theStartRuleLetsOnlyTheNewestRecordNotStoredAsVMGoneActOnTheVM() {
        let older = warmRecord(name: "slot-00001", createdAt: Date(timeIntervalSince1970: 1))
        let newer = warmRecord(name: "slot-00002", createdAt: Date(timeIntervalSince1970: 2))
        let stored = warmRecord(name: "slot-00003", phase: "vmGone", createdAt: Date(timeIntervalSince1970: 3))
        let found = [older, newer, stored].map { WarmRecords.Found(url: URL(fileURLWithPath: "/w/\($0.runnerName!)"), record: $0) }

        #expect(WarmRecords.newestActing(found) == URL(fileURLWithPath: "/w/slot-00002"))
        #expect(WarmRecords.start(newer, newest: true) == .act(.kept))
        #expect(WarmRecords.start(older, newest: false) == .vmGone)
        #expect(WarmRecords.start(stored, newest: true) == .vmGone)
        var gone = older
        gone.registrationGone = true
        #expect(WarmRecords.start(gone, newest: true) == .act(.destroying))
        #expect(WarmRecords.start(gone, newest: false) == .drop)
    }
}
