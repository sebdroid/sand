import Darwin
import Foundation
import Synchronization

// Each VM gets its own copy-on-write clone of the tool cache image of its platform, inside the VM's Tart directory.
// Tart deletes that whole directory with the VM, so every path that deletes a VM deletes its clone too, and the image
// itself is never attached to a VM.
struct ToolCacheDisk: Sendable {
    typealias Clone = @Sendable (_ source: String, _ destination: String) -> Int32
    typealias Volume = @Sendable (_ path: String) -> dev_t?

    // The clone attached to one VM, the image it came from as the image was when it was cloned, and what the guest step
    // gets about it.
    struct Attached: Sendable, Equatable {
        let path: String
        let image: String
        let stamp: Stamp
        var cache: ToolCacheGuest.Cache
        var platform: ToolCachePlatform

        init(path: String, image: String, stamp: Stamp, cache: ToolCacheGuest.Cache = .init(name: "tools", entries: nil), platform: ToolCachePlatform = .macOS) {
            self.path = path
            self.image = image
            self.stamp = stamp
            self.cache = cache
            self.platform = platform
        }

        var name: String {
            cache.name
        }
    }

    // The file's identity is in it too, so an image replaced by another file with the same size and time is new.
    struct Stamp: Sendable, Equatable, Codable {
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        var device: UInt64 = 0
        var inode: UInt64 = 0
    }

    let detector: GuestOSDetector
    let clone: Clone
    let volume: Volume
    let refusals: ToolCacheRefusals
    let attachment: ToolCacheAttachment
    let building: ToolCacheBuildStatus
    let tokenChecks: ToolCacheTokenChecks
    let hostOSBuild: String
    let leftOut: ToolCacheSaidOnce

    init(
        detector: GuestOSDetector,
        clone: @escaping Clone = ToolCacheDisk.systemClone,
        volume: @escaping Volume = ToolCacheDisk.device,
        refusals: ToolCacheRefusals = .shared,
        attachment: ToolCacheAttachment = .flockOnly,
        building: ToolCacheBuildStatus = .shared,
        tokenChecks: ToolCacheTokenChecks = .shared,
        hostOSBuild: String = ToolCacheDisk.systemOSBuild,
        leftOut: ToolCacheSaidOnce = .leftOut
    ) {
        self.detector = detector
        self.clone = clone
        self.volume = volume
        self.refusals = refusals
        self.attachment = attachment
        self.building = building
        self.tokenChecks = tokenChecks
        self.hostOSBuild = hostOSBuild
        self.leftOut = leftOut
    }

    // The Mac's macOS build, which a guest's failure to mount a cache volume is kept against.
    static let systemOSBuild: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else {
            return "unknown"
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else {
            return "unknown"
        }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }()

    static func stamp(of path: String) -> Stamp? {
        var info = stat()
        guard stat(path, &info) == 0 else {
            return nil
        }
        return Stamp(
            size: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec,
            device: UInt64(UInt32(bitPattern: info.st_dev)),
            inode: UInt64(info.st_ino)
        )
    }

    // One clone per cache, named after it. The clone keeps the image's extension, in case the Virtualization framework
    // tells a format by its name.
    static func cloneName(name: String, image: String) -> String {
        let pathExtension = URL(fileURLWithPath: image).pathExtension
        return pathExtension.isEmpty ? "sand-tool-cache-\(name)" : "sand-tool-cache-\(name).\(pathExtension)"
    }

    // Whether Tart's output names the clone at path, and not only a longer one that starts with it, such as the clone of
    // a cache a-b beside the extension-less clone of a cache a.
    static func names(_ output: String, path: String) -> Bool {
        var rest = output[...]
        while let found = rest.range(of: path) {
            let after = rest[found.upperBound...]
            let next = after.first
            let continues = next.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } ?? false
                || (next == "." && after.dropFirst().first.map { $0.isLetter || $0.isNumber } == true)
            if !continues {
                return true
            }
            rest = rest[rest.index(after: found.lowerBound)...]
        }
        return false
    }

    // The device of the path, or of its nearest existing folder: clonefile works only within one.
    static func device(of path: String) -> dev_t? {
        var url = URL(fileURLWithPath: path)
        var info = stat()
        while stat(url.path, &info) != 0 {
            guard url.pathComponents.count > 1 else {
                return nil
            }
            url.deleteLastPathComponent()
        }
        return info.st_dev
    }

    // clonefile never falls back to a copy: it fails across volumes and on file systems without clones.
    static func systemClone(source: String, destination: String) -> Int32 {
        clonefile(source, destination, 0) == 0 ? 0 : errno
    }

    var vmsDirectory: URL {
        detector.tartHome.appendingPathComponent("vms", isDirectory: true).standardizedFileURL
    }

    func vmDirectory(_ vm: String) -> URL {
        vmsDirectory.appendingPathComponent(vm, isDirectory: true)
    }

    // Absolute, because Tart tries a relative --disk path as a remote VM name first.
    func clonePath(vm: String, name: String, image: String) -> String {
        vmDirectory(vm).appendingPathComponent(Self.cloneName(name: name, image: image)).path
    }

    // The clones to attach, one per cache the VM takes, in its order. Each cache left off is one line, and the others
    // still attach. A guest whose system cannot be told counts as macOS. facts are what earlier boots of the VM's image
    // showed, nil when none has booted yet.
    func prepare(vm: String, config: Config.VM, facts: ImageFacts? = nil, logger: Logger) -> [Attached] {
        guard !config.resolvedToolCaches.isEmpty, let platform = platform(of: vm, config: config, facts: facts, logger: logger) else {
            return []
        }
        var attached: [Attached] = []
        var suspectTaken = false
        for cache in config.resolvedToolCaches {
            let implicit = config.toolCaches == nil && cache.name == Config.ToolCacheCatalog.builtIn
            if let disk = attach(vm: vm, cache: cache, platform: platform, implicit: implicit, config: config, facts: facts, suspectTaken: &suspectTaken, logger: logger) {
                attached.append(disk)
            }
        }
        return attached
    }

    // A Linux guest takes the image of its Ubuntu version and mounts it with sudo, so whether it gets one comes from
    // what earlier boots of its image showed.
    private func platform(of vm: String, config: Config.VM, facts: ImageFacts?, logger: Logger) -> ToolCachePlatform? {
        guard guest(of: vm, config: config) == .linux else {
            return .macOS
        }
        if let refusal = ToolCachePlatform.linuxRefusal(facts) {
            logger.log(refusal == .unknown ? .debug : .info, "VM \(vm): \(refusal.reason(source: config.source.resolvedSource, subject: "it boots"))")
            return nil
        }
        return facts?.toolCacheImagePlatform(guest: .linux)
    }

    private func attach(vm: String, cache: Config.ToolCache, platform: ToolCachePlatform, implicit: Bool, config: Config.VM, facts: ImageFacts?, suspectTaken: inout Bool, logger: Logger) -> Attached? {
        let source = config.source.resolvedSource
        let skip = "VM \(vm) boots without the tool cache \(cache.name)"
        let linux = platform.guest == .linux
        guard let image = cache.image(for: platform) else {
            logger.debug("\(skip): its image \(cache.image) is a macOS disk, which \(platform.title) guests cannot use")
            return nil
        }
        if cache.builds, ToolCacheBuildSpec(cache) == nil {
            logger.debug("\(skip): only its steps would fill it, and sand does not run steps yet")
            return nil
        }
        // With a cache disk attached, Tart's agent no longer grows the guest's own disk and sand's grow step needs
        // passwordless sudo, so the default takes only images known to grow, and never shrinks a VM's disk.
        if implicit, !linux {
            let without = "VM \(vm) boots without the default github tool cache"
            guard facts?.sudo != nil else {
                logger.debug("\(without): sand does not know yet whether image \(source) can grow its own disk with a cache attached; this boot finds out")
                return nil
            }
            if let note = facts?.implicitGithubRefusal {
                logger.info("\(without): image \(source) cannot grow its own disk with a cache attached (\(note)), and the default never shrinks a VM's disk; list github in vm.toolCaches to take it anyway")
                return nil
            }
        }
        guard let stamp = Self.stamp(of: image) else {
            if cache.builds {
                let state = building.isBuilding(image) ? "is being built" : "is not built yet"
                logger.log(implicit ? .info : .warning, "\(skip): its image for \(platform.stem) \(state)")
            } else {
                logger.warning("\(skip): the image \(image) is not ready (it does not exist yet)")
            }
            return nil
        }
        guard stamp.size % 512 == 0 else {
            logger.warning("\(skip): the image \(image) cannot be a raw disk: its size, \(stamp.size) bytes, is not a whole number of 512-byte sectors")
            return nil
        }
        if let short = Self.tooShort(size: stamp.size, platform: platform) {
            logger.warning("\(skip): the image \(image) cannot be a raw disk: \(short)")
            return nil
        }
        let held = tokenChecks.issues(for: cache)
        if let issue = held.issues.first {
            logger.log(held.first ? .warning : .debug, "\(skip): \(issue)")
            return nil
        }
        // An image attached on the host would give a clone the host is still writing to.
        guard !attachment.isAttached(image, askHdiutil: cache.builds) else {
            logger.warning("\(skip): the image \(image) is attached on this Mac (opened in Finder?); eject it")
            return nil
        }
        guard !refusals.contains(image, stamp: stamp) else {
            logger.debug("\(skip): Tart refused \(image) as a disk, and the file has not changed since; sand tries it again an hour after the refusal")
            return nil
        }
        let suspect = refusals.isSuspect(image, stamp: stamp)
        guard !(suspect && suspectTaken) else {
            logger.debug("\(skip): Tart did not start with it and other caches attached and did not say which it refused, so sand attaches one of those at a time")
            return nil
        }
        if let failure = facts?.toolCacheMountFailure(image: image, stamp: stamp, hostOSBuild: hostOSBuild) {
            logger.debug("\(skip): it did not mount in image \(source) (\(failure)), and neither that image, the cache nor this Mac's macOS has changed since")
            return nil
        }
        let lock = Self.lock(of: cache, image: image, stamp: stamp)
        if linux {
            guard let lock else {
                logger.debug("\(skip): no lock file describes its image \(image) as it is now, so a guest would not know what to mount")
                return nil
            }
            guard Self.volumeUUID(lock) != nil else {
                logger.debug("\(skip): the lock file of \(image) records no volume UUID, which a Linux guest mounts it by")
                return nil
            }
        }
        let destination = clonePath(vm: vm, name: cache.name, image: image)
        guard !destination.contains(":") else {
            logger.warning("\(skip): the clone path \(destination) contains ':', which Tart reads as the start of disk options; move TART_HOME")
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vmDirectory(vm).path, isDirectory: &isDirectory), isDirectory.boolValue else {
            logger.warning("\(skip): its Tart directory \(vmDirectory(vm).path) does not exist")
            return nil
        }
        let code = clone(image, destination)
        guard code == 0 else {
            logger.warning("\(skip): cannot clone \(image) to \(destination): \(Self.reason(code, vmsDirectory: vmsDirectory.path))")
            return nil
        }
        let writable = Self.makeOwnerWritable(destination)
        guard writable == 0 else {
            unlink(destination)
            logger.warning("\(skip): cannot make the clone \(destination) writable: \(String(cString: strerror(writable)))")
            return nil
        }
        if suspect {
            suspectTaken = true
        }
        logger.info("VM \(vm) tool cache \(cache.name): \(destination) cloned from \(image)")
        return Attached(path: destination, image: image, stamp: stamp, cache: Self.guestCache(cache, lock: lock, platform: platform), platform: platform)
    }

    // The lock file of an image sand built, when it describes the image as it is.
    static func lock(of cache: Config.ToolCache, image: String, stamp: Stamp) -> ToolCacheLock? {
        guard cache.builds, case .lock(let lock) = ToolCacheLock.read(ToolCacheFiles(image: image).lockFile), lock.image.inode == stamp.inode else {
            return nil
        }
        return lock
    }

    // In the form /dev/disk/by-uuid names it, so the guest's path and mount source cannot hold anything else.
    static func volumeUUID(_ lock: ToolCacheLock) -> String? {
        lock.uuid.flatMap(UUID.init(uuidString:)).map { $0.uuidString.lowercased() }
    }

    // An image whose lock file describes it gives the guest only the entries and Python frameworks that lock file
    // records, on macOS each entry with the oldest macOS that runs it. Any other image is the operator's own, used as
    // it is. Linux has no frameworks and no minimums, and mounts the volume by its UUID.
    static func guestCache(_ cache: Config.ToolCache, lock: ToolCacheLock?, platform: ToolCachePlatform) -> ToolCacheGuest.Cache {
        var entries: [String]?
        var frameworks: [String] = []
        var uuid: String?
        if let lock {
            let macOS = platform == .macOS
            entries = lock.toolCache.map { list in list.map { entry in (macOS ? entry.minimumOS : nil).map { "\(entry.entry)@\($0)" } ?? entry.entry } }
                ?? lock.tools.map { "\($0.tool.folder)/\($0.version)/\(ToolCacheBuildSpec.architecture)" }
            if macOS {
                let pythons = lock.tools.filter { $0.tool == .python }.map { $0.version.split(separator: ".").prefix(2).joined(separator: ".") }
                frameworks = Array(Set(pythons)).sorted().map { "Python.framework/\($0)" }
            } else {
                uuid = volumeUUID(lock)
            }
        }
        return ToolCacheGuest.Cache(name: cache.name, entries: entries, frameworks: frameworks, env: cache.definition.env ?? [:], commands: cache.definition.commands ?? [:], uuid: uuid)
    }

    // tart clone has just written the VM's own config, which says its system even when the source's cannot be read.
    private func guest(of vm: String, config: Config.VM) -> GuestOS? {
        config.guestOverride ?? detector.guest(vmNamed: vm) ?? detector.guest(for: config.source)
    }

    // clonefile keeps the image's mode, and Tart opens a disk without ro for writing, so a clone of a read-only
    // image would stop the VM from booting.
    static func makeOwnerWritable(_ path: String) -> Int32 {
        var info = stat()
        guard stat(path, &info) == 0, chmod(path, (info.st_mode & 0o7777) | S_IRUSR | S_IWUSR) == 0 else {
            return errno
        }
        return 0
    }

    static func reason(_ code: Int32, vmsDirectory: String) -> String {
        switch code {
        case EXDEV:
            return "the image is not on the same volume as Tart's VMs in \(vmsDirectory), and sand never makes a full copy"
        case ENOTSUP:
            return "the volume does not support copy-on-write clones, and sand never makes a full copy"
        default:
            return String(cString: strerror(code))
        }
    }

    // What sand doctor says about one image: whether it exists and whether it can be cloned into Tart's VMs.
    func doctorLine(image: String) -> (line: String, cloneable: Bool) {
        let prefix = "tool cache image \(image):"
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: image, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return ("\(prefix) does not exist yet; macOS VMs boot without the tool cache until it does", false)
        }
        let values = try? URL(fileURLWithPath: image).resourceValues(forKeys: [.volumeSupportsFileCloningKey])
        if values?.volumeSupportsFileCloning != true {
            return ("\(prefix) exists, but its volume does not support copy-on-write clones", false)
        }
        guard let imageVolume = volume(image), imageVolume == volume(vmsDirectory.path) else {
            return ("\(prefix) exists, but it is not on the same volume as Tart's VMs in \(vmsDirectory.path), so it cannot be cloned there", false)
        }
        return ("\(prefix) exists and can be cloned into \(vmsDirectory.path)", true)
    }

    // Why the image cannot be what a guest of the platform mounts, or nil when it can be, is no file, or cannot be
    // read. For macOS that is a raw disk image with a GPT partition map, as `diskutil image create blank --format RAW`
    // makes it, from its size and the 8 bytes at 512. For Ubuntu it is a bare ext4 file system, from the superblock's
    // magic number, 0xEF53 in little-endian order at byte 56 of the superblock that starts at byte 1024.
    static func formatProblem(image: String, platform: ToolCachePlatform = .macOS) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: image, isDirectory: &isDirectory), !isDirectory.boolValue, let size = stamp(of: image)?.size else {
            return nil
        }
        guard size % 512 == 0 else {
            return "its size, \(size) bytes, is not a whole number of 512-byte sectors"
        }
        let (offset, magic, missing) = formatMark(platform)
        guard size >= Int64(offset) + Int64(magic.count) else {
            return missing
        }
        guard let handle = FileHandle(forReadingAtPath: image) else {
            return nil
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let header = try? handle.read(upToCount: magic.count) else {
            return nil
        }
        return header == magic ? nil : missing
    }

    static func formatMark(_ platform: ToolCachePlatform) -> (offset: UInt64, magic: Data, missing: String) {
        platform == .macOS
            ? (512, Data("EFI PART".utf8), "it has no GPT header at byte 512")
            : (1_080, Data([0x53, 0xEF]), "it has no ext4 superblock magic at byte 1080")
    }

    // Tart does not start a VM with an empty file as a disk, and a file too short for the format mark cannot be one.
    static func tooShort(size: Int64, platform: ToolCachePlatform) -> String? {
        let (offset, magic, missing) = formatMark(platform)
        return size < Int64(offset) + Int64(magic.count) ? "its size, \(size) bytes, is too short: \(missing)" : nil
    }

    static func notADiskImage(_ problem: String, name: String, platform: ToolCachePlatform = .macOS) -> String {
        guard platform == .macOS else {
            return "\(problem), so it holds no ext4 file system, and a guest finds nothing to mount at \(ToolCacheGuest.linuxMountPoint(for: name))"
        }
        return "\(problem), so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no \(ToolCacheGuest.volumeName(for: name)) volume on it"
    }

    // One line per image a VM uses for sand doctor, and a warning for an image that exists but cannot be cloned or does
    // not look like what its guests mount. A missing image is already a validation warning. A Linux VM's image is the
    // one of the Ubuntu its facts name, so it is known once a boot of its image recorded them.
    func doctorReport(_ config: Config, facts: ImageFactsStore? = nil) -> (lines: [String], issues: [ConfigValidationIssue]) {
        var lines: [String] = []
        var issues: [ConfigValidationIssue] = []
        var seen = Set<String>()
        let images = (config.runners.map(\.vm) + config.resolvedRunnerTypes.compactMap(\.vm)).flatMap { vm -> [(cache: Config.ToolCache, platform: ToolCachePlatform, image: String)] in
            guard let platform = ToolCacheBuilds.platform(of: vm, guest: detector.guest(for: vm), facts: facts, detector: detector) else {
                return []
            }
            return vm.resolvedToolCaches.compactMap { cache in cache.image(for: platform).map { (cache, platform, $0) } }
        }.filter { seen.insert($0.image).inserted }
        // An image sand builds and has not built yet gets its line from the builder's report.
        for (cache, platform, image) in images where !(cache.builds && !FileManager.default.fileExists(atPath: image)) {
            let (line, cloneable) = doctorLine(image: image)
            lines.append(line)
            if !cloneable, FileManager.default.fileExists(atPath: image) {
                issues.append(.init(severity: .warning, message: "\(line); \(platform.title) VMs boot without the tool cache."))
            }
            if let problem = Self.formatProblem(image: image, platform: platform) {
                let remedy = cache.builds
                    ? "delete it, and sand builds it again"
                    : "make it with diskutil image create blank --format RAW as How sand works describes"
                issues.append(.init(severity: .warning, message: "tool cache image \(image): \(Self.notADiskImage(problem, name: cache.name, platform: platform)); \(remedy)."))
            }
        }
        return (lines, issues)
    }
}

// Images Tart refused as a disk, each with the file as it was then and the time. Kept in memory only, so a changed
// image or a new start of sand tries the disk again at once. An early end of `tart run` can have another cause, and a
// wrong try costs one more start of one VM while a refusal that stays costs every macOS job its cache, so a refusal
// lasts an hour.
final class ToolCacheRefusals: Sendable {
    static let shared = ToolCacheRefusals()
    static let lifetime: Duration = .seconds(3_600)

    private struct Refusal {
        let stamp: ToolCacheDisk.Stamp
        let at: ContinuousClock.Instant
    }

    private let refused = Mutex<[String: Refusal]>([:])
    // Images that were attached together when Tart ended without naming one, until one boots or is found refused.
    private let suspects = Mutex<[String: ToolCacheDisk.Stamp]>([:])
    private let lifetime: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(lifetime: Duration = ToolCacheRefusals.lifetime, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.lifetime = lifetime
        self.now = now
    }

    func contains(_ image: String, stamp: ToolCacheDisk.Stamp) -> Bool {
        let now = now()
        return refused.withLock { $0[image].map { holds($0, stamp: stamp, now: now) } ?? false }
    }

    // False when the image was already refused as it is now, within the hour.
    func record(_ disk: ToolCacheDisk.Attached) -> Bool {
        let now = now()
        clearSuspects([disk])
        return refused.withLock { refused in
            let known = refused[disk.image].map { holds($0, stamp: disk.stamp, now: now) } ?? false
            refused[disk.image] = Refusal(stamp: disk.stamp, at: now)
            return !known
        }
    }

    func suspect(_ disks: [ToolCacheDisk.Attached]) {
        suspects.withLock { suspects in
            for disk in disks {
                suspects[disk.image] = disk.stamp
            }
        }
    }

    func isSuspect(_ image: String, stamp: ToolCacheDisk.Stamp) -> Bool {
        suspects.withLock { $0[image] == stamp }
    }

    func clearSuspects(_ disks: [ToolCacheDisk.Attached]) {
        suspects.withLock { suspects in
            for disk in disks {
                suspects[disk.image] = nil
            }
        }
    }

    private func holds(_ refusal: Refusal, stamp: ToolCacheDisk.Stamp, now: ContinuousClock.Instant) -> Bool {
        refusal.stamp == stamp && now - refusal.at < lifetime
    }
}

// Host preparation refuses an env that holds the token from host.caches.dotComTokenPath, but a hand-made image never
// goes through it, and a change of env alone does not rebuild a cache of tools, so the same check is made before each
// clone carries the env into a guest. The env and the token file can both change while sand runs, so nothing is kept
// but which findings were already said.
final class ToolCacheTokenChecks: Sendable {
    static let shared = ToolCacheTokenChecks()

    private let said = Mutex<Set<String>>([])
    private let readToken: @Sendable (String) -> String?

    init(readToken: @escaping @Sendable (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) {
        self.readToken = readToken
    }

    // first is true the first time these issues are found for that cache and image.
    func issues(for cache: Config.ToolCache) -> (issues: [String], first: Bool) {
        let env = cache.definition.env ?? [:]
        guard !env.isEmpty, let path = cache.dotComTokenPath else {
            return ([], false)
        }
        let issues = readToken(path).map { ToolCacheEnvNames.tokenIssues(cache: cache.name, env: env, token: $0) } ?? []
        guard !issues.isEmpty else {
            return ([], false)
        }
        let key = ([cache.name, cache.image] + issues).joined(separator: "\u{0}")
        return (issues, said.withLock { $0.insert(key).inserted })
    }
}

// Lines said at their level the first time in a run and at debug after that.
final class ToolCacheSaidOnce: Sendable {
    static let leftOut = ToolCacheSaidOnce()

    private let said = Mutex<Set<String>>([])

    func first(_ key: String) -> Bool {
        said.withLock { $0.insert(key).inserted }
    }
}
