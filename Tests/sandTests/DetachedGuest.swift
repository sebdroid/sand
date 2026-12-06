import Foundation
import Synchronization
@testable import sand

/// A builder guest that answers sand's detached steps as run.sh would: a start runs the step's answer in the
/// background and prints its pid, a poll says `running` until the answer returns and then `done <status>`, and the
/// reads give what it printed. Stopping or deleting the builder ends a step that runs, and its poll then says `lost`.
final class DetachedGuest: Sendable {
    struct Step: Sendable, Equatable {
        let id: String
        let text: String
    }

    typealias Answer = @Sendable (_ text: String) async throws -> ProcessResult

    private struct Ended: Sendable {
        var stdout = ""
        var stderr = ""
        var status: Int32?
    }

    private struct State: Sendable {
        var steps: [Step] = []
        var ended: [String: Ended] = [:]
        var running: [String: Task<Void, Never>] = [:]
        var startExit: Int32?
        var polls: [String: Int] = [:]
        var failingPolls = 0
    }

    static let pid: Int32 = 4242
    private let state = Mutex(State())

    init(host: FakeVMHost, answer: @escaping Answer) {
        host.onExecCommand("base64 -d > \"$d/$n.sh\"") { [self] remote, _ in
            let command = Self.command(remote)
            guard let id = Self.id(command), let text = Self.text(command) else {
                throw ProcessRunnerError.failed(exitCode: 30, stdout: "", stderr: "not a step", command: ["ssh"])
            }
            let exit = state.withLock { current -> Int32? in
                current.steps.append(Step(id: id, text: text))
                current.ended[id] = nil
                current.running[id] = Task { [self] in
                    var ended = Ended()
                    do {
                        let result = try await answer(text)
                        ended = Ended(stdout: result.stdout, stderr: result.stderr, status: result.exitCode)
                    } catch let ProcessRunnerError.failed(exitCode, stdout, stderr, _) {
                        ended = Ended(stdout: stdout, stderr: stderr, status: exitCode)
                    } catch {}
                    state.withLock {
                        if $0.running.removeValue(forKey: id) != nil {
                            $0.ended[id] = ended
                        }
                    }
                }
                return current.startExit
            }
            if let exit {
                throw ProcessRunnerError.failed(exitCode: exit, stdout: "\(Self.pid)\n", stderr: "", command: ["ssh"])
            }
            return succeeded("\(Self.pid)\n")
        }
        host.onExecCommand("kill -0") { [self] remote, _ in
            let id = Self.id(Self.command(remote)) ?? ""
            return try state.withLock { current in
                current.polls[id, default: 0] += 1
                if current.failingPolls > 0 {
                    current.failingPolls -= 1
                    throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "Connection reset", command: ["ssh"])
                }
                if let ended = current.ended[id] {
                    return succeeded(ended.status.map { "done \($0)\n" } ?? "lost\n")
                }
                return succeeded(current.running[id] == nil ? "lost\n" : "running\n")
            }
        }
        host.onExecCommand("tail -c 900000") { [self] remote, _ in
            let id = Self.id(Self.command(remote)) ?? ""
            return succeeded(state.withLock { $0.ended[id]?.stdout ?? "" })
        }
        host.onExecCommand("tail -c 65536") { [self] remote, _ in
            let id = Self.id(Self.command(remote)) ?? ""
            return succeeded(state.withLock { $0.ended[id]?.stderr ?? "" })
        }
        for subcommand in ["stop", "delete"] {
            host.onTart(subcommand) { [self] _ in
                endRunningSteps()
            }
        }
    }

    /// The steps in the order they started.
    var steps: [Step] {
        state.withLock { $0.steps }
    }

    var texts: [String] {
        steps.map(\.text)
    }

    func polls(_ id: String) -> Int {
        state.withLock { $0.polls[id, default: 0] }
    }

    /// The next polls fail as SSH fails when the builder does not answer.
    func failPolls(_ count: Int) {
        state.withLock { $0.failingPolls = count }
    }

    /// From now on a start exits with this code after it started the step, as one without a process group of its own.
    func startExits(_ code: Int32?) {
        state.withLock { $0.startExit = code }
    }

    /// The builder goes away: a step that runs never leaves its exit status.
    func endRunningSteps() {
        let tasks = state.withLock { current -> [Task<Void, Never>] in
            let tasks = Array(current.running.values)
            for id in current.running.keys {
                current.ended[id] = Ended()
            }
            current.running = [:]
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }

    /// The command sand sent, out of the quoting SSHClient puts around it.
    static func command(_ remote: String) -> String {
        let prefix = "/bin/bash -lc '"
        guard remote.hasPrefix(prefix), remote.hasSuffix("'") else {
            return remote
        }
        return String(remote.dropFirst(prefix.count).dropLast()).replacingOccurrences(of: "'\"'\"'", with: "'")
    }

    static func id(_ command: String) -> String? {
        guard let start = command.range(of: "n='"), let end = command[start.upperBound...].firstIndex(of: "'") else {
            return nil
        }
        return String(command[start.upperBound..<end])
    }

    static func text(_ command: String) -> String? {
        guard let line = command.split(separator: "\n").first(where: { $0.hasSuffix("base64 -d > \"$d/$n.sh\" && rm -f \"$d/$n.rc\" || exit 30") }),
              let start = line.range(of: "printf '%s' '"), let end = line[start.upperBound...].firstIndex(of: "'"),
              let data = Data(base64Encoded: String(line[start.upperBound..<end])) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
