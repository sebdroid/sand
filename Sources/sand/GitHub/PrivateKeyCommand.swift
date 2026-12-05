import Darwin
import Foundation

struct PrivateKeyCommand: Sendable {
    static let defaultTimeLimit: TimeInterval = 60
    static let defaultKillGrace: TimeInterval = 5
    static let defaultOutputLimit = 65_536

    var timeLimit = Self.defaultTimeLimit
    var killGrace = Self.defaultKillGrace
    var outputLimit = Self.defaultOutputLimit
    var groups = KeyCommandGroups.shared

    static func resolve(_ program: String, path: String? = ProcessInfo.processInfo.environment["PATH"]) throws(GitHubAppKeyError) -> String {
        guard !program.isEmpty else {
            throw .programNotFound(name: program, searchPath: path ?? "")
        }
        let candidates: [String]
        if program.contains("/") {
            candidates = [program.hasPrefix("/") ? program : (homeDirectory() as NSString).appendingPathComponent(program)]
        } else {
            candidates = (path ?? "").split(separator: ":").map { ($0 as NSString).appendingPathComponent(program) }
        }
        var firstNotExecutable: String?
        for candidate in candidates {
            var info = stat()
            guard stat(candidate, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                continue
            }
            if access(candidate, X_OK) == 0 {
                return candidate
            }
            firstNotExecutable = firstNotExecutable ?? candidate
        }
        if let firstNotExecutable {
            throw .notExecutable(path: firstNotExecutable)
        }
        throw .programNotFound(name: program, searchPath: program.contains("/") ? nil : path ?? "")
    }

    static func homeDirectory() -> String {
        var isDirectory: ObjCBool = false
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty,
           FileManager.default.fileExists(atPath: home, isDirectory: &isDirectory), isDirectory.boolValue {
            return home
        }
        return NSHomeDirectory()
    }

    func run(program: String, arguments: [String]) async throws(GitHubAppKeyError) -> [UInt8] {
        let flag = CancelFlag()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<[UInt8], GitHubAppKeyError>, Never>) in
                DispatchQueue.global().async {
                    continuation.resume(returning: runBlocking(program: program, arguments: arguments, cancelled: flag))
                }
            }
        } onCancel: {
            flag.cancel()
        }
        return try result.get()
    }

    private func runBlocking(program: String, arguments: [String], cancelled: CancelFlag) -> Result<[UInt8], GitHubAppKeyError> {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else {
            return .failure(.spawnFailed(program: program, reason: String(cString: strerror(errno))))
        }
        guard pipe(&errPipe) == 0 else {
            let reason = String(cString: strerror(errno))
            outPipe.forEach { close($0) }
            return .failure(.spawnFailed(program: program, reason: reason))
        }
        for fd in outPipe + errPipe {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        var readEnds = [outPipe[0], errPipe[0]]
        defer { readEnds.filter { $0 >= 0 }.forEach { close($0) } }
        for fd in readEnds {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }

        let spawned = groups.launch(cancelled) {
            spawn(program: program, arguments: arguments, stdout: outPipe[1], stderr: errPipe[1])
        } ?? .failure(.cancelled(program: program))
        close(outPipe[1])
        close(errPipe[1])
        let pid: pid_t
        switch spawned {
        case let .success(value):
            pid = value
        case let .failure(error):
            return .failure(error)
        }
        // The group is killed before the leader is reaped, so nothing the command started outlives it
        // and the leader's pid cannot be reused as a group id in between.
        defer {
            kill(-pid, SIGKILL)
            groups.finish(cancelled)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }

        var output = [UInt8](repeating: 0, count: outputLimit + 1)
        var outputCount = 0
        var scratch = [UInt8](repeating: 0, count: 4096)
        var stderrBytes = 0
        defer {
            output.zeroize()
            scratch.zeroize()
        }

        let deadline = ContinuousClock.now + .milliseconds(Int(timeLimit * 1000))
        while readEnds.contains(where: { $0 >= 0 }) || !Self.hasExited(pid) {
            if cancelled.isCancelled {
                stop(pid)
                return .failure(.cancelled(program: program))
            }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else {
                stop(pid)
                return .failure(.timedOut(program: program, seconds: timeLimit))
            }
            let sliceMilliseconds = Int32(min(100, max(1, remaining / .milliseconds(1))))
            guard readEnds.contains(where: { $0 >= 0 }) else {
                usleep(useconds_t(min(10, sliceMilliseconds)) * 1000)
                continue
            }
            var fds = readEnds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&fds, nfds_t(fds.count), sliceMilliseconds)
            if ready < 0, errno != EINTR {
                stop(pid)
                return .failure(.spawnFailed(program: program, reason: String(cString: strerror(errno))))
            }
            guard ready > 0 else {
                continue
            }
            if readEnds[0] >= 0, fds[0].revents != 0 {
                let count = output.withUnsafeMutableBytes { buffer in
                    read(readEnds[0], buffer.baseAddress! + outputCount, buffer.count - outputCount)
                }
                if count > 0 {
                    outputCount += count
                    if outputCount > outputLimit {
                        stop(pid)
                        return .failure(.outputTooLarge(program: program, limit: outputLimit))
                    }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    close(readEnds[0])
                    readEnds[0] = -1
                }
            }
            if readEnds[1] >= 0, fds[1].revents != 0 {
                let count = read(readEnds[1], &scratch, scratch.count)
                if count > 0 {
                    stderrBytes += count
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    close(readEnds[1])
                    readEnds[1] = -1
                }
            }
        }

        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
        if info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED {
            return .failure(.signaled(program: program, signal: info.si_status))
        }
        if info.si_status != 0 {
            return .failure(.exited(program: program, status: info.si_status, stderrBytes: stderrBytes))
        }
        return .success(Array(output[0..<outputCount]))
    }

    private func spawn(program: String, arguments: [String], stdout: Int32, stderr: Int32) -> Result<pid_t, GitHubAppKeyError> {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        posix_spawn_file_actions_addchdir_np(&actions, Self.homeDirectory())

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // sand ignores SIGINT and SIGTERM for its own shutdown handling, and ignored signals survive exec.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGUSR1, SIGUSR2, SIGCHLD] {
            sigaddset(&defaults, signal)
        }
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, program, &actions, &attributes, argv, environ)
        guard result == 0 else {
            return .failure(.spawnFailed(program: program, reason: String(cString: strerror(result))))
        }
        return .success(pid)
    }

    private func stop(_ pid: pid_t) {
        kill(-pid, SIGTERM)
        let graceEnd = ContinuousClock.now + .milliseconds(Int(killGrace * 1000))
        while !Self.hasExited(pid), ContinuousClock.now < graceEnd {
            usleep(10_000)
        }
        kill(-pid, SIGKILL)
    }

    fileprivate static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 else {
            return true
        }
        return info.si_pid == pid
    }
}

// A key command runs in its own process group, which a signal that ends sand does not reach,
// so while one runs, SIGINT, SIGTERM and SIGHUP stop its group before sand exits.
// A signal that is already ignored or handled is left alone: sand would not exit on it here,
// or its handler stops the groups itself.
final class KeyCommandGroups: @unchecked Sendable {
    static let shared = KeyCommandGroups()
    static let guardedSignals = [SIGINT, SIGTERM, SIGHUP]

    private let lock = NSLock()
    private let guardsSignals: Bool
    private let beforeSignalExit: (@Sendable (KeyCommandGroups) -> Void)?
    private var running: [ObjectIdentifier: (flag: CancelFlag, pid: pid_t)] = [:]
    private var closed = false
    private var exiting = false
    private var held = 0
    private var guards: [(signal: Int32, source: DispatchSourceSignal)] = []

    // `beforeSignalExit` is for tests: it runs between a guard's stop and its exit().
    init(guardsSignals: Bool = true, beforeSignalExit: (@Sendable (KeyCommandGroups) -> Void)? = nil) {
        self.guardsSignals = guardsSignals
        self.beforeSignalExit = beforeSignalExit
    }

    var heldForExit: Int {
        lock.withLock { held }
    }

    fileprivate func launch(_ flag: CancelFlag, _ spawn: () -> Result<pid_t, GitHubAppKeyError>) -> Result<pid_t, GitHubAppKeyError>? {
        let launched = lock.withLock { () -> (holds: Bool, result: Result<pid_t, GitHubAppKeyError>?) in
            guard !joinsExit() else {
                return (true, nil)
            }
            guard !closed else {
                return (false, nil)
            }
            if running.isEmpty {
                installGuards()
            }
            let result = spawn()
            if case let .success(pid) = result {
                running[ObjectIdentifier(flag)] = (flag, pid)
            } else if running.isEmpty {
                removeGuards()
            }
            return (false, result)
        }
        if launched.holds {
            waitForExit()
        }
        return launched.result
    }

    // Called before the leader is reaped, so every pid listed here still names its group.
    fileprivate func finish(_ flag: CancelFlag) {
        let holds = lock.withLock { () -> Bool in
            guard !joinsExit() else {
                return true
            }
            running[ObjectIdentifier(flag)] = nil
            if running.isEmpty {
                removeGuards()
            }
            return false
        }
        if holds {
            waitForExit()
        }
    }

    // Once a guard has begun its exit, a command's thread never returns: a failure that the guard's own stop caused,
    // or the refusal of a command started after it, would otherwise reach a caller that reports it and exits with
    // its own code. Called with the lock held.
    private func joinsExit() -> Bool {
        if exiting {
            held += 1
        }
        return exiting
    }

    private func waitForExit() -> Never {
        while true {
            pause()
        }
    }

    // For a graceful shutdown: running commands stop their groups and return, and no new one starts.
    func cancelAll() {
        lock.withLock {
            closed = true
            running.values.forEach { $0.flag.cancel() }
        }
    }

    // For a path that may go on, such as a process replacement. The lock is held throughout, so no leader is reaped
    // while its group is signalled.
    func stopAll(grace: TimeInterval = PrivateKeyCommand.defaultKillGrace) {
        lock.withLock { stopLocked(grace: grace) }
    }

    // For a signal's exit: as a guard's, a stopped command's thread never returns, so its caller cannot report the
    // failure and exit with a code of its own first.
    func stopAllForExit(grace: TimeInterval) {
        lock.withLock {
            exiting = true
            stopLocked(grace: grace)
        }
    }

    private func stopLocked(grace: TimeInterval) {
        closed = true
        let pids = running.values.map(\.pid)
        guard !pids.isEmpty else {
            return
        }
        pids.forEach { kill(-$0, SIGTERM) }
        let graceEnd = ContinuousClock.now + .milliseconds(Int(grace * 1000))
        while pids.contains(where: { !PrivateKeyCommand.hasExited($0) }), ContinuousClock.now < graceEnd {
            usleep(10_000)
        }
        pids.forEach { kill(-$0, SIGKILL) }
    }

    // A guard's signal that finds no command running and the default action back came after the last command
    // finished, whose caller may already be in exit(). Instead of a second exit(), the signal is sent again to that
    // default action. It may land after kill() returns, so a command started in between waits for it instead of
    // ignoring it. Any other disposition was set by sand's own handler after the guards installed, and the guard
    // exits as it always did.
    func exitOnSignal(_ signalValue: Int32) {
        SignalExit.lock.lock()
        let resent = lock.withLock { () -> Bool in
            exiting = true
            if running.isEmpty, Self.hasDefaultAction(signalValue) {
                kill(getpid(), signalValue)
                return true
            }
            stopLocked(grace: PrivateKeyCommand.defaultKillGrace)
            return false
        }
        guard !resent else {
            SignalExit.lock.unlock()
            return
        }
        beforeSignalExit?(self)
        Darwin.exit(128 + signalValue)
    }

    private static func hasDefaultAction(_ signalValue: Int32) -> Bool {
        var current = sigaction()
        return sigaction(signalValue, nil, &current) == 0 && current.__sigaction_u.__sa_handler == nil
    }

    // After a process replacement that failed, so this process can load keys again.
    func reopen() {
        lock.withLock { closed = false }
    }

    // The source is listening before the default action goes, so a signal in between still ends sand.
    private func installGuards() {
        guard guardsSignals else {
            return
        }
        for signalValue in Self.guardedSignals where Self.hasDefaultAction(signalValue) {
            let source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
            source.setEventHandler { [self] in
                exitOnSignal(signalValue)
            }
            source.resume()
            signal(signalValue, SIG_IGN)
            guards.append((signalValue, source))
        }
    }

    // The default action comes back before the source goes, so a signal in between still ends sand.
    private func removeGuards() {
        for (signalValue, source) in guards {
            signal(signalValue, SIG_DFL)
            source.cancel()
        }
        guards = []
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}
