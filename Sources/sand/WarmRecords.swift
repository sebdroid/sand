import Foundation
import Synchronization

struct WarmRecordFile: Codable, Sendable, Equatable {
    static let currentVersion = 1

    var version = WarmRecordFile.currentVersion
    var runner: OnDemandRecord
}

// One file per warm registration in the state folder's `warm` folder, named after its VM and its runner's random
// suffix, so a registration GitHub still lists after its VM has gone keeps its record beside the next VM's.
// Whoever holds a VM's lock owns its records and the VM: a warm slot of that name, an earlier name's records
// being settled, or sand destroy. Every write replaces a whole file.
enum WarmRecords {
    static let folderName = "warm"
    static let retryInterval = WarmDrainHandle.retryInterval
    static let waitingRepeat: Duration = .seconds(600)

    struct Found: Sendable {
        let url: URL
        let record: OnDemandRecord
    }

    struct Unreadable: Sendable, Equatable {
        let path: String
        let vm: String
        let reason: String
    }

    struct Scan: Sendable {
        var found: [Found] = []
        var unreadable: [Unreadable] = []

        var vms: Set<String> {
            Set(found.map(\.record.vm) + unreadable.map(\.vm))
        }
    }

    static func directory(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    // A dot never appears in the encoded name, so a file name splits back into its VM and its suffix.
    static func encode(_ vm: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return vm.addingPercentEncoding(withAllowedCharacters: allowed) ?? vm
    }

    static func fileName(vm: String, runnerName: String) -> String {
        let suffix = runnerName.split(separator: "-").last.map(String.init) ?? runnerName
        return "\(encode(vm)).\(encode(suffix)).json"
    }

    static func lockName(vm: String) -> String {
        "\(encode(vm)).lock"
    }

    static func vm(ofFile name: String) -> String? {
        guard name.hasSuffix(".json"), let encoded = name.split(separator: ".", omittingEmptySubsequences: false).first else {
            return nil
        }
        return String(encoded).removingPercentEncoding
    }

    // Read only, and nothing is created: a folder that does not exist holds no records.
    static func scan(directory: URL, vms: Set<String>? = nil) -> Scan {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return Scan()
        }
        var scan = Scan()
        for name in names.sorted() {
            guard let vm = vm(ofFile: name), vms?.contains(vm) ?? true else {
                continue
            }
            let url = directory.appendingPathComponent(name)
            do {
                let record = try read(url)
                guard record.vm == vm else {
                    scan.unreadable.append(Unreadable(path: url.path, vm: vm, reason: "it names VM \(record.vm), not \(vm)"))
                    continue
                }
                scan.found.append(Found(url: url, record: record))
            } catch {
                scan.unreadable.append(Unreadable(path: url.path, vm: vm, reason: Self.reason(error)))
            }
        }
        return scan
    }

    static func read(_ url: URL) throws -> OnDemandRecord {
        let data = try Data(contentsOf: url)
        struct Version: Decodable { let version: Int }
        let decoder = OnDemandStateStore.decoder()
        let version = try decoder.decode(Version.self, from: data).version
        guard version == WarmRecordFile.currentVersion else {
            throw OnDemandStateError.unknownVersion(path: url.path, version: version)
        }
        return try decoder.decode(WarmRecordFile.self, from: data).runner
    }

    static func write(_ record: OnDemandRecord, to url: URL, calls: StateFileCalls) throws {
        let data: Data
        do {
            data = try OnDemandStateStore.encoder().encode(WarmRecordFile(runner: record))
        } catch {
            throw OnDemandStateError.writeFailed(path: url.path, reason: error.localizedDescription)
        }
        let directory = url.deletingLastPathComponent()
        do {
            try StateFile.prepare(directory, privateParent: true)
        } catch {
            throw OnDemandStateError.writeFailed(path: url.path, reason: fileErrorReason(error))
        }
        try StateFile.replace(url.path, with: data, in: directory, calls: calls)
    }

    // A kill between the temporary file's write and its rename leaves it behind; only its VM's owner removes it.
    static func removeStaleTemporaryFiles(directory: URL, vm: String) {
        let prefix = encode(vm) + "."
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) && name.hasSuffix(".json.tmp") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // A record whose registration is gone needs no request, and an older one of the same VM never touches it.
    // Only the newest record that was not stored as vmGone may act on the VM, since a warm VM's name comes back
    // with every iteration.
    enum Start: Equatable {
        case act(RunnerPhase)
        case vmGone
        case drop
    }

    static func start(_ record: OnDemandRecord, newest: Bool) -> Start {
        guard RecordCleanup.needsRequest(record) else {
            return newest && record.phase != "vmGone" ? .act(.destroying) : .drop
        }
        guard newest, record.phase != "vmGone" else {
            return .vmGone
        }
        return .act(.kept)
    }

    static func newestActing(_ found: [Found]) -> URL? {
        found.filter { $0.record.phase != "vmGone" }.max { $0.record.createdAt < $1.record.createdAt }?.url
    }

    static func cannotRead(_ unreadable: Unreadable) -> String {
        "cannot read \(unreadable.path): \(unreadable.reason); leaving it, and replacing the VM of any warm runner it may belong to"
    }

    private static func reason(_ error: Error) -> String {
        if let error = error as? OnDemandStateError {
            return error.description
        }
        if error is DecodingError {
            return "not a warm runner record of this sand"
        }
        return fileErrorReason(error)
    }
}

// The flock that makes a process the owner of one VM name's records. O_CLOEXEC keeps tart and ssh children, which
// can outlive a killed sand, from holding it. Taken when the first record is about to be written or read, so a
// warm-only config with nothing recorded creates nothing.
final class WarmVMLock: @unchecked Sendable {
    enum Outcome: Equatable {
        case acquired
        case held(pid: Int32?)
        case failed(String)
    }

    let vm: String
    let path: String
    private let directory: URL
    private let lock = NSLock()
    private var descriptor: Int32?
    private var closed = false

    init(directory: URL, vm: String) {
        self.directory = directory
        self.vm = vm
        path = directory.appendingPathComponent(WarmRecords.lockName(vm: vm)).path
    }

    deinit {
        release()
    }

    var isHeld: Bool {
        lock.withLock { descriptor != nil }
    }

    var descriptorForTests: Int32? {
        lock.withLock { descriptor }
    }

    func acquire() -> Outcome {
        lock.withLock {
            if descriptor != nil {
                return .acquired
            }
            guard !closed else {
                return .failed("sand is stopping")
            }
            do {
                try StateFile.prepare(directory, privateParent: true)
            } catch {
                return .failed("cannot lock \(path): \(fileErrorReason(error))")
            }
            let opened = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, StateFile.fileMode)
            guard opened >= 0 else {
                return .failed("cannot lock \(path): \(StateFile.lastError())")
            }
            guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                Darwin.close(opened)
                if code == EWOULDBLOCK {
                    return .held(pid: OnDemandStateStore.holderPID(lockPath: path))
                }
                return .failed("cannot lock \(path): \(String(cString: strerror(code)))")
            }
            let pid = Data("\(getpid())\n".utf8)
            _ = fchmod(opened, StateFile.fileMode)
            _ = ftruncate(opened, 0)
            _ = pid.withUnsafeBytes { pwrite(opened, $0.baseAddress, $0.count, 0) }
            descriptor = opened
            return .acquired
        }
    }

    // For good: a process that starts again in place makes new locks.
    func release() {
        lock.withLock {
            closed = true
            guard let descriptor else {
                return
            }
            self.descriptor = nil
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
        }
    }
}

// One warm registration's file, as TrackedRunner and the live iteration keep it. `durable` is what the file
// holds after the last write that succeeded, which decides whether the slot may clone.
actor WarmRecordStore: RunnerRecordStore {
    enum Durable: Sendable, Equatable {
        case absent
        case vmGone
        case other
    }

    nonisolated let url: URL
    private let calls: StateFileCalls
    private let logger: Logger
    private(set) var durable: Durable
    private(set) var lastWritten: OnDemandRecord?
    private var failing = false

    init(url: URL, durable: Durable, calls: StateFileCalls, logger: Logger) {
        self.url = url
        self.durable = durable
        self.calls = calls
        self.logger = logger
    }

    @discardableResult
    func put(_ record: OnDemandRecord) -> Bool {
        do {
            try WarmRecords.write(record, to: url, calls: calls)
            lastWritten = record
            durable = record.phase == "vmGone" ? .vmGone : .other
            failing = false
            return true
        } catch {
            failed(error)
            return false
        }
    }

    @discardableResult
    func remove(vm: String) -> Bool {
        do {
            try StateFile.remove(url.path, in: url.deletingLastPathComponent(), calls: calls)
            durable = .absent
            failing = false
            return true
        } catch {
            failed(error)
            return false
        }
    }

    func discard(vm: String) {}

    private func failed(_ error: Error) {
        if !failing {
            logger.error("\(String(describing: error))")
        }
        failing = true
    }
}

// The registrations a recorded warm runner is removed through: the slot's own when the record names its App and
// scope, which is always so for records this process wrote, or those of every App the config names.
struct WarmRecordRegistrations: Sendable {
    typealias Identity = (apiURL: String, app: GitHubApp, scope: RunnerScope)

    let own: WarmRegistrations?
    let others: RunnerRegistrations?
    let apps: Set<AppIdentity>

    func registrations(for record: OnDemandRecord) -> RunnerRegistrations? {
        if let own, own.scope.apiURL == record.apiURL, own.scope.app == record.app, own.scope.scope == record.scope {
            return own
        }
        guard apps.contains(RecordCleanup.app(of: record)) else {
            return nil
        }
        return others
    }
}

// The records of one VM name and the VM itself, from the side of the warm slot of that name, or of a process that
// settles an earlier name's records. A slot clones only once every record of its VM is gone, or stored as vmGone
// so that it never touches a VM again, and a recorded VM is destroyed only once GitHub lets sand delete its
// registration, or once it no longer runs. Leftover VMs are never used again.
actor WarmLeftovers {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private final class Entry: Sendable {
        let store: WarmRecordStore
        let record: OnDemandRecord
        let tracker: TrackedRunner?
        let acting: Bool
        let missingApp: Bool

        init(store: WarmRecordStore, record: OnDemandRecord, tracker: TrackedRunner?, acting: Bool, missingApp: Bool) {
            self.store = store
            self.record = record
            self.tracker = tracker
            self.acting = acting
            self.missingApp = missingApp
        }
    }

    nonisolated let vm: String
    nonisolated let lock: WarmVMLock
    private let directory: URL
    private let registrations: WarmRecordRegistrations
    private let tart: Tart
    private let coordinator: VMShutdownCoordinator?
    private let slots: MacOSSlots?
    private let waitsForMissingApp: Bool
    private let calls: StateFileCalls
    private let clock: DemandClock
    private let runningVMs: RunningVMs
    nonisolated let sleep: Sleep
    nonisolated let askSleep: Sleep
    private let logger: Logger

    private var adopted: MacOSSlots.Holder?
    private var entries: [URL: Entry] = [:]
    private var finished: Set<URL> = []
    private var reported: Set<String> = []
    private var written: Set<URL> = []
    private var heldLogged = false
    private var lockFailed = false
    private var activated = false
    private var read = false
    private var waitingSince: ContinuousClock.Instant?
    private var lastWaitingLine: ContinuousClock.Instant?

    init(
        vm: String,
        lock: WarmVMLock,
        directory: URL,
        registrations: WarmRecordRegistrations,
        tart: Tart,
        coordinator: VMShutdownCoordinator?,
        slots: MacOSSlots?,
        adopted: MacOSSlots.Holder? = nil,
        waitsForMissingApp: Bool = true,
        calls: StateFileCalls = .system,
        clock: DemandClock = .system,
        runningVMs: RunningVMs = .shared,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        askSleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        logger: Logger
    ) {
        self.vm = vm
        self.lock = lock
        self.directory = directory
        self.registrations = registrations
        self.tart = tart
        self.coordinator = coordinator
        self.slots = slots
        self.adopted = adopted
        self.waitsForMissingApp = waitsForMissingApp
        self.calls = calls
        self.clock = clock
        self.runningVMs = runningVMs
        self.sleep = sleep
        self.askSleep = askSleep
        self.logger = logger
    }

    // MARK: Settling

    // Returns once the slot may clone. Only cancellation ends it otherwise.
    func settle() async throws {
        defer {
            waitingSince = nil
            lastWaitingLine = nil
            runningVMs.leftoverGone(vm)
        }
        while true {
            try Task.checkCancellation()
            if await pass() {
                break
            }
            logWaiting()
            do {
                try await sleep(WarmRecords.retryInterval)
            } catch {
                throw CancellationError()
            }
        }
        if activated {
            activated = false
            await coordinator?.deactivate()
        }
        await releaseAdoptedKept()
    }

    // One round for the vmGone records left after their VM went, which the slot asks about between its jobs too.
    // Returns whether any is left to ask about.
    @discardableResult
    func askVMGone() async -> Bool {
        var left = false
        for (url, entry) in entries {
            guard let tracker = entry.tracker, await tracker.phase == .vmGone else {
                continue
            }
            await tracker.tick()
            if await makeDurable(entry), await entry.store.durable == .absent {
                entries[url] = nil
                finished.remove(url)
            } else {
                left = true
            }
        }
        return left
    }

    // For the records of a name no slot here uses: no slot asks about its vmGone records, so this asks every round
    // until each is removed or given up, then gives the lock back.
    func settleThenAsk() async {
        do {
            try await settle()
            while await askVMGone() {
                try await askSleep(WarmRecords.retryInterval)
            }
        } catch {}
        await end()
    }

    func end() async {
        runningVMs.leftoverGone(vm)
        await releaseAdoptedKept()
        lock.release()
    }

    // While the slot keeps a leftover VM because its runner may hold a job: from the start, while its records are
    // held but not read yet, until GitHub lets sand delete the runner or the VM stops. It still answers once a stop
    // has ended the slot and given the lock back, since that stop destroys the VM afterwards.
    func keepsLeftoverForJob() async -> Bool {
        guard read else {
            return lock.isHeld
        }
        for (url, entry) in entries where entry.acting && !finished.contains(url) {
            if entry.missingApp {
                return waitsForMissingApp
            }
            if let tracker = entry.tracker, await tracker.phase == .kept {
                return true
            }
        }
        return false
    }

    // MARK: The live iteration's record

    // Written before the registration request goes out. Without it the iteration goes on, and a later start
    // replaces this VM as before records existed.
    func record(_ record: OnDemandRecord) async -> WarmRecordStore? {
        guard takeLock(whenHeld: "runner \(record.runnerName ?? "?") is not recorded", whenFailed: "runner \(record.runnerName ?? "?") is not recorded") else {
            return nil
        }
        let store = WarmRecordStore(
            url: directory.appendingPathComponent(WarmRecords.fileName(vm: vm, runnerName: record.runnerName ?? "")),
            durable: .absent,
            calls: calls,
            logger: logger
        )
        guard await store.put(record) else {
            logger.error("runner \(record.runnerName ?? "?") of \(vm) is not recorded; if sand stops during its job, the next start replaces the VM at once")
            return nil
        }
        written.insert(store.url)
        return store
    }

    // MARK: Passes

    private func pass() async -> Bool {
        defer { read = true }
        if !lock.isHeld {
            guard WarmRecords.scan(directory: directory, vms: [vm]).vms.contains(vm) else {
                return true
            }
            guard takeLock(whenHeld: "waiting for it", whenFailed: "its records are left alone and the VM is replaced as before") else {
                return lockFailed
            }
        }
        await load()
        let listed = try? await tart.list()
        var settled = true
        for (url, entry) in entries {
            if await handle(entry, listed: listed) {
                finished.insert(url)
                if await entry.store.durable == .absent {
                    entries[url] = nil
                    finished.remove(url)
                }
            } else {
                settled = false
            }
        }
        if !settled, !activated, let deregistration = waitingDeregistration() {
            activated = true
            await coordinator?.activateLeftover(name: vm, holdsJob: { await self.keepsLeftoverForJob() }, deregistration: deregistration.action)
        }
        // It runs under a tart run this process did not start, which a quit names too.
        if !settled, listed?.contains(where: { $0.name == vm && $0.running }) ?? true {
            runningVMs.keepLeftover(vm)
        } else {
            runningVMs.leftoverGone(vm)
        }
        return settled
    }

    private func takeLock(whenHeld: String, whenFailed: String) -> Bool {
        switch lock.acquire() {
        case .acquired:
            heldLogged = false
            return true
        case .held(let pid):
            if !heldLogged {
                heldLogged = true
                logger.warning("the records of VM \(vm) are held by another sand process (\(pid.map { "pid \($0)" } ?? "pid unknown")); \(whenHeld)")
            }
            return false
        case .failed(let message):
            if !lockFailed {
                logger.error("\(message); \(whenFailed)")
            }
            lockFailed = true
            return false
        }
    }

    private func load() async {
        WarmRecords.removeStaleTemporaryFiles(directory: directory, vm: vm)
        let scan = WarmRecords.scan(directory: directory, vms: [vm])
        for unreadable in scan.unreadable where reported.insert(unreadable.path).inserted {
            logger.error(WarmRecords.cannotRead(unreadable))
        }
        let new = scan.found.filter { entries[$0.url] == nil }
        let newest = WarmRecords.newestActing(new)
        let anyActing = entries.contains { $0.value.acting && !finished.contains($0.key) }
        for found in new {
            let record = found.record
            let start = WarmRecords.start(record, newest: found.url == newest && !anyActing)
            let store = WarmRecordStore(url: found.url, durable: record.phase == "vmGone" ? .vmGone : .other, calls: calls, logger: logger)
            guard start != .drop else {
                entries[found.url] = Entry(store: store, record: record, tracker: nil, acting: false, missingApp: false)
                continue
            }
            guard let through = registrations.registrations(for: record) else {
                entries[found.url] = Entry(store: store, record: record, tracker: nil, acting: start != .vmGone, missingApp: true)
                continue
            }
            if case .act(let phase) = start {
                if written.contains(found.url) {
                    logger.info("runner \(record.runnerName ?? "?") of \(vm) is still registered; asking GitHub again before the next VM boots")
                } else {
                    logger.info("runner \(record.runnerName ?? "?") of \(vm) is recorded from an earlier sand; asking GitHub before its VM goes")
                }
                entries[found.url] = Entry(store: store, record: record, tracker: tracker(record, phase: phase, store: store, registrations: through), acting: true, missingApp: false)
            } else {
                entries[found.url] = Entry(store: store, record: record, tracker: tracker(stamped(record, "vmGone"), phase: .vmGone, store: store, registrations: through), acting: false, missingApp: false)
            }
        }
    }

    private func tracker(_ record: OnDemandRecord, phase: RunnerPhase, store: WarmRecordStore, registrations: RunnerRegistrations) -> TrackedRunner {
        TrackedRunner(
            record: record,
            phase: phase,
            recordWritten: true,
            slot: nil,
            slots: nil,
            records: store,
            registrations: registrations,
            teardown: VMTeardown(tart: tart, logger: logger),
            control: RunnerControl(),
            delegate: SilentRunnerDelegate(),
            clock: clock,
            retryInterval: WarmRecords.retryInterval,
            logger: logger
        )
    }

    private func stamped(_ record: OnDemandRecord, _ phase: String) -> OnDemandRecord {
        guard record.phase != phase else {
            return record
        }
        var record = record
        record.phase = phase
        record.phaseSince = clock.date()
        return record
    }

    // True once the entry can no longer touch a VM and its file says so.
    private func handle(_ entry: Entry, listed: [Tart.ListedVM]?) async -> Bool {
        if entry.missingApp {
            return await handleMissingApp(entry, listed: listed)
        }
        guard let tracker = entry.tracker else {
            if await entry.store.durable == .absent {
                return true
            }
            return await entry.store.remove(vm: vm)
        }
        switch await tracker.phase {
        case .gone, .vmGone:
            break
        default:
            await tracker.tick()
        }
        if entry.acting, await tracker.phase == .kept, waitingSince == nil {
            waitingSince = clock.instant()
            lastWaitingLine = clock.instant()
            logger.info("waiting for runner \(entry.record.runnerName ?? "?") in leftover VM \(vm) to finish its job before booting a new VM")
        }
        return await makeDurable(entry)
    }

    @discardableResult
    private func makeDurable(_ entry: Entry) async -> Bool {
        guard let tracker = entry.tracker else {
            return false
        }
        switch await tracker.phase {
        case .gone:
            if await entry.store.durable == .absent {
                return true
            }
            return await entry.store.remove(vm: vm)
        case .vmGone:
            if await entry.store.durable == .vmGone {
                return true
            }
            return await entry.store.put(stamped(await tracker.view.record, "vmGone"))
        default:
            return false
        }
    }

    // Nothing is sent for an App the config does not name. A VM that still runs is kept, since its runner may hold
    // a job; one that does not is removed, and the record stays for a config that names the App again.
    private func handleMissingApp(_ entry: Entry, listed: [Tart.ListedVM]?) async -> Bool {
        let record = entry.record
        let durable = await entry.store.durable
        guard waitsForMissingApp, entry.acting else {
            if reported.insert(entry.store.url.path).inserted {
                logger.info("\(RecordCleanup.missingApp(record)); leaving the record")
            }
            guard waitsForMissingApp, durable == .other else {
                return true
            }
            return await entry.store.put(stamped(record, "vmGone"))
        }
        if RecordCleanup.runs(record, listed: listed) {
            let now = clock.instant()
            if waitingSince == nil || lastWaitingLine.map({ now - $0 >= RecordCleanup.missingAppRepeat }) ?? true {
                waitingSince = waitingSince ?? now
                lastWaitingLine = now
                logger.error("\(RecordCleanup.missingApp(record)); keeping VM \(vm). Delete it with tart delete \(vm) once its job is done, or run sand destroy with the config that names the App")
            }
            return false
        }
        if listed?.contains(where: { $0.name == vm }) ?? true {
            guard await VMTeardown(tart: tart, logger: logger).destroy(vm) else {
                return false
            }
        }
        guard durable != .vmGone else {
            return true
        }
        return await entry.store.put(stamped(record, "vmGone"))
    }

    private struct Deregistration {
        let action: @Sendable () async -> Void
    }

    // What a signal shutdown deletes while the slot waits: the acting record's registration, once.
    private func waitingDeregistration() -> Deregistration? {
        guard let entry = entries.first(where: { $0.value.acting && !finished.contains($0.key) })?.value else {
            return nil
        }
        guard !entry.missingApp, let registrations = registrations.registrations(for: entry.record), let name = entry.record.runnerName else {
            return Deregistration(action: {})
        }
        let record = entry.record
        let registration = RecordedRegistration(apiURL: record.apiURL, app: record.app, scope: record.scope, runnerName: name, runnerId: record.runnerId)
        let store = entry.store
        let vm = vm
        let logger = logger
        let done = OnceFlag()
        return Deregistration {
            guard !done.isSet else {
                return
            }
            if await StopRule.apply(registration, registrations: registrations) == .gone {
                done.set()
                logger.info("deleted runner \(name) of \(vm)")
                await store.remove(vm: vm)
            }
        }
    }

    private func logWaiting() {
        guard let waitingSince, let lastWaitingLine else {
            return
        }
        let now = clock.instant()
        guard now - lastWaitingLine >= WarmRecords.waitingRepeat else {
            return
        }
        self.lastWaitingLine = now
        logger.info("still waiting for leftover VM \(vm) (\(DoctorJobs.describe(now - waitingSince)))")
    }

    private func releaseAdoptedKept() async {
        guard case .kept = adopted else {
            return
        }
        adopted = nil
        await slots?.release(.kept(vm))
    }
}

final class OnceFlag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}
