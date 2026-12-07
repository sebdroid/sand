import CryptoKit
import Darwin
import Foundation

enum SSHFilesError: LocalizedError, CustomStringConvertible {
    case unsafeDirectory(String)
    case cannotWrite(path: String, reason: String)

    var description: String {
        switch self {
        case .unsafeDirectory(let path):
            return "\(path) is not a directory that only this user owns"
        case .cannotWrite(let path, let reason):
            return "cannot write \(path): \(reason)"
        }
    }

    var errorDescription: String? {
        description
    }
}

/// The files sand keeps for one VM while it runs: the known-hosts file that pins the VM's host key and, once the
/// login key is in place, its key pair.
struct VMSSHFiles: Sendable, Equatable {
    let directory: URL

    var knownHosts: URL {
        directory.appendingPathComponent("known_hosts")
    }

    var privateKey: URL {
        directory.appendingPathComponent("id_ed25519")
    }

    // O_EXCL and O_NOFOLLOW: the file is new, so nobody else can hold it open, and it is never a link elsewhere.
    func write(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, SSHFileStore.fileMode)
        guard descriptor >= 0 else {
            throw SSHFilesError.cannotWrite(path: url.path, reason: String(cString: strerror(errno)))
        }
        defer {
            close(descriptor)
        }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count else {
            throw SSHFilesError.cannotWrite(path: url.path, reason: String(cString: strerror(errno)))
        }
    }
}

/// Owns every per-VM SSH file. Each sand process keeps its VMs' files under `<state>/ssh/<pid>-<start>/<vm>`, so two
/// sand runs on one Mac never touch each other's files, and the folder of a sand that was killed is found by its pid
/// and the time that process started, which tells it apart from a later process that got the same pid.
struct SSHFileStore: Sendable, Equatable {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600

    let root: URL
    let owner: Int32
    let started: Int64?

    init(root: URL, owner: Int32, started: Int64? = nil) {
        self.root = root
        self.owner = owner
        self.started = started
    }

    static func standard(stateDirectory: URL) -> SSHFileStore {
        let pid = getpid()
        return SSHFileStore(root: stateDirectory.appendingPathComponent("ssh", isDirectory: true), owner: pid, started: startTime(of: pid))
    }

    var processDirectory: URL {
        root.appendingPathComponent(Self.folderName(pid: owner, started: started), isDirectory: true)
    }

    func directory(vm: String) -> URL {
        processDirectory.appendingPathComponent(Self.safeName(vm), isDirectory: true)
    }

    /// A new, empty folder for the VM. Files of an earlier VM with the same name are removed first.
    func create(vm: String) throws -> VMSSHFiles {
        try Self.ownedDirectory(root, intermediate: true)
        try Self.ownedDirectory(processDirectory, intermediate: false)
        let directory = directory(vm: vm)
        try? FileManager.default.removeItem(at: directory)
        try Self.ownedDirectory(directory, intermediate: false)
        return VMSSHFiles(directory: directory)
    }

    func remove(vm: String) {
        try? FileManager.default.removeItem(at: directory(vm: vm))
    }

    /// At start: removes this process's folder, left by the process it replaced in a reload, and the folder of every
    /// sand that is no longer running, including one whose pid now belongs to a process that started later. Returns
    /// the folders it removed.
    @discardableResult
    func sweep(startTime: (Int32) -> Int64? = { SSHFileStore.startTime(of: $0) }) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var removed: [URL] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard let (pid, folderStarted) = Self.parseFolderName(name) else {
                continue
            }
            let mine = name == processDirectory.lastPathComponent
            let live = mine ? nil : startTime(pid)
            let gone = live == nil || (folderStarted != nil && folderStarted != live)
            guard mine || gone else {
                continue
            }
            if (try? FileManager.default.removeItem(at: entry)) != nil {
                removed.append(entry)
            }
        }
        return removed
    }

    /// When the process started, in microseconds since 1970, or nil when no process has this pid.
    static func startTime(of pid: Int32) -> Int64? {
        guard pid > 0 else {
            return nil
        }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let start = info.kp_proc.p_un.__p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }

    static func folderName(pid: Int32, started: Int64?) -> String {
        started.map { "\(pid)-\($0)" } ?? String(pid)
    }

    private static func parseFolderName(_ name: String) -> (Int32, Int64?)? {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard let pid = parts.first.flatMap({ Int32($0) }), pid > 0, parts.count <= 2 else {
            return nil
        }
        guard parts.count == 2 else {
            return (pid, nil)
        }
        guard let started = Int64(parts[1]) else {
            return nil
        }
        return (pid, started)
    }

    // A VM name is used in a path and as a known-hosts host name, where '/', spaces, commas and wildcards mean something.
    // A name that had to change gets a hash of the original, so two runner names never share a folder or an alias.
    static func safeName(_ name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let mapped = String(name.map { allowed.contains($0) ? $0 : "_" })
        let safe = mapped.hasPrefix(".") || mapped.isEmpty ? "_" + mapped : mapped
        guard safe != name else {
            return name
        }
        let digest = SHA256.hash(data: Data(name.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(safe)-\(digest)"
    }

    private static func ownedDirectory(_ url: URL, intermediate: Bool) throws {
        if intermediate {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // VMs that boot at once make the same folders, so a folder another VM made first is a success.
        if mkdir(url.path, directoryMode) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw SSHFilesError.unsafeDirectory(url.path)
        }
        if info.st_mode & 0o777 != directoryMode, chmod(url.path, directoryMode) != 0 {
            throw SSHFilesError.unsafeDirectory(url.path)
        }
    }
}
