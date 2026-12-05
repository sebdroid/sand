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

    /// How a cut script's `tart exec` ends: it never returns until sand stops it, it returns at once with a code that
    /// is none of the script's own, or it exits 0 with what the script printed so far, as Tart does when the agent's
    /// stream ends without the guest's exit status.
    enum CutEnd: Sendable, Equatable {
        case hangs
        case endsWithoutResult
        case exitsZero
    }

    enum HostKeyStep: Sendable, Equatable {
        case works
        case noSudo
        case keygenFails
        case printsNothing
        // The Linux restart fails and leaves sshd stopped.
        case restartFails
        // The first `steps` steps of the script it was given take effect (see `steps(of:)`), then the call ends.
        case cut(steps: Int, CutEnd)
    }

    enum LoginKeyStep: Sendable, Equatable {
        case works
        case noSudo
        case authorizedKeysFails
        // The last step that would undo with the drop-in's exit code fails: the restart.
        case dropInFails
        // sshd -T shows password login still on once the drop-in is in place.
        case dropInIgnored
        // As dropInIgnored, and the undo cannot take the drop-in out again.
        case undoFails
        // The image turns public key login off: sshd -T shows it, and sshd refuses every key.
        case keyLoginOff
        case cut(steps: Int, CutEnd)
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
    private var guestHostKey: String? = FakeGuest.newKeyLine()
    private var sshdStopped = false
    private var stagedHostKey: String?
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

    /// The key line the guest's sshd presents now: the image's until a host key step replaces it, and nil once the
    /// guest has no ed25519 host key at all.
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
            return try await hostKeyScript(script)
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

    private func hostKeyScript(_ script: String) async throws -> ProcessResult {
        switch hostKeyStep {
        case .works, .restartFails:
            return succeeded(try run(script, loginKey: nil))
        case .cut(let count, let end):
            return try await Self.end(end, output: try run(script, loginKey: nil, steps: count))
        case .noSudo:
            throw ProcessRunnerError.failed(exitCode: GuestScripts.noSudoExit, stdout: "", stderr: "sand: sudo -n is not available\n", command: ["tart"])
        case .keygenFails:
            throw ProcessRunnerError.failed(exitCode: GuestScripts.hostKeyExit, stdout: "", stderr: "ssh-keygen: failed\n", command: ["tart"])
        case .printsNothing:
            return succeeded("motd from the guest\n")
        }
    }

    private static func end(_ end: CutEnd, output: String) async throws -> ProcessResult {
        switch end {
        case .hangs:
            // A guest that took the command and never answers: only cancelling the call ends it.
            while true {
                try await Task.sleep(for: .seconds(60))
            }
        case .endsWithoutResult:
            throw ProcessRunnerError.failed(exitCode: 1, stdout: output, stderr: "Error: the guest agent closed the connection\n", command: ["tart"])
        case .exitsZero:
            return succeeded(output)
        }
    }

    private func loginKeyScript(_ script: String, input: StandardInput?) async throws -> ProcessResult {
        let step = loginKeyStep
        switch step {
        case .noSudo:
            throw Self.exit(GuestScripts.noSudoExit)
        case .authorizedKeysFails:
            throw Self.exit(GuestScripts.authorizedKeysExit)
        default:
            break
        }
        guard case .data(let data)? = input, let line = String(data: data, encoding: .utf8)?.split(separator: "\n").first,
              line.hasPrefix("ssh-ed25519 ") else {
            throw Self.exit(GuestScripts.authorizedKeysExit)
        }
        if case .cut(let count, let end) = step {
            return try await Self.end(end, output: try run(script, loginKey: String(line), steps: count))
        }
        return succeeded(try run(script, loginKey: String(line)))
    }

    private static func exit(_ code: Int32) -> ProcessRunnerError {
        .failed(exitCode: code, stdout: "", stderr: "", command: ["tart"])
    }

    /// Runs the first `steps` steps of a guest script against this guest, or all of them, and returns what they
    /// printed. A step that the guest's fault makes fail ends the script with the code after its `|| exit` or
    /// `|| undo`, as the shell would, and an undo takes the drop-in out again unless the fault stops it.
    func run(_ script: String, loginKey: String?, steps count: Int? = nil) throws -> String {
        let steps = Self.steps(of: script)
        var output = ""
        for (index, step) in steps.prefix(count ?? steps.count).enumerated() {
            if fails(step, at: index, of: steps), let orElse = Self.orElse(step) {
                if orElse.call == "undo" {
                    try undo(script)
                }
                throw Self.exit(orElse.code)
            }
            output += apply(step, loginKey: loginKey)
        }
        return output
    }

    private func fails(_ step: String, at index: Int, of steps: [String]) -> Bool {
        switch (hostKeyStep, loginKeyStep) {
        case (.restartFails, _):
            return index > 0 && steps[index - 1].contains("systemctl restart") && !step.contains("systemctl restart")
        case (_, .keyLoginOff):
            return step.contains("pubkeyauthentication yes")
        case (_, .dropInIgnored), (_, .undoFails):
            return step.contains("passwordauthentication no")
        case (_, .dropInFails):
            let marker = "|| undo \(GuestScripts.dropInExit)"
            return step.hasSuffix(marker) && steps.lastIndex { $0.hasSuffix(marker) } == index
        default:
            return false
        }
    }

    /// What a step runs when it fails: `exit` or `undo`, and the code it passes.
    private static func orElse(_ step: String) -> (call: String, code: Int32)? {
        guard let range = step.range(of: "|| ", options: .backwards) else {
            return nil
        }
        let words = step[range.upperBound...].split(separator: " ")
        guard words.count == 2, let code = Int32(words[1]) else {
            return nil
        }
        return (call: String(words[0]), code: code)
    }

    private func undo(_ script: String) throws {
        guard loginKeyStep == .undoFails else {
            lock.withLock { passwordLoginOff = false }
            return
        }
        let body = script.components(separatedBy: "undo() {").dropFirst().first?.components(separatedBy: "\n}").first ?? ""
        if let code = body.split(separator: "\n").compactMap({ Self.orElse(String($0)) }).first(where: { $0.call == "exit" })?.code {
            throw Self.exit(code)
        }
    }

    /// The commands of a guest script in the order the shell runs them on the path where every one succeeds: its
    /// lines, each split where a `;` ends a command. A cut can fall after any of them.
    static func steps(of script: String) -> [String] {
        script.split(separator: "\n").flatMap { $0.split(separator: ";") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// What one step does to the guest, read from its text so a script in another order leaves another guest, and what
    /// it prints. sshd reads its files for each connection, as on macOS: a key or a drop-in applies the moment it is in
    /// place. A step that deletes the image's ed25519 key, by name or by a pattern it does not exclude it from, leaves
    /// sshd no host key.
    private func apply(_ step: String, loginKey: String?) -> String {
        lock.withLock {
            if step.contains("ssh-keygen") {
                stagedHostKey = Self.newKeyLine()
            }
            let deletes = step.hasPrefix("rm ") || step.contains(" rm ") || step.contains("-delete")
            let namesEd25519 = step.contains("ssh_host_*") || step.contains("ssh_host_ed25519_key")
            if deletes, namesEd25519, !step.contains("! -name ssh_host_ed25519_key ") {
                guestHostKey = nil
            }
            if step.contains("mv"), step.contains("/etc/ssh/sand_host_key /etc/ssh/ssh_host_ed25519_key"), let stagedHostKey {
                guestHostKey = stagedHostKey
            }
            if step.contains("systemctl restart"), hostKeyStepState == .restartFails {
                sshdStopped = true
            }
            if step.contains(#">> "$HOME/.ssh/authorized_keys""#), let loginKey {
                authorized.append(loginKey)
            }
            if step.contains(GuestScripts.dropIn), !step.contains("rm -f") {
                passwordLoginOff = true
            }
            if step == "cat /etc/ssh/ssh_host_ed25519_key.pub" {
                return (guestHostKey ?? "") + "\n"
            }
            if step.hasPrefix("echo \""), !step.contains(">&2") {
                return String(step.dropFirst(6).dropLast()) + "\n"
            }
            return ""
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
    /// under the alias, or the connection ends with exit 255 before anything is sent; an sshd with no host key at all
    /// closes every connection. Then the login: the key file's
    /// public half must be authorized, and a password is refused once password login is off.
    private func refusal(_ call: Call) -> ProcessRunnerError? {
        let options = Self.options(call.arguments)
        let presented = lock.withLock { () -> String? in
            connections += 1
            return connections >= impostorFrom ? impostor ?? guestHostKey : guestHostKey
        }
        let denied = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "admin@10.0.0.2: Permission denied (publickey).\r\n", command: [call.executable])
        guard presented != nil, !lock.withLock({ sshdStopped }) else {
            return .failed(exitCode: 255, stdout: "", stderr: "Connection closed by 10.0.0.2 port 22\r\n", command: [call.executable])
        }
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
            guard loginKeyStep != .keyLoginOff, let line = Self.publicLine(ofPrivateKey: text), authorizedKeys.contains(line) else {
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
