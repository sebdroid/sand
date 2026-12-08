import Darwin
import Foundation

// One build of an image at a time across sand processes: an flock on a file in sand's own state folder, named after
// the image. The file also says who holds it, so sand doctor can tell without taking the lock.
final class ToolCacheGuard: @unchecked Sendable {
    struct Record: Codable, Sendable, Equatable {
        var pid: Int32
        var processStart: Int
        var image: String
        var builderVM: String
        var since: Date
        // false while the holder fetches what to install or waits for a place to build in. A record written before
        // this was known has none, and counts as a builder that runs.
        var builderRuns: Bool? = nil
    }

    enum Outcome {
        case held(ToolCacheGuard)
        case busy(Record?)
        case failed(String)
    }

    static let fileName = "guard"
    // The image path, kept after the guard is released so a later start finds what a stopped build left.
    static let imageFileName = "image"

    let directory: URL
    let image: String
    private let descriptor: Int32
    private let lock = NSLock()
    private var released = false
    private var record: Record

    private init(directory: URL, image: String, descriptor: Int32, record: Record) {
        self.directory = directory
        self.image = image
        self.descriptor = descriptor
        self.record = record
    }

    deinit {
        release()
    }

    static func root(stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("tool-cache", isDirectory: true)
    }

    static func directory(root: URL, image: String) -> URL {
        root.appendingPathComponent(ToolCacheBuildSpec.id(image: image), isDirectory: true)
    }

    // O_CLOEXEC keeps tart and ssh children, which can outlive a killed sand, from holding the guard.
    static func acquire(root: URL, image: String, now: Date = Date()) -> Outcome {
        let directory = directory(root: root, image: image)
        let path = directory.appendingPathComponent(fileName).path
        do {
            try StateFile.prepare(directory, privateParent: true)
        } catch {
            return .failed("cannot make \(directory.path): \(fileErrorReason(error))")
        }
        let imageFile = directory.appendingPathComponent(imageFileName)
        if (try? String(contentsOf: imageFile, encoding: .utf8)) != image {
            try? StateFile.replace(imageFile.path, with: Data(image.utf8), in: directory, calls: .system)
        }
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, StateFile.fileMode)
        guard descriptor >= 0 else {
            return .failed("cannot open \(path): \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK {
                return .busy(read(directory))
            }
            return .failed("cannot lock \(path): \(String(cString: strerror(code)))")
        }
        let record = Record(
            pid: getpid(), processStart: processStart(getpid()) ?? 0, image: image, builderVM: ToolCacheBuildSpec.builderVM(image: image), since: now, builderRuns: false
        )
        guard write(record, to: descriptor) else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            return .failed("cannot write \(path): \(reason)")
        }
        return .held(ToolCacheGuard(directory: directory, image: image, descriptor: descriptor, record: record))
    }

    private static func write(_ record: Record, to descriptor: Int32) -> Bool {
        let data = (try? OnDemandStateStore.encoder().encode(record)) ?? Data()
        return ftruncate(descriptor, 0) == 0 && data.withUnsafeBytes({ pwrite(descriptor, $0.baseAddress, $0.count, 0) }) == data.count
    }

    // The build took its place, so sand doctor says a build runs rather than that one waits.
    func builderStarts() {
        lock.withLock {
            guard !released, record.builderRuns != true else {
                return
            }
            record.builderRuns = true
            _ = Self.write(record, to: descriptor)
        }
    }

    // The record stays readable after a kill; it only counts while its process runs.
    func release() {
        lock.withLock {
            guard !released else {
                return
            }
            released = true
            ftruncate(descriptor, 0)
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }

    static func read(_ directory: URL) -> Record? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)), !data.isEmpty else {
            return nil
        }
        return try? OnDemandStateStore.decoder().decode(Record.self, from: data)
    }

    // Who builds now, read without taking the lock, so that sand doctor never gets in a build's way.
    static func holder(_ directory: URL) -> Record? {
        guard let record = read(directory), let start = processStart(record.pid), start == record.processStart || record.processStart == 0 else {
            return nil
        }
        return record
    }

    static func processStart(_ pid: Int32) -> Int? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else {
            return nil
        }
        return info.kp_proc.p_starttime.tv_sec
    }

    // Every image whose state sand keeps, whatever the config names now.
    static func knownImages(root: URL) -> [(directory: URL, image: String)] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.sorted { $0.path < $1.path }.compactMap { folder in
            let image = (try? String(contentsOf: folder.appendingPathComponent(imageFileName), encoding: .utf8)) ?? read(folder)?.image ?? ToolCacheAttempt.read(folder)?.image
            return image.map { (folder, $0) }
        }
    }
}

// What a stopped build leaves: its builder VMs, the image it was filling, its build record and the folder it shared.
// Cleaned only by a process that holds the image's guard, at start and before every build, so a running build is never
// touched.
struct ToolCacheLeftovers: Sendable {
    let root: URL
    let tart: Tart
    let attachment: ToolCacheAttachment
    let logger: Logger
    var now: @Sendable () -> Date = { Date() }

    // What a build record keeps from the cleanup.
    enum Keep: Sendable, Equatable {
        // Nothing: the config builds no such image.
        case nothing
        // A record of this fingerprint keeps its half-built image and a suspended builder, for the next build to pick
        // up or resume.
        case matching(String)
        // Only a claim: a record whose builder is suspended, which no other writer touches.
        case claims
    }

    // Under a held guard. Returns what was removed, for the log. A builder that runs while this process holds the guard
    // was left by a process that died, and goes like any leftover.
    @discardableResult
    func clean(image: String, listed: [Tart.ListedVM]?, keep: Keep = .nothing) async -> [String] {
        let files = ToolCacheFiles(image: image)
        let directory = ToolCacheGuard.directory(root: root, image: image)
        settleAttempt(files: files, directory: directory)
        var removed: [String] = []
        let vm = ToolCacheBuildSpec.builderVM(image: image)
        var listed = listed
        if listed == nil {
            listed = try? await tart.list()
        }
        let builder = listed?.first { $0.name == vm }
        let record = ToolCacheBuildRecord.read(files.buildRecord)
        let claimed: ToolCacheBuildRecord? = switch keep {
        case .nothing: nil
        case .matching(let fingerprint): record?.fingerprint == fingerprint ? record : nil
        case .claims: builder?.suspended == true ? record : nil
        }
        let kept = claimed.flatMap { FileManager.default.fileExists(atPath: $0.newImage) ? $0 : nil }
        // A suspended builder has its share mounted, and a resume mounts the same folder again.
        let keptShare = builder?.suspended == true ? kept?.share : nil
        if let builder, !(builder.suspended && kept != nil) {
            if builder.running {
                try? await tart.stop(name: vm, timeout: 0)
            }
            do {
                try await tart.delete(name: vm)
                removed.append("VM \(vm)")
            } catch {
                logger.warning("tool cache build: cannot delete the builder VM \(vm) a stopped build left: \(String(describing: error)); the next start tries again")
            }
        }
        // A sealing builder is never suspended, so whatever is left of one goes.
        let sealer = ToolCacheBuildSpec.sealerVM(builder: vm)
        if let left = listed?.first(where: { $0.name == sealer }) {
            if left.running {
                try? await tart.stop(name: sealer, timeout: 0)
            }
            do {
                try await tart.delete(name: sealer)
                removed.append("VM \(sealer)")
            } catch {
                logger.warning("tool cache build: cannot delete the sealing builder VM \(sealer) a stopped build left: \(String(describing: error)); the next start tries again")
            }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
        for name in names.sorted() {
            let path = files.folder.appendingPathComponent(name).path
            if files.isNewImage(name) {
                if path == kept?.newImage {
                    continue
                }
                if attachment.isAttached(path) {
                    logger.warning("tool cache build: \(path) is attached on this Mac; eject its volume in Finder or with diskutil eject")
                }
                if unlink(path) == 0 {
                    removed.append("file \(path)")
                }
            } else if files.isShare(name), path != keptShare {
                if (try? FileManager.default.removeItem(atPath: path)) != nil {
                    removed.append("folder \(path)")
                }
            }
        }
        if record != nil, kept == nil {
            ToolCacheBuildRecord.remove(files.buildRecord)
            removed.append("file \(files.buildRecord)")
        }
        if !removed.isEmpty {
            logger.info("tool cache build: removed what a stopped build left: \(removed.joined(separator: ", "))")
        }
        if keep == .claims, let kept, builder?.suspended == true {
            logger.info("tool cache build: the builder VM \(vm) stays suspended with \(kept.newImage) and its build record; the next sand run resumes it, or removes it when its config no longer builds \(image)")
        }
        return removed
    }

    // A kill between the lock file and the rename leaves a finished image, which is renamed now. A kill after the
    // rename leaves a build that succeeded. A killed sand prepare was stopped, not failed, so its build is cancelled
    // with no backoff. Any other running attempt failed, and backs off like any failure, so a crash loop under launchd
    // does not rebuild on every start.
    private func settleAttempt(files: ToolCacheFiles, directory: URL) {
        guard var attempt = ToolCacheAttempt.read(directory), attempt.state == .running else {
            return
        }
        let lock: ToolCacheLock? = if case .lock(let lock) = ToolCacheLock.read(files.lockFile) { lock } else { nil }
        if let newImage = attempt.newImage, let inode = attempt.newInode, let lock, lock.image.inode == inode,
           toolCacheFileIdentity(newImage)?.inode == inode, rename(newImage, files.image) == 0 {
            syncFolder(files.folder)
            try? ToolCacheAttempt.remove(directory)
            logger.info("tool cache build: finished the rename a stopped build left: \(files.image) is now the image it built")
            return
        }
        if let lock, lock.builtAt >= attempt.startedAt, toolCacheFileIdentity(files.image)?.inode == lock.image.inode {
            try? ToolCacheAttempt.remove(directory)
            return
        }
        attempt.newImage = nil
        attempt.newInode = nil
        if attempt.writer == .prepare {
            attempt.state = .cancelled
            attempt.retryAt = nil
            attempt.reason = "sand prepare stopped during the build"
            try? attempt.write(directory)
            return
        }
        attempt.state = .failed
        attempt.reason = "sand stopped during the build"
        attempt.failures += 1
        attempt.retryAt = now().addingTimeInterval(ToolCacheAttempt.backoff(failures: attempt.failures))
        try? attempt.write(directory)
    }

    // At start: every image sand keeps state for, and every builder VM, whether the config still names its image or
    // not. A guard another process holds means that process is building, and its leftovers are its own.
    // Returns the builds another process runs.
    @discardableResult
    func cleanAll(listed: [Tart.ListedVM]?, keep: (String) -> Keep = { _ in .nothing }) async -> [ToolCacheGuard.Record] {
        var listed = listed
        if listed == nil {
            listed = try? await tart.list()
        }
        var cleaned = Set<String>()
        var busy: [ToolCacheGuard.Record] = []
        for (directory, image) in ToolCacheGuard.knownImages(root: root) {
            let builder = ToolCacheBuildSpec.builderVM(image: image)
            guard case .held(let held) = ToolCacheGuard.acquire(root: root, image: image) else {
                cleaned.formUnion([builder, ToolCacheBuildSpec.sealerVM(builder: builder)])
                if let record = ToolCacheGuard.read(directory) {
                    busy.append(record)
                }
                continue
            }
            await clean(image: image, listed: listed, keep: keep(image))
            cleaned.formUnion([builder, ToolCacheBuildSpec.sealerVM(builder: builder)])
            held.release()
        }
        for vm in listed ?? [] where vm.name.hasPrefix(ToolCacheBuildSpec.builderPrefix) && !cleaned.contains(vm.name) {
            let directory = root.appendingPathComponent(String(ToolCacheBuildSpec.placeName(of: vm.name).dropFirst(ToolCacheBuildSpec.builderPrefix.count)), isDirectory: true)
            guard ToolCacheGuard.holder(directory) == nil else {
                continue
            }
            if vm.running {
                try? await tart.stop(name: vm.name, timeout: 0)
            }
            if (try? await tart.delete(name: vm.name)) != nil {
                logger.info("tool cache build: removed the builder VM \(vm.name), which no image sand knows of uses")
            }
        }
        for vm in listed ?? [] where vm.name.hasPrefix(ImageFactsBoot.prefix) || vm.name.hasPrefix(ToolCacheSuspension.probePrefix) {
            guard let held = ImageFactsBootLock.acquire(root: root, vm: vm.name) else {
                continue
            }
            if vm.running {
                try? await tart.stop(name: vm.name, timeout: 0)
            }
            if (try? await tart.delete(name: vm.name)) != nil {
                let what = vm.name.hasPrefix(ImageFactsBoot.prefix) ? "system check boot" : "suspension probe"
                logger.info("tool cache build: removed the \(what) VM \(vm.name), which a stopped sand left")
            }
            try? FileManager.default.removeItem(at: root.appendingPathComponent("probe", isDirectory: true).appendingPathComponent(vm.name, isDirectory: true))
            held.release()
        }
        return busy
    }
}

func syncFolder(_ folder: URL) {
    let descriptor = open(folder.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else {
        return
    }
    fsync(descriptor)
    close(descriptor)
}
