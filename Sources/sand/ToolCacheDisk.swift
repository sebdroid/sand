import Darwin
import Foundation
import Synchronization

// Each macOS VM gets its own copy-on-write clone of the tool cache image, inside the VM's Tart directory. Tart
// deletes that whole directory with the VM, so every path that deletes a VM deletes its clone too, and the image
// itself is never attached to a VM.
struct ToolCacheDisk: Sendable {
    typealias Clone = @Sendable (_ source: String, _ destination: String) -> Int32
    typealias Volume = @Sendable (_ path: String) -> dev_t?

    // The clone attached to one VM, and the image it came from as the image was when it was cloned.
    struct Attached: Sendable, Equatable {
        let path: String
        let image: String
        let stamp: Stamp
    }

    // The file's identity is in it too, so an image replaced by another file with the same size and time is new.
    struct Stamp: Sendable, Equatable {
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

    init(
        detector: GuestOSDetector,
        clone: @escaping Clone = ToolCacheDisk.systemClone,
        volume: @escaping Volume = ToolCacheDisk.device,
        refusals: ToolCacheRefusals = .shared,
        attachment: ToolCacheAttachment = .flockOnly,
        building: ToolCacheBuildStatus = .shared
    ) {
        self.detector = detector
        self.clone = clone
        self.volume = volume
        self.refusals = refusals
        self.attachment = attachment
        self.building = building
    }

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

    // The clone keeps the image's extension, in case the Virtualization framework tells a format by its name.
    static func cloneName(image: String) -> String {
        let pathExtension = URL(fileURLWithPath: image).pathExtension
        return pathExtension.isEmpty ? "sand-tool-cache" : "sand-tool-cache.\(pathExtension)"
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
    func clonePath(vm: String, image: String) -> String {
        vmDirectory(vm).appendingPathComponent(Self.cloneName(image: image)).path
    }

    // The clone to attach, or nil to boot without the cache. Every reason for nil but an opt-out or a Linux
    // guest is one warning. A guest whose system cannot be told counts as macOS.
    func prepare(vm: String, config: Config.VM, logger: Logger) -> Attached? {
        guard let image = config.toolCache?.activeImage, guest(of: vm, config: config) != .linux else {
            return nil
        }
        let destination = clonePath(vm: vm, image: image)
        let skip = "VM \(vm) boots without the tool cache"
        guard let stamp = Self.stamp(of: image) else {
            let why = if building.isBuilding(image) {
                "the image is being built"
            } else if config.toolCache?.builds == true {
                "sand has not built the image \(image) yet (sand doctor says why)"
            } else {
                "the image \(image) is not ready (it does not exist yet)"
            }
            logger.warning("\(skip): \(why)")
            return nil
        }
        // An image attached on the host would give a clone the host is still writing to.
        guard !attachment.isAttached(image, askHdiutil: config.toolCache?.builds == true) else {
            logger.warning("\(skip): the image \(image) is attached on this Mac (opened in Finder?); eject it")
            return nil
        }
        guard !refusals.contains(image, stamp: stamp) else {
            logger.debug("\(skip): Tart refused \(image) as a disk, and the file has not changed since; sand tries it again an hour after the refusal")
            return nil
        }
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
        logger.info("VM \(vm) tool cache: \(destination) cloned from \(image)")
        return Attached(path: destination, image: image, stamp: stamp)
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

    // Why the image cannot be a raw disk image with a GPT partition map, as `diskutil image create blank --format RAW`
    // makes it, from its size and the 8 bytes at 512, or nil when it can be, is no file, or cannot be read.
    static func formatProblem(image: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: image, isDirectory: &isDirectory), !isDirectory.boolValue, let size = stamp(of: image)?.size else {
            return nil
        }
        guard size % 512 == 0 else {
            return "its size, \(size) bytes, is not a whole number of 512-byte sectors"
        }
        let noHeader = "it has no GPT header at byte 512"
        guard size > 512 else {
            return noHeader
        }
        guard let handle = FileHandle(forReadingAtPath: image) else {
            return nil
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: 512)) != nil, let header = try? handle.read(upToCount: 8) else {
            return nil
        }
        return header == Data("EFI PART".utf8) ? nil : noHeader
    }

    static func notADiskImage(_ problem: String) -> String {
        "\(problem), so it is not a raw disk image with a partition map. Tart may refuse it, or a guest finds no SandToolCache volume on it"
    }

    // One line per image a macOS VM uses for sand doctor, and a warning for an image that exists but cannot be
    // cloned or does not look like a disk image. A missing image is already a validation warning.
    func doctorReport(_ config: Config) -> (lines: [String], issues: [ConfigValidationIssue]) {
        var lines: [String] = []
        var issues: [ConfigValidationIssue] = []
        let images = ConfigValidator.toolCacheImages(runners: config.runners, types: config.resolvedRunnerTypes, where: { detector.guest(for: $0) != .linux })
        let built = Set(ConfigValidator.toolCacheBuildImages(runners: config.runners, types: config.resolvedRunnerTypes))
        // An image sand builds and has not built yet gets its line from the builder's report.
        for image in images where !(built.contains(image) && !FileManager.default.fileExists(atPath: image)) {
            let (line, cloneable) = doctorLine(image: image)
            lines.append(line)
            if !cloneable, FileManager.default.fileExists(atPath: image) {
                issues.append(.init(severity: .warning, message: "\(line); macOS VMs boot without the tool cache."))
            }
            if let problem = Self.formatProblem(image: image) {
                let remedy = built.contains(image)
                    ? "delete it, and sand builds it again"
                    : "make it with diskutil image create blank --format RAW as How sand works describes"
                issues.append(.init(severity: .warning, message: "tool cache image \(image): \(Self.notADiskImage(problem)); \(remedy)."))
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
        return refused.withLock { refused in
            let known = refused[disk.image].map { holds($0, stamp: disk.stamp, now: now) } ?? false
            refused[disk.image] = Refusal(stamp: disk.stamp, at: now)
            return !known
        }
    }

    private func holds(_ refusal: Refusal, stamp: ToolCacheDisk.Stamp, now: ContinuousClock.Instant) -> Bool {
        refusal.stamp == stamp && now - refusal.at < lifetime
    }
}
