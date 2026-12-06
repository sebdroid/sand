import Foundation
@testable import sand

/// A builder for the order of a suspend and a resume, on a clock the order's own pauses move: `tart run`, `tart
/// suspend`, `tart list`, `tart ip`, `tart exec` and SSH, each call noted by a short name in the order it came. By
/// default the builder answers at 10.0.0.9 with its check value, its clock 30 s behind the Mac, and every command
/// succeeds; a test changes what it needs.
final class SuspendGuest: ProcessRunning, @unchecked Sendable {
    typealias SSHAnswer = @Sendable (_ host: String, _ remote: String, _ input: String?) async throws -> ProcessResult

    static let vm = "sand-tool-cache-abc"
    static let check = "0123456789abcdef0123456789abcdef"
    static let epoch: Double = 1_800_000_000

    let base = ContinuousClock.now
    private let lock = NSLock()
    private var offset = Duration.zero
    private var calls: [String] = []
    private var inputs: [String] = []
    private var running = false
    private var suspended = false
    private var runEnd: (code: Int32, stderr: String)?
    private var answers: [(match: String, answer: SSHAnswer)] = []
    // Settings, made before the order runs.
    var lookup: @Sendable (_ elapsed: Duration, _ agent: Bool) -> String? = { _, _ in "10.0.0.9" }
    var exec: @Sendable ([String]) async throws -> ProcessResult = { _ in succeeded() }
    var startEndsWith: String?
    var suspendRefusal: String?
    var suspendSaves = true
    var saveFails: String?

    var elapsed: Duration {
        lock.withLock { offset }
    }

    var now: ContinuousClock.Instant {
        base + elapsed
    }

    var macClock: Double {
        Self.epoch + elapsed.seconds
    }

    func advance(_ duration: Duration) {
        lock.withLock { offset += duration }
    }

    var log: [String] {
        lock.withLock { calls }
    }

    /// The standard input of every SSH command started with one.
    var standardInputs: [String] {
        lock.withLock { inputs }
    }

    var isSuspended: Bool {
        lock.withLock { suspended }
    }

    func timing() -> ToolCacheSuspension.Timing {
        var timing = ToolCacheSuspension.Timing()
        timing.clock = { [self] in now }
        timing.sleep = { [self] duration in
            advance(duration)
            await Task.yield()
        }
        timing.macClock = { [self] in macClock }
        return timing
    }

    func setup(store: URL, tartHome: URL) -> ToolCacheSuspension.Setup {
        ToolCacheSuspension.Setup(
            store: ToolCacheSuspension.Store(path: store), host: ToolCacheSuspension.Host(processRunner: self, hostOSBuild: "25A1", sandVersion: "test", daemon: false, tartVersion: "2.42.0"),
            timing: timing(), tartHome: tartHome
        )
    }

    /// The first answer whose match the remote command holds answers it.
    func answer(_ match: String, _ answer: @escaping SSHAnswer) {
        lock.withLock { answers.insert((match, answer), at: 0) }
    }

    private func note(_ call: String) {
        lock.withLock { calls.append(call) }
    }

    // MARK: ProcessRunning

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        if executable == "tart" {
            return try await tart(arguments)
        }
        let host = arguments.dropLast().last.map { String($0.split(separator: "@").last ?? "") } ?? ""
        let remote = DetachedGuest.command(arguments.last ?? "")
        note("ssh \(host) \(Self.name(remote))")
        return try await ssh(host, remote, nil)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil, standardInput: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines, standardInput: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle {
        if executable == "tart" {
            return tartRun()
        }
        let host = arguments.dropLast().last.map { String($0.split(separator: "@").last ?? "") } ?? ""
        let remote = DetachedGuest.command(arguments.last ?? "")
        var text: String?
        if case .data(let data)? = standardInput {
            text = String(decoding: data, as: UTF8.self)
            lock.withLock { inputs.append(text ?? "") }
        }
        note("ssh \(host) \(Self.name(remote))")
        let input = text
        return ProcessHandle(waitAsync: { [self] in try await ssh(host, remote, input) }, terminate: {})
    }

    // A short name for each command of the order.
    static func name(_ remote: String) -> String {
        let names: [(String, String)] = [
            ("kill -STOP", "stop"), ("ps -A -o pgid", "confirm"), ("kill -CONT", "continue"), ("in/share-check", "check"),
            ("networkctl renew", "renew"), (".sand-tcb/renew.rc", "renewed"), ("umount", "remount"), ("sand-tool-cache-build/share-check", "share"),
        ]
        if remote.hasPrefix("/bin/zsh -s ") || remote.hasPrefix("/bin/sh -s ") {
            return "clock " + remote.split(separator: " ").dropFirst(2).joined(separator: " ")
        }
        return names.first { remote.contains($0.0) }?.1 ?? remote
    }

    private func ssh(_ host: String, _ remote: String, _ input: String?) async throws -> ProcessResult {
        if let answer = lock.withLock({ answers.first { remote.contains($0.match) }?.answer }) {
            return try await answer(host, remote, input)
        }
        switch Self.name(remote) {
        case "check":
            return succeeded("\(Self.check)\n\(Int(macClock) - 30)\n")
        case "share":
            return succeeded(Self.check + "\n")
        case "confirm":
            return succeeded("stopped 3\n")
        case "renewed":
            return succeeded("0\n")
        case let name where name.hasPrefix("clock"):
            return succeeded(String(format: "%.3f\n", macClock))
        default:
            return succeeded()
        }
    }

    private func tartRun() -> ProcessHandle {
        note("tart run")
        if let line = startEndsWith {
            return ProcessHandle(
                waitAsync: { throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: line, command: ["tart"]) }, terminate: {}, hasEnded: { true }
            )
        }
        lock.withLock {
            running = true
            suspended = false
            runEnd = nil
        }
        return ProcessHandle(
            waitAsync: { [self] in
                while lock.withLock({ running }) {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                if let end = lock.withLock({ runEnd }), end.code != 0 {
                    throw ProcessRunnerError.failed(exitCode: end.code, stdout: "", stderr: end.stderr, command: ["tart"])
                }
                return succeeded()
            },
            terminate: {},
            hasEnded: { [self] in lock.withLock { !running } }
        )
    }

    private func tart(_ arguments: [String]) async throws -> ProcessResult {
        let subcommand = arguments.first ?? ""
        switch subcommand {
        case "ip":
            let agent = arguments.contains("agent")
            note(agent ? "ip agent" : "ip default")
            guard let address = lookup(elapsed, agent) else {
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "no IP address found", command: ["tart"])
            }
            return succeeded(address + "\n")
        case "exec":
            note("exec " + arguments.dropFirst().joined(separator: " "))
            return try await exec(arguments)
        case "suspend":
            note("tart suspend")
            if let refusal = suspendRefusal {
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: refusal, command: ["tart"])
            }
            lock.withLock {
                guard suspendSaves else {
                    return
                }
                running = false
                if let saveFails {
                    runEnd = (1, saveFails)
                } else {
                    suspended = true
                    runEnd = (0, "")
                }
            }
            return succeeded()
        case "list":
            note("tart list")
            let (isRunning, isSuspended) = lock.withLock { (running, suspended) }
            let state = isRunning ? "running" : isSuspended ? "suspended" : "stopped"
            return succeeded(#"[{"Name":"\#(Self.vm)","Running":\#(isRunning),"State":"\#(state)"}]"#)
        default:
            note("tart " + subcommand)
            return succeeded()
        }
    }
}
