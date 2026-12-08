import Darwin
import Foundation
import Synchronization

// serve.lock in sand's tool cache state folder: every sand run holds it shared for its whole life, and sand prepare
// takes it exclusively for its build phase, so prepare builds only while no sand run serves on this Mac, whatever the
// config. The kernel frees it on any exit. serve.want is held shared by a run that waits for prepare, which stops after
// the build it is running once it sees that.
final class ServeLock: @unchecked Sendable {
    // What prepare writes into the lock it holds, for a waiting run and for sand doctor.
    struct Record: Codable, Sendable, Equatable {
        var pid: Int32
        var processStart: Int
        // When prepare took the lock, then when it began the image it builds now.
        var since: Date
        // The cache and image being built now, or the image of a facts boot.
        var cache: String?
        var image: String?
        var factsBoot: String?
    }

    enum Outcome {
        case held(ServeLock)
        case busy(Record?)
        case failed(String)
    }

    static let fileName = "serve.lock"
    static let wantName = "serve.want"

    let descriptor: Int32
    let path: String
    private let exclusive: Bool
    private let lock = NSLock()
    private var released = false

    private init(descriptor: Int32, path: String, exclusive: Bool) {
        self.descriptor = descriptor
        self.path = path
        self.exclusive = exclusive
    }

    deinit {
        release()
    }

    static func path(root: URL, name: String = fileName) -> String {
        root.appendingPathComponent(name).path
    }

    // sand run's: shared with every other run.
    static func shared(root: URL, name: String = fileName) -> Outcome {
        take(root: root, name: name, operation: LOCK_SH)
    }

    // sand prepare's: refused while any run holds it, and it says who holds it.
    static func exclusive(root: URL, now: Date = Date()) -> Outcome {
        let outcome = take(root: root, name: fileName, operation: LOCK_EX)
        if case .held(let held) = outcome {
            held.write(Record(pid: getpid(), processStart: ToolCacheGuard.processStart(getpid()) ?? 0, since: now))
        }
        return outcome
    }

    // O_CLOEXEC keeps tart and ssh children, which can outlive sand, from holding it. A reload passes it on through
    // the replacement's inherit action instead.
    private static func take(root: URL, name: String, operation: Int32) -> Outcome {
        do {
            try StateFile.prepare(root, privateParent: true)
        } catch {
            return .failed("cannot make \(root.path): \(fileErrorReason(error))")
        }
        let path = path(root: root, name: name)
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, StateFile.fileMode)
        guard descriptor >= 0 else {
            return .failed("cannot open \(path): \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, operation | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                return .busy(name == fileName ? holder(root: root) : nil)
            }
            return .failed("cannot lock \(path): \(String(cString: strerror(code)))")
        }
        return .held(ServeLock(descriptor: descriptor, path: path, exclusive: operation == LOCK_EX))
    }

    // The lock a reload's earlier image held, passed on by its descriptor number. The inherit action clears
    // FD_CLOEXEC, so it is set again at once. An open descriptor that is no longer serve.lock, or cannot hold it, is
    // closed, so that it keeps no lock beside the one the run takes again. One that is not open is left alone, since
    // another thread may open that number at any moment.
    static func adopt(descriptor: Int32, root: URL) -> ServeLock? {
        guard descriptor > 2, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            return nil
        }
        let path = path(root: root)
        var held = stat()
        var named = stat()
        guard fstat(descriptor, &held) == 0, stat(path, &named) == 0, held.st_dev == named.st_dev, held.st_ino == named.st_ino,
              flock(descriptor, LOCK_SH | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return ServeLock(descriptor: descriptor, path: path, exclusive: false)
    }

    // prepare, before it starts another facts boot or build: true while a run waits to serve.
    static func runWaits(root: URL) -> Bool {
        switch take(root: root, name: wantName, operation: LOCK_EX) {
        case .held(let held):
            held.release()
            return false
        case .busy:
            return true
        case .failed:
            return false
        }
    }

    // The prepare that holds the lock exclusively, read without taking it; nil once that process is gone.
    static func holder(root: URL) -> Record? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path(root: root))), !data.isEmpty,
              let record = try? OnDemandStateStore.decoder().decode(Record.self, from: data),
              let start = ToolCacheGuard.processStart(record.pid), start == record.processStart || record.processStart == 0 else {
            return nil
        }
        return record
    }

    func write(_ record: Record) {
        let data = (try? OnDemandStateStore.encoder().encode(record)) ?? Data()
        lock.withLock {
            guard !released, exclusive, ftruncate(descriptor, 0) == 0 else {
                return
            }
            _ = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        }
    }

    // What prepare is doing now, for the line a waiting run logs every 5 minutes.
    func update(_ change: (inout Record) -> Void) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), var record = try? OnDemandStateStore.decoder().decode(Record.self, from: data) else {
            return
        }
        change(&record)
        write(record)
    }

    func release() {
        lock.withLock {
            guard !released else {
                return
            }
            released = true
            if exclusive {
                ftruncate(descriptor, 0)
            }
            // A child being spawned holds a copy of the descriptor until its exec, which closing alone would leave holding
            // the lock. LOCK_UN frees it for every copy. That relies on a reload replacing this process's image, so that
            // no copy of the descriptor ever has to keep the lock after a release.
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }
}

// The lock a task took, for the code that started the task.
final class ServeLockBox: Sendable {
    private let held = Mutex<ServeLock?>(nil)

    func set(_ lock: ServeLock?) {
        held.withLock { $0 = lock }
    }

    var get: ServeLock? {
        held.withLock { $0 }
    }
}

// How sand run takes serve.lock before it boots anything. While sand prepare holds it, the run boots nothing, holds
// serve.want so that prepare stops after the build it is running, and tries again every 10 seconds.
struct ServeWait: Sendable {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let retry: Duration = .seconds(10)
    static let statusEvery: Duration = .seconds(300)

    let root: URL
    var clock: DemandClock = .system
    var sleep: Sleep = { try await Task.sleep(for: $0) }
    let logger: Logger

    // nil when the lock cannot be made at all, which leaves prepare unable to tell that this run serves; a run still
    // serves then.
    func take(carried: Int32?) async throws -> ServeLock? {
        if let carried, let adopted = ServeLock.adopt(descriptor: carried, root: root) {
            return adopted
        }
        var want: ServeLock?
        var said: ContinuousClock.Instant?
        defer { want?.release() }
        while true {
            switch ServeLock.shared(root: root) {
            case .held(let held):
                if said != nil {
                    logger.info("sand prepare has stopped; this run serves")
                }
                return held
            case .failed(let reason):
                logger.warning("\(reason); sand prepare cannot tell that this run serves")
                return nil
            case .busy(let record):
                if want == nil, case .held(let held) = ServeLock.shared(root: root, name: ServeLock.wantName) {
                    want = held
                }
                let now = clock.instant()
                let pid = record.map { "pid \($0.pid)" } ?? "pid unknown"
                if said == nil {
                    said = now
                    logger.info("sand prepare (\(pid)) is building tool caches on this Mac; this run waits for the build it is running, then prepare stops")
                } else if let last = said, now - last >= Self.statusEvery {
                    said = now
                    logger.info("still waiting for sand prepare (\(pid)): \(Self.doing(record))")
                }
            }
            try await sleep(Self.retry)
        }
    }

    // From the build record of the image prepare builds, whose running time is counted up to its last write.
    static func doing(_ record: ServeLock.Record?, now: Date = Date()) -> String {
        guard let record else {
            return "it says nothing of what it does"
        }
        if let source = record.factsBoot {
            return "a system check boot of image \(source)"
        }
        guard let cache = record.cache, let image = record.image else {
            return "between builds"
        }
        let files = ToolCacheFiles(image: image)
        guard let build = ToolCacheBuildRecord.read(files.buildRecord) else {
            return "building \(cache) \(files.stem), before its builder boots"
        }
        let written = (try? FileManager.default.attributesOfItem(atPath: files.buildRecord)[.modificationDate] as? Date) ?? now
        let running = build.runningSeconds + max(0, now.timeIntervalSince(written))
        return "building \(cache) \(files.stem), \(build.stepRunning ?? "between steps"), \(DoctorJobs.describe(.seconds(Int(running)))) of its \(ToolCacheBuildSpec.durationText(TimeInterval(build.buildTimeout))) limit"
    }
}
