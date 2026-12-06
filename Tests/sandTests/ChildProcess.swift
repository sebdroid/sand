import Darwin
import Foundation

struct ChildRun: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// Runs a program to its end and returns its exit status and output.
///
/// The suite starts every test at once. A test that blocked one of Swift's shared threads on a child held back every
/// other test, and Foundation's Process needs Dispatch workers to see its child's output and exit, which a process this
/// busy gets late. So the child is started with posix_spawn and read and reaped on a thread of its own.
///
/// `mergingErrors` sends standard error into the same pipe as standard output, in the order the child writes them.
/// Standard input is /dev/null, and the child inherits no descriptor but those three.
func runChild(
    _ executable: String,
    _ arguments: [String],
    in folder: URL? = nil,
    environment: [String: String]? = nil,
    mergingErrors: Bool = false
) async throws -> ChildRun {
    let spawned = try SpawnedChild(executable, arguments, in: folder, environment: environment, mergingErrors: mergingErrors)
    return await withCheckedContinuation { continuation in
        let thread = Thread {
            continuation.resume(returning: spawned.finish())
        }
        thread.start()
    }
}

private final class SpawnedChild: @unchecked Sendable {
    private let pid: pid_t
    private let readEnds: [Int32]

    init(_ executable: String, _ arguments: [String], in folder: URL?, environment: [String: String]?, mergingErrors: Bool) throws {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if !mergingErrors {
            guard pipe(&errPipe) == 0 else {
                let code = errno
                outPipe.forEach { close($0) }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        defer {
            close(outPipe[1])
            if !mergingErrors {
                close(errPipe[1])
            }
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, mergingErrors ? outPipe[1] : errPipe[1], 2)
        if let folder {
            posix_spawn_file_actions_addchdir_np(&actions, folder.path)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?]? = environment.map { $0.map { strdup("\($0.key)=\($0.value)") } + [nil] }
        defer { envp?.forEach { free($0) } }
        var pid: pid_t = 0
        let result = envp.map { posix_spawn(&pid, executable, &actions, &attributes, argv, $0) }
            ?? posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        guard result == 0 else {
            close(outPipe[0])
            if !mergingErrors {
                close(errPipe[0])
            }
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        self.pid = pid
        readEnds = mergingErrors ? [outPipe[0]] : [outPipe[0], errPipe[0]]
    }

    func finish() -> ChildRun {
        var outputs = readEnds.map { _ in Data() }
        var open = readEnds
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while open.contains(where: { $0 >= 0 }) {
            var fds = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            guard poll(&fds, nfds_t(fds.count), -1) >= 0 || errno == EINTR else {
                break
            }
            for index in open.indices where open[index] >= 0 && fds[index].revents != 0 {
                let count = read(open[index], &buffer, buffer.count)
                if count > 0 {
                    outputs[index].append(contentsOf: buffer[0..<count])
                } else if count == 0 || errno != EINTR {
                    close(open[index])
                    open[index] = -1
                }
            }
        }
        open.filter { $0 >= 0 }.forEach { close($0) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        // As Process reports it: the exit code, or the signal that ended the child.
        let code = status & 0x7f == 0 ? (status >> 8) & 0xff : status & 0x7f
        return ChildRun(
            status: code,
            stdout: String(decoding: outputs[0], as: UTF8.self),
            stderr: outputs.count > 1 ? String(decoding: outputs[1], as: UTF8.self) : ""
        )
    }
}
