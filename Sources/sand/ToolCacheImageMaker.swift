import Darwin
import Foundation

// Whether a disk image file is attached on this Mac, best effort: Tart holds no lock on an attached disk, and
// nothing documents that DiskImages holds an flock, so `hdiutil info` is asked as well.
struct ToolCacheAttachment: Sendable {
    let attachedImages: @Sendable () -> Set<String>

    // Only the flock test, for places where sand must not start a child process of its own.
    static let flockOnly = ToolCacheAttachment(attachedImages: { [] })

    static let system = ToolCacheAttachment(attachedImages: { ToolCacheAttachment.hdiutilImages() })

    // A hand-made image gets only the flock test, so a boot that uses one never waits on a child process.
    func isAttached(_ path: String, askHdiutil: Bool = true) -> Bool {
        if Self.flockHeld(path) {
            return true
        }
        guard askHdiutil else {
            return false
        }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return attachedImages().contains { $0 == path || $0 == real }
    }

    // A shared probe never conflicts with another probe, and still fails against an exclusive holder.
    static func flockHeld(_ path: String) -> Bool {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return false
        }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_SH | LOCK_NB) == 0 {
            flock(descriptor, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    static let hdiutilTimeout: TimeInterval = 10

    // `hdiutil info` only reads: it lists the images attached now, each with its image-path. One that does not
    // answer in time counts as nothing attached, so a hung diskimagesiod never holds up a boot.
    static func hdiutilImages(timeout: TimeInterval = hdiutilTimeout) -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["info", "-plist"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do {
            try process.run()
        } catch {
            return []
        }
        let data = OutputBox()
        let read = DispatchGroup()
        read.enter()
        DispatchQueue.global().async {
            data.set(output.fileHandleForReading.readDataToEndOfFile())
            read.leave()
        }
        guard ended.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return []
        }
        guard read.wait(timeout: .now() + 1) == .success else {
            return []
        }
        return images(fromInfo: data.get())
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ new: Data) {
            lock.withLock { data = new }
        }

        func get() -> Data {
            lock.withLock { data }
        }
    }

    static func images(fromInfo data: Data) -> Set<String> {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = root["images"] as? [[String: Any]] else {
            return []
        }
        return Set(images.compactMap { $0["image-path"] as? String })
    }
}

// The empty image a build fills. For macOS a clone of the operator's template when there is one, or else a new one
// from diskutil: a volume a macOS guest formats opens only in that guest, so it is always made on the host. For Linux a
// marked empty file that the builder formats as ext4.
struct ToolCacheImageMaker: Sendable {
    // An exact count of bytes: diskutil reads sizes in base ten, so no unit letter is ever passed.
    static let bytes: Int64 = 64_000_000_000
    static let diskutil = "/usr/sbin/diskutil"
    static let timeout: TimeInterval = 120

    enum Made: Sendable, Equatable {
        case template(String)
        case diskutil(seconds: Double)
    }

    struct Failure: Error, Equatable {
        let reason: String
        let hint: String?
    }

    let processRunner: ProcessRunning
    let attachment: ToolCacheAttachment
    var clone: ToolCacheDisk.Clone = ToolCacheDisk.systemClone
    var timeout: TimeInterval = ToolCacheImageMaker.timeout

    static func arguments(_ path: String, name: String) -> [String] {
        ["image", "create", "blank", "--format", "RAW", "--size", String(bytes), "--volumeName", ToolCacheGuest.volumeName(for: name), path]
    }

    // What sand doctor and the log give an operator to run once in a terminal when diskutil fails where sand runs.
    static func templateCommand(_ files: ToolCacheFiles, name: String) -> String {
        "diskutil image create blank --format RAW --size \(bytes) --volumeName \(ToolCacheGuest.volumeName(for: name)) '\(files.template)'"
    }

    // A file of exactly the size asked for, with a GPT header in its second sector.
    static func problem(_ path: String) -> String? {
        guard let identity = toolCacheFileIdentity(path) else {
            return "\(path) does not exist"
        }
        guard identity.bytes == bytes else {
            return "\(path) is \(identity.bytes) bytes, not \(bytes)"
        }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            return "\(path) cannot be read: \(String(cString: strerror(errno)))"
        }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 8)
        guard pread(descriptor, &header, 8, 512) == 8, header == Array("EFI PART".utf8) else {
            return "\(path) has no GPT header at offset 512"
        }
        return nil
    }

    // The Linux builder formats the disk itself and proves it by its exact size and by the mark at byte 0.
    static let linuxBytes: Int64 = 68_719_476_736

    // The empty Linux image: a file that did not exist, made exactly linuxBytes long, with only the mark and a random
    // value of this build written at its start, so the rest reads as zeros and takes no space. Returns the value.
    static func makeLinux(at path: String) throws -> String {
        let value = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw Failure(reason: "cannot make \(path): \(String(cString: strerror(errno)))", hint: nil)
        }
        defer { close(descriptor) }
        let mark = Array((ToolCacheBuilderGuest.diskMarkPrefix + value).utf8)
        guard ftruncate(descriptor, off_t(linuxBytes)) == 0, pwrite(descriptor, mark, mark.count, 0) == mark.count else {
            let reason = String(cString: strerror(errno))
            unlink(path)
            throw Failure(reason: "cannot write \(path): \(reason)", hint: nil)
        }
        return value
    }

    // name is the cache's, which names the volume the guests look for.
    func make(_ files: ToolCacheFiles, name: String, at path: String) async throws -> Made {
        unlink(path)
        let volume = ToolCacheGuest.volumeName(for: name)
        let template = files.template
        if FileManager.default.fileExists(atPath: template) {
            if attachment.isAttached(template) {
                throw Failure(reason: "the template \(template) is attached on this Mac (opened in Finder?); eject the volume \(volume)", hint: nil)
            }
            if let problem = Self.problem(template) {
                throw Failure(reason: "the template is not an empty image sand can use: \(problem)", hint: Self.templateCommand(files, name: name))
            }
            let code = clone(template, path)
            guard code == 0 else {
                throw Failure(reason: "cannot clone the template \(template): \(ToolCacheDisk.reason(code, vmsDirectory: files.folder.path))", hint: nil)
            }
            return .template(template)
        }
        let started = ContinuousClock.now
        let runner = processRunner
        let arguments = Self.arguments(path, name: name)
        do {
            _ = try await runWithTimeout(timeout) {
                try await runner.run(executable: Self.diskutil, arguments: arguments, environment: [:], outputLimit: 64 * 1024, wait: true)
            }
        } catch let error as ProcessRunnerError {
            unlink(path)
            let detail: String
            if case let .failed(exitCode, _, stderr, _) = error {
                let words = stderr.trimmingCharacters(in: .whitespacesAndNewlines).escapingControlCharacters()
                detail = "exit status \(exitCode)" + (words.isEmpty ? "" : ": \(words)")
            } else {
                detail = error.localizedDescription
            }
            throw Failure(reason: "diskutil image create failed (\(detail))", hint: Self.templateCommand(files, name: name))
        } catch is TimeoutError {
            unlink(path)
            throw Failure(reason: "diskutil image create did not finish within \(Int(timeout))s", hint: Self.templateCommand(files, name: name))
        }
        if let problem = Self.problem(path) {
            unlink(path)
            throw Failure(reason: "diskutil image create made no usable image: \(problem)", hint: Self.templateCommand(files, name: name))
        }
        if attachment.isAttached(path) {
            throw Failure(reason: "diskutil left \(path) attached on this Mac; eject the volume \(volume) in Finder or with diskutil eject", hint: nil)
        }
        return .diskutil(seconds: (ContinuousClock.now - started).seconds)
    }
}
