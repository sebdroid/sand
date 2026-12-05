import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import sand

/// A Tart host with one guest, for the SSH verification tests. It answers tart (clones, runs, addresses, the guest
/// agent's `exec`) and plays the guest's sshd: a pinned `ssh` or `scp` is refused unless its known-hosts file holds
/// the key the guest presents. Every call is recorded with its arguments, environment and standard input, and
/// `events` keeps one short name per call in order.
final class FakeGuest: ProcessRunning, @unchecked Sendable {
    struct Call: Sendable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let standardInput: StandardInput?

        var isExec: Bool {
            executable == "tart" && arguments.first == "exec"
        }
    }

    enum Agent: Sendable {
        case answers(afterPolls: Int)
        case silent
        case noExecCommand
    }

    enum HostKeyStep: Sendable {
        case works
        case noSudo
        case keygenFails
        case printsNothing
        case hangs
    }

    enum LoginKeyStep: Sendable {
        case works
        case noSudo
        case authorizedKeysFails
        // Both write the drop-in, and it applies at once, as on macOS where sshd starts for each connection: password
        // login stays off unless the script it was given takes the drop-in out again on every path to that exit code.
        case dropInFails
        case dropInIgnored
        case hangs
    }

    static let unreachableAgent = "Error: Failed to connect to the VM using its control socket: unavailable. Is the Tart Guest Agent running?"
    static let hostKeyFailure = "Host key verification failed.\r\n"

    let vm: String
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var names: [String] = []
    private var vms: [String: Bool] = [:]
    private var agentState: Agent = .answers(afterPolls: 0)
    private var agentPolls = 0
    private var hostKeyStepState: HostKeyStep = .works
    private var loginKeyStepState: LoginKeyStep = .works
    private var authorized: [String] = []
    private var passwordLoginOff = false
    private var keyFiles: [String] = []
    private var guestHostKey: String?
    private var impostor: String?
    private var impostorFrom = 1
    private var connections = 0
    private var addresses: [String] = ["10.0.0.2"]
    private var addressCalls = 0
    private var startHandlers: [(match: String, handler: @Sendable (OutputLines?) -> ProcessHandle)] = []
    private var execHandlers: [(match: String, handler: @Sendable () throws -> ProcessResult)] = []

    init(vm: String) {
        self.vm = vm
    }

    var agent: Agent {
        get { lock.withLock { agentState } }
        set { lock.withLock { agentState = newValue } }
    }

    var hostKeyStep: HostKeyStep {
        get { lock.withLock { hostKeyStepState } }
        set { lock.withLock { hostKeyStepState = newValue } }
    }

    var loginKeyStep: LoginKeyStep {
        get { lock.withLock { loginKeyStepState } }
        set { lock.withLock { loginKeyStepState = newValue } }
    }

    /// The public keys the login key step added to authorized_keys.
    var authorizedKeys: [String] {
        lock.withLock { authorized }
    }

    var passwordLoginIsOff: Bool {
        lock.withLock { passwordLoginOff }
    }

    /// The text of every private key file an `ssh` or `scp` call named, read while the call ran.
    var privateKeysSeen: [String] {
        lock.withLock { keyFiles }
    }

    /// The key line the guest's sshd presents now: the one its last host key step made.
    var hostKey: String? {
        lock.withLock { guestHostKey }
    }

    /// From the given SSH connection on, counted from 1, sshd presents another key, as a machine that took over the
    /// VM's address would.
    func presentImpostor(fromConnection number: Int = 1) {
        lock.withLock {
            impostor = Self.newKeyLine()
            impostorFrom = number
        }
    }

    /// `tart ip` answers these addresses in turn, the last one repeating.
    func answerAddresses(_ list: [String]) {
        lock.withLock { addresses = list }
    }

    func onStart(_ match: String, _ handler: @escaping @Sendable (OutputLines?) -> ProcessHandle) {
        lock.withLock { startHandlers.append((match, handler)) }
    }

    func onExec(_ match: String, _ handler: @escaping @Sendable () throws -> ProcessResult) {
        lock.withLock { execHandlers.append((match, handler)) }
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    var events: [String] {
        lock.withLock { names }
    }

    var sshCalls: [Call] {
        calls.filter { $0.executable == "ssh" || $0.executable == "scp" }
    }

    var execCalls: [Call] {
        calls.filter(\.isExec)
    }

    func isListed(_ name: String) -> Bool {
        lock.withLock { vms[name] != nil }
    }

    static func newKeyLine() -> String {
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        return "ssh-ed25519 " + SSHPublicKey.wireFormat(key).base64EncodedString()
    }

    // MARK: ProcessRunning

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: nil, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        let call = Call(executable: executable, arguments: arguments, environment: environment, standardInput: standardInput)
        lock.withLock { recorded.append(call) }
        switch executable {
        case "tart":
            return try await tart(call)
        case "ssh", "scp":
            return try sshd(call)
        default:
            record(executable)
            return succeeded()
        }
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        let call = Call(executable: executable, arguments: arguments, environment: environment, standardInput: nil)
        lock.withLock { recorded.append(call) }
        if executable == "tart" {
            let name = arguments.dropFirst().first ?? vm
            record("tart run")
            lock.withLock { vms[name] = true }
            return ProcessHandle(
                waitAsync: { [self] in
                    while lock.withLock({ vms[name] == true }) {
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    return succeeded()
                },
                terminate: {}
            )
        }
        let remote = arguments.last ?? ""
        record("ssh start \(Self.summary(remote))")
        if let refusal = refusal(call) {
            return ProcessHandle(waitAsync: { throw refusal }, terminate: {})
        }
        let handler = lock.withLock { startHandlers.first { remote.contains($0.match) }?.handler }
        return handler?(lines) ?? ProcessHandle(waitAsync: { succeeded() }, terminate: {})
    }

    // MARK: tart

    private func tart(_ call: Call) async throws -> ProcessResult {
        let arguments = call.arguments
        let subcommand = arguments.first ?? ""
        let name = subcommand == "clone" ? arguments.dropFirst(2).first : arguments.dropFirst().first
        switch subcommand {
        case "exec":
            return try await exec(call)
        case "list":
            let listed = lock.withLock { vms.sorted { $0.key < $1.key } }
            return succeeded("[" + listed.map { #"{"Name":"\#($0.key)","Running":\#($0.value)}"# }.joined(separator: ",") + "]")
        case "clone":
            record("tart clone")
            if let name {
                lock.withLock { vms[name] = false }
            }
            return succeeded()
        case "ip":
            record(arguments.contains("agent") ? "tart ip agent" : "tart ip")
            let address = lock.withLock { () -> String in
                let index = min(addressCalls, addresses.count - 1)
                addressCalls += 1
                return addresses[index]
            }
            return succeeded(address + "\n")
        case "stop":
            record("tart stop")
            if let name {
                lock.withLock {
                    if vms[name] != nil {
                        vms[name] = false
                    }
                }
            }
            return succeeded()
        case "delete":
            record("tart delete")
            if let name {
                lock.withLock { vms[name] = nil }
            }
            return succeeded()
        default:
            record("tart \(subcommand)")
            return succeeded()
        }
    }

    private func exec(_ call: Call) async throws -> ProcessResult {
        let command = Array(call.arguments.drop { $0 != (call.arguments.contains("-i") ? "-i" : "exec") }.dropFirst().dropFirst())
        if command == ["true"] {
            record("tart exec true")
            return try agentPoll()
        }
        let script = command.count >= 3 ? command[2] : ""
        if let handler = lock.withLock({ execHandlers.first { script.contains($0.match) }?.handler }) {
            record("tart exec other")
            return try handler()
        }
        if script == GuestScripts.hostKey {
            record("tart exec host key")
            return try await hostKeyScript()
        }
        if script == GuestScripts.loginKey {
            record("tart exec login key")
            return try await loginKeyScript(script, input: call.standardInput)
        }
        record("tart exec other")
        return succeeded()
    }

    private func agentPoll() throws -> ProcessResult {
        let state = lock.withLock { () -> (Agent, Int) in
            agentPolls += 1
            return (agentState, agentPolls)
        }
        switch state.0 {
        case .answers(let afterPolls) where state.1 > afterPolls:
            return succeeded()
        case .answers, .silent:
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: Self.unreachableAgent + "\n", command: ["tart"])
        case .noExecCommand:
            throw ProcessRunnerError.failed(exitCode: 64, stdout: "", stderr: "Error: Unexpected argument 'exec'\n", command: ["tart"])
        }
    }

    private func hostKeyScript() async throws -> ProcessResult {
        switch hostKeyStep {
        case .works:
            let line = Self.newKeyLine()
            lock.withLock { guestHostKey = line }
            return succeeded(line + "\n")
        case .noSudo:
            throw ProcessRunnerError.failed(exitCode: GuestScripts.noSudoExit, stdout: "", stderr: "sand: sudo -n is not available\n", command: ["tart"])
        case .keygenFails:
            throw ProcessRunnerError.failed(exitCode: GuestScripts.hostKeyExit, stdout: "", stderr: "ssh-keygen: failed\n", command: ["tart"])
        case .printsNothing:
            return succeeded("motd from the guest\n")
        case .hangs:
            try await Self.hang()
        }
    }

    // A guest that took the command and never answers: only cancelling the call ends it.
    private static func hang() async throws -> Never {
        while true {
            try await Task.sleep(for: .seconds(60))
        }
    }

    private func loginKeyScript(_ script: String, input: StandardInput?) async throws -> ProcessResult {
        let failure = { (code: Int32) in ProcessRunnerError.failed(exitCode: code, stdout: "", stderr: "", command: ["tart"]) }
        let step = loginKeyStep
        switch step {
        case .works, .dropInFails, .dropInIgnored:
            guard case .data(let data)? = input, let line = String(data: data, encoding: .utf8)?.split(separator: "\n").first,
                  line.hasPrefix("ssh-ed25519 ") else {
                throw failure(GuestScripts.authorizedKeysExit)
            }
            let exit: Int32? = step == .dropInFails ? GuestScripts.dropInExit : step == .dropInIgnored ? GuestScripts.dropInIgnoredExit : nil
            let undone = exit.map { script.contains("|| undo \($0)") && !script.contains("|| exit \($0)") } ?? false
            lock.withLock {
                authorized.append(String(line))
                passwordLoginOff = !undone
            }
            if let exit {
                throw failure(exit)
            }
            return succeeded()
        case .noSudo:
            throw failure(GuestScripts.noSudoExit)
        case .authorizedKeysFails:
            throw failure(GuestScripts.authorizedKeysExit)
        case .hangs:
            try await Self.hang()
        }
    }

    // MARK: sshd

    private func sshd(_ call: Call) throws -> ProcessResult {
        let remote = call.executable == "scp" ? "scp" : (call.arguments.last ?? "")
        record(call.executable == "scp" ? "scp" : "ssh \(Self.summary(remote))")
        if let refusal = refusal(call) {
            throw refusal
        }
        if remote.contains("uname -s") {
            return succeeded("Darwin\narm64\n")
        }
        if remote.contains("__SAND_HEALTHCHECK_EXIT_CODE__") {
            return succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n")
        }
        return succeeded()
    }

    /// What OpenSSH does with StrictHostKeyChecking=yes: the key the server presents must be in the known-hosts file
    /// under the alias, or the connection ends with exit 255 before anything is sent. Then the login: the key file's
    /// public half must be authorized, and a password is refused once password login is off.
    private func refusal(_ call: Call) -> ProcessRunnerError? {
        let options = Self.options(call.arguments)
        let presented = lock.withLock { () -> String? in
            connections += 1
            return connections >= impostorFrom ? impostor ?? guestHostKey : guestHostKey
        }
        let denied = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "admin@10.0.0.2: Permission denied (publickey).\r\n", command: [call.executable])
        if options["StrictHostKeyChecking"] == "yes" {
            guard let path = options["UserKnownHostsFile"], let alias = options["HostKeyAlias"], let presented,
                  let known = try? String(contentsOfFile: path, encoding: .utf8),
                  known.split(separator: "\n").contains(Substring("\(alias) \(presented)")) else {
                return .failed(exitCode: 255, stdout: "", stderr: Self.hostKeyFailure, command: [call.executable])
            }
        }
        if let keyFile = options["IdentityFile"] {
            guard let text = try? String(contentsOfFile: keyFile, encoding: .utf8) else {
                return denied
            }
            lock.withLock { keyFiles.append(text) }
            guard let line = Self.publicLine(ofPrivateKey: text), authorizedKeys.contains(line) else {
                return denied
            }
            return nil
        }
        return passwordLoginIsOff ? denied : nil
    }

    /// The public key an unencrypted openssh-key-v1 file carries in the clear before its private section.
    static func publicLine(ofPrivateKey text: String) -> String? {
        let body = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let data = Data(base64Encoded: body) else {
            return nil
        }
        var bytes = [UInt8](data)
        let magic = Array("openssh-key-v1".utf8) + [0]
        guard bytes.starts(with: magic) else {
            return nil
        }
        bytes.removeFirst(magic.count)
        func take(_ count: Int) -> [UInt8]? {
            guard bytes.count >= count else {
                return nil
            }
            defer { bytes.removeFirst(count) }
            return Array(bytes.prefix(count))
        }
        func string() -> [UInt8]? {
            guard let length = take(4) else {
                return nil
            }
            return take(length.reduce(0) { $0 << 8 | Int($1) })
        }
        guard string() != nil, string() != nil, string() != nil, take(4) != nil, let blob = string() else {
            return nil
        }
        return "ssh-ed25519 " + Data(blob).base64EncodedString()
    }

    static func options(_ arguments: [String]) -> [String: String] {
        var options: [String: String] = [:]
        for (index, argument) in arguments.enumerated() where argument == "-o" && index + 1 < arguments.count {
            let pair = arguments[index + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2, options[pair[0]] == nil {
                options[pair[0]] = pair[1]
            }
        }
        return options
    }

    private static func summary(_ remote: String) -> String {
        if remote.contains("__SAND_HEALTHCHECK_EXIT_CODE__") {
            return "health check"
        }
        let inner = remote.hasPrefix("/bin/bash -lc '") ? String(remote.dropFirst(15).dropLast()) : remote
        return inner.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? inner
    }

    private func record(_ name: String) {
        lock.withLock { names.append(name) }
    }
}

/// A log file in a temporary folder, read back line by line.
struct CapturedLog {
    let path: String
    let sink: LogFileSink

    init() throws {
        path = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: path)
    }

    func logger(_ label: String = "test") -> Logger {
        Logger(label: label, minimumLevel: .debug, sink: sink)
    }

    var lines: [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func lines(_ level: LogLevel) -> [String] {
        lines.filter { $0.contains(" [\(level.rawValue)] ") }
    }
}
