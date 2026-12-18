import Darwin
import Foundation

// The program sand was started as, resolved once at start. A symlink such as /usr/local/bin/sand is kept as it is,
// so a restart runs whatever version the link points at by then.
enum LaunchPath {
    static func resolve(argv0: String, currentDirectory: String, path: String?) -> String? {
        if argv0.hasPrefix("/") {
            return argv0
        }
        if argv0.contains("/") {
            return URL(fileURLWithPath: currentDirectory).appendingPathComponent(argv0).standardizedFileURL.path
        }
        for directory in (path ?? "").split(separator: ":").map(String.init) where !directory.isEmpty {
            let candidate = (directory as NSString).appendingPathComponent(argv0)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return directory.hasPrefix("/") ? candidate : URL(fileURLWithPath: currentDirectory).appendingPathComponent(candidate).standardizedFileURL.path
            }
        }
        return nil
    }

    static func current() -> String? {
        resolve(
            argv0: CommandLine.arguments.first ?? "",
            currentDirectory: FileManager.default.currentDirectoryPath,
            path: ProcessInfo.processInfo.environment["PATH"]
        )
    }

    // Where a link points, or the path itself when it is no link.
    static func target(of path: String) -> String {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
            return path
        }
        if destination.hasPrefix("/") {
            return destination
        }
        return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(destination).standardizedFileURL.path
    }

    static func program(_ path: String?) -> String {
        path.map { "\($0) -> \(target(of: $0))" } ?? "unknown"
    }
}

// The content of the program at the launch path when sand started, which a config change that needs no reload compares
// with what the path holds now: a newer sand installed at that path still takes a full reload to run. Content, because
// a copy over the file keeps its path, inode and, with `cp -p`, its date.
struct RunningProgram: Sendable {
    let path: String
    let sha256: String?
    private let read: @Sendable (String) -> String?

    init(path: String, read: @escaping @Sendable (String) -> String? = RunningProgram.sha256(of:)) {
        self.path = path
        self.read = read
        sha256 = read(path)
    }

    // Why a reload is still needed for the program, or nil when the path holds the program that runs.
    func replaced() -> String? {
        guard let sha256 else {
            return "sand could not read \(path) when it started, so it cannot tell whether a newer sand is there"
        }
        guard let now = read(path) else {
            return "sand cannot read \(path)"
        }
        return now == sha256 ? nil : "\(path) holds another program than the one that runs"
    }

    static func sha256(of path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)).map(ConfigFile.sha256)
    }
}

// What a reload hands to the process that replaces it: the checked config's bytes, in a file only the user can read,
// the runs each stopAfter entry has completed, and the descriptor of serve.lock, which the new image keeps.
struct ReloadCarry: Codable, Sendable, Equatable {
    static let variable = "SAND_RELOAD_CARRY"
    static let fileName = "reload-carry.yml"

    let file: String
    let sha256: String
    let runs: [String: Int]
    var serveLock: Int32? = nil

    // Replaced in one rename, so a reader never sees half of it.
    static func write(_ snapshot: ConfigSnapshot, directory: URL, name: String = fileName) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(name)
        let temporary = directory.appendingPathComponent(".\(name).\(getpid())")
        unlink(temporary.path)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw CocoaError.error(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errno))])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: snapshot.data)
            try handle.close()
        } catch {
            unlink(temporary.path)
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw CocoaError.error(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
        }
        return url
    }

    // Read and removed from the environment before sand starts any child, so no tart or ssh process inherits it.
    static func take(
        get: (String) -> String? = { getenv($0).map { String(cString: $0) } },
        unset: (String) -> Void = { unsetenv($0) }
    ) -> ReloadCarry? {
        guard let value = get(variable) else {
            return nil
        }
        unset(variable)
        return try? JSONDecoder().decode(ReloadCarry.self, from: Data(value.utf8))
    }

    func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // The carried content as a snapshot of the config at `path`, when the file still holds what was checked.
    func snapshot(path: String) -> ConfigSnapshot? {
        guard let data = FileManager.default.contents(atPath: file), ConfigFile.sha256(data) == sha256 else {
            return nil
        }
        return ConfigSnapshot(path: Config.expandPath(path), data: data)
    }

    func remove() {
        unlink(file)
    }
}

protocol ProcessReplacing: Sendable {
    // Returns only when the image could not be replaced, with the error number.
    func replace(path: String, arguments: [String], environment: [String: String], inheriting: [Int32]) -> Int32
}

// posix_spawn with POSIX_SPAWN_SETEXEC replaces the image and keeps the pid, like execve. CLOEXEC_DEFAULT closes every
// descriptor but 0, 1, 2 and those it inherits by name, SETSIGDEF puts the ignored SIGINT, SIGTERM and SIGQUIT back to
// their default action, and an ignored SIGHUP or SIGUSR1 stays ignored, so neither can end the new image before it
// listens for it.
struct PosixSpawnReplacement: ProcessReplacing {
    func replace(path: String, arguments: [String], environment: [String: String], inheriting: [Int32] = []) -> Int32 {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var defaults = Self.signalSet([SIGINT, SIGTERM, SIGQUIT])
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t(0)
        posix_spawnattr_setsigmask(&attributes, &mask)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [0, 1, 2] + inheriting {
            posix_spawn_file_actions_addinherit_np(&actions, descriptor)
        }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        // In testing, posix_spawn refused a descriptor marked close-on-exec with EBADF, inherit action or not, so the
        // mark comes off just before the replacement and goes back if it fails.
        let marked = inheriting.filter { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 }
        for descriptor in marked {
            _ = fcntl(descriptor, F_SETFD, 0)
        }
        var pid = pid_t()
        let error = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        for descriptor in marked {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        return error
    }

    // sigemptyset and sigaddset are macros Swift does not import.
    static func signalSet(_ signals: [Int32]) -> sigset_t {
        signals.reduce(sigset_t(0)) { $0 | sigset_t(1) << sigset_t($1 - 1) }
    }
}
