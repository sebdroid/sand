import Foundation

struct OnDemandRecord: Codable, Sendable, Equatable {
    let vm: String
    let route: String
    let type: String
    let guest: String
    let apiURL: String
    let app: GitHubApp
    let scope: RunnerScope
    var runnerName: String?
    var runnerId: Int?
    var phase: String
    var registrationGone: Bool
    let createdAt: Date
    var phaseSince: Date

    init(
        vm: String,
        route: String,
        type: String,
        guest: String,
        apiURL: String,
        app: GitHubApp,
        scope: RunnerScope,
        runnerName: String?,
        runnerId: Int?,
        phase: String,
        registrationGone: Bool,
        createdAt: Date,
        phaseSince: Date
    ) {
        self.vm = vm
        self.route = route
        self.type = type
        self.guest = guest
        self.apiURL = apiURL
        self.app = app
        self.scope = scope
        self.runnerName = runnerName
        self.runnerId = runnerId
        self.phase = phase
        self.registrationGone = registrationGone
        self.createdAt = createdAt
        self.phaseSince = phaseSince
    }

    private enum CodingKeys: String, CodingKey {
        case vm, route, type, guest, apiURL, scope, runnerName, runnerId, phase, registrationGone, createdAt, phaseSince
    }

    // The App sits beside the other keys as appId or clientId, so a record of an App named by number is
    // written exactly as before client IDs and an older sand still reads it.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        vm = try container.decode(String.self, forKey: .vm)
        route = try container.decode(String.self, forKey: .route)
        type = try container.decode(String.self, forKey: .type)
        guest = try container.decode(String.self, forKey: .guest)
        apiURL = try container.decode(String.self, forKey: .apiURL)
        app = try GitHubApp(from: decoder)
        scope = try container.decode(RunnerScope.self, forKey: .scope)
        runnerName = try container.decodeIfPresent(String.self, forKey: .runnerName)
        runnerId = try container.decodeIfPresent(Int.self, forKey: .runnerId)
        phase = try container.decode(String.self, forKey: .phase)
        registrationGone = try container.decode(Bool.self, forKey: .registrationGone)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        phaseSince = try container.decode(Date.self, forKey: .phaseSince)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(vm, forKey: .vm)
        try container.encode(route, forKey: .route)
        try container.encode(type, forKey: .type)
        try container.encode(guest, forKey: .guest)
        try container.encode(apiURL, forKey: .apiURL)
        try app.encode(to: encoder)
        try container.encode(scope, forKey: .scope)
        try container.encodeIfPresent(runnerName, forKey: .runnerName)
        try container.encodeIfPresent(runnerId, forKey: .runnerId)
        try container.encode(phase, forKey: .phase)
        try container.encode(registrationGone, forKey: .registrationGone)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(phaseSince, forKey: .phaseSince)
    }
}

struct RecordedBootDelay: Codable, Sendable, Equatable {
    let route: String
    let labels: [String]
    let wasted: Int
    let until: Date
    // RunnerRoute.identity. A file written before it existed names the route by its label only.
    var routeIdentity: String? = nil

    func belongs(toRouteLabelled label: String, identity: String) -> Bool {
        routeIdentity.map { $0 == identity } ?? (route == label)
    }
}

struct RecordedBackoff: Codable, Sendable, Equatable {
    let key: String
    let failures: Int
    let until: Date
    let lastError: String
}

struct OnDemandState: Codable, Sendable, Equatable {
    static let currentVersion = 1

    var version = OnDemandState.currentVersion
    var pid: Int32
    var runners: [OnDemandRecord] = []
    var bootDelays: [RecordedBootDelay] = []
    var backoffs: [RecordedBackoff] = []
}

enum OnDemandStateError: LocalizedError, Equatable, CustomStringConvertible {
    case locked(path: String, pid: Int32?)
    case lockFailed(path: String, reason: String)
    case unreadable(path: String, reason: String)
    case unknownVersion(path: String, version: Int)
    case writeFailed(path: String, reason: String)

    var description: String {
        switch self {
        case let .locked(path, pid):
            let holder = pid.map { "pid \($0)" } ?? "another process"
            return "\(path) is locked by \(holder)"
        case let .lockFailed(path, reason):
            return "cannot lock \(path): \(reason)"
        case let .unreadable(path, reason):
            return "cannot read \(path): \(reason)"
        case let .unknownVersion(path, version):
            return "\(path) has version \(version); this sand reads version \(OnDemandState.currentVersion)"
        case let .writeFailed(path, reason):
            return "cannot write \(path): \(reason)"
        }
    }

    var errorDescription: String? {
        description
    }
}

enum StateFileError: LocalizedError, Equatable {
    case notADirectory(path: String)

    var errorDescription: String? {
        switch self {
        case let .notADirectory(path):
            return "\(path) is not a directory"
        }
    }
}

// The calls that make a write durable, replaceable so a test can see their order.
struct StateFileCalls: Sendable {
    var fullSync: @Sendable (_ descriptor: Int32, _ path: String) -> Int32
    var rename: @Sendable (_ from: String, _ to: String) -> Int32
    var syncDirectory: @Sendable (_ descriptor: Int32, _ path: String) -> Int32
    var unlink: @Sendable (_ path: String) -> Int32 = { Darwin.unlink($0) }

    static let syncing = StateFileCalls(
        // Plain fsync on macOS does not reach stable storage. F_FULLFSYNC fails on file systems that lack it,
        // where fsync is the most there is.
        fullSync: { descriptor, _ in
            fcntl(descriptor, F_FULLFSYNC) == 0 ? 0 : fsync(descriptor)
        },
        rename: { from, to in Darwin.rename(from, to) },
        syncDirectory: { descriptor, _ in fsync(descriptor) }
    )

    // Always `syncing` when sand runs. Tests bind calls without the syncs for the files they remove when they end.
    @TaskLocal static var system = syncing
}

// A state file is only ever replaced whole or unlinked, and the folder is synced after either, so a kill leaves
// no file, the old one or the new one.
enum StateFile {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600

    // Without prepareDirectory the folder is left as it is, for a file sand writes into a folder it does not own.
    static func replace(_ file: String, with data: Data, in directory: URL, calls: StateFileCalls, fileMode: mode_t = StateFile.fileMode, prepareDirectory: Bool = true) throws {
        let temporary = file + ".tmp"
        func failure(_ reason: String) -> OnDemandStateError {
            .writeFailed(path: file, reason: reason)
        }
        if prepareDirectory {
            do {
                try prepare(directory)
            } catch {
                throw failure(fileErrorReason(error))
            }
        }
        let descriptor = Darwin.open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, fileMode)
        guard descriptor >= 0 else {
            throw failure("\(temporary): \(lastError())")
        }
        do {
            guard fchmod(descriptor, fileMode) == 0 else {
                throw failure("\(temporary): \(lastError())")
            }
            do {
                try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: data)
            } catch {
                throw failure("\(temporary): \(fileErrorReason(error))")
            }
            guard calls.fullSync(descriptor, temporary) == 0 else {
                throw failure("\(temporary): \(lastError())")
            }
        } catch {
            close(descriptor)
            throw error
        }
        close(descriptor)
        guard calls.rename(temporary, file) == 0 else {
            throw failure(lastError())
        }
        try syncDirectory(directory, calls: calls, failure: failure)
    }

    static func remove(_ file: String, in directory: URL, calls: StateFileCalls) throws {
        func failure(_ reason: String) -> OnDemandStateError {
            .writeFailed(path: file, reason: reason)
        }
        guard calls.unlink(file) == 0 || errno == ENOENT else {
            throw failure(lastError())
        }
        try syncDirectory(directory, calls: calls, failure: failure)
    }

    // The parent too, since the folder sand creates for its state is private however it was reached. Two loops or
    // two sand processes can make the same folder at once, so a folder that is already there is a success.
    static func prepare(_ directory: URL, privateParent: Bool = false) throws {
        let parent = directory.deletingLastPathComponent()
        if privateParent {
            try prepare(parent)
        } else {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let path = directory.path
        if mkdir(path, directoryMode) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard stat(path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw StateFileError.notADirectory(path: path)
        }
        if info.st_mode & 0o777 != directoryMode, chmod(path, directoryMode) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func lastError() -> String {
        String(cString: strerror(errno))
    }

    private static func syncDirectory(_ directory: URL, calls: StateFileCalls, failure: (String) -> OnDemandStateError) throws {
        let directoryPath = directory.path
        let directoryDescriptor = Darwin.open(directoryPath, O_RDONLY | O_CLOEXEC)
        guard directoryDescriptor >= 0 else {
            throw failure("\(directoryPath): \(lastError())")
        }
        defer { close(directoryDescriptor) }
        guard calls.syncDirectory(directoryDescriptor, directoryPath) == 0 else {
            throw failure("\(directoryPath): \(lastError())")
        }
    }
}

// The records of on-demand runners, owned by one sand process at a time through an flock on a lock file.
// Every write replaces the whole file, so a crash leaves the old state or the new one.
final class OnDemandStateStore: @unchecked Sendable {
    static let fileName = "on-demand.json"
    static let lockName = "on-demand.lock"
    static let directoryMode = StateFile.directoryMode
    static let fileMode = StateFile.fileMode

    let directory: URL
    let lockDescriptor: Int32
    private let calls: StateFileCalls
    private let lock = NSLock()
    private var released = false

    private init(directory: URL, lockDescriptor: Int32, calls: StateFileCalls) {
        self.directory = directory
        self.lockDescriptor = lockDescriptor
        self.calls = calls
    }

    deinit {
        releaseLock()
    }

    // A process that starts again in place after a reload must not find its own lock held.
    func releaseLock() {
        lock.withLock {
            guard !released else {
                return
            }
            released = true
            // A child that another thread is spawning holds a copy of the descriptor until its exec closes it,
            // and close alone would leave the lock held through that copy. LOCK_UN releases it at once.
            flock(lockDescriptor, LOCK_UN)
            close(lockDescriptor)
        }
    }

    static func defaultDirectory(home: URL) -> URL {
        home.appendingPathComponent(".local/state/sand", isDirectory: true)
    }

    static func fileURL(directory: URL) -> URL {
        directory.appendingPathComponent(fileName)
    }

    static func lockURL(directory: URL) -> URL {
        directory.appendingPathComponent(lockName)
    }

    static func fileExists(directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(directory: directory).path)
    }

    // O_CLOEXEC keeps tart and ssh children, which can outlive a killed sand, from holding the lock.
    static func open(directory: URL, calls: StateFileCalls = .system) throws -> OnDemandStateStore {
        let path = lockURL(directory: directory).path
        do {
            try StateFile.prepare(directory)
        } catch {
            throw OnDemandStateError.lockFailed(path: path, reason: fileErrorReason(error))
        }
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, fileMode)
        guard descriptor >= 0 else {
            throw OnDemandStateError.lockFailed(path: path, reason: lastError())
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                throw OnDemandStateError.locked(path: path, pid: holderPID(lockPath: path))
            }
            throw OnDemandStateError.lockFailed(path: path, reason: String(cString: strerror(code)))
        }
        let pid = Data("\(getpid())\n".utf8)
        guard fchmod(descriptor, fileMode) == 0, ftruncate(descriptor, 0) == 0,
              pid.withUnsafeBytes({ pwrite(descriptor, $0.baseAddress, $0.count, 0) }) == pid.count else {
            let reason = lastError()
            close(descriptor)
            throw OnDemandStateError.lockFailed(path: path, reason: reason)
        }
        return OnDemandStateStore(directory: directory, lockDescriptor: descriptor, calls: calls)
    }

    static func readWithoutLock(directory: URL) throws -> OnDemandState? {
        try readState(at: fileURL(directory: directory))
    }

    func read() throws -> OnDemandState {
        try Self.readState(at: Self.fileURL(directory: directory)) ?? OnDemandState(pid: getpid())
    }

    func write(_ state: OnDemandState) throws {
        var state = state
        state.pid = getpid()
        let file = Self.fileURL(directory: directory).path
        let data: Data
        do {
            data = try Self.encoder().encode(state)
        } catch {
            throw OnDemandStateError.writeFailed(path: file, reason: error.localizedDescription)
        }
        try lock.withLock {
            try StateFile.replace(file, with: data, in: directory, calls: calls)
        }
    }

    private static func readState(at url: URL) throws -> OnDemandState? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw OnDemandStateError.unreadable(path: url.path, reason: fileErrorReason(error))
        }
        struct Version: Decodable { let version: Int }
        let decoder = decoder()
        do {
            let version = try decoder.decode(Version.self, from: data).version
            guard version == OnDemandState.currentVersion else {
                throw OnDemandStateError.unknownVersion(path: url.path, version: version)
            }
            return try decoder.decode(OnDemandState.self, from: data)
        } catch let error as OnDemandStateError {
            throw error
        } catch {
            throw OnDemandStateError.unreadable(path: url.path, reason: "not a state file of this sand (\(error.localizedDescription))")
        }
    }

    static func holderPID(lockPath: String) -> Int32? {
        guard let text = try? String(contentsOfFile: lockPath, encoding: .utf8) else {
            return nil
        }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func lastError() -> String {
        StateFile.lastError()
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
