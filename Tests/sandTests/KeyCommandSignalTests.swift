import Darwin
import Foundation
import Synchronization
import Testing
@testable import sand

private final class TestBundleLocator {}

private final class ReturnedFlag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool {
        state.withLock { $0 }
    }

    func set() {
        state.withLock { $0 = true }
    }
}

private let stoppingSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

private func sandExecutable() throws -> URL {
    let url = Bundle(for: TestBundleLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("sand")
    try #require(FileManager.default.isExecutableFile(atPath: url.path), "sand executable not found at \(url.path)")
    return url
}

// The signal reaches a real process whose key command is still running: the sand binary, or an exit test's own.
@Suite(.removesTemporaryFolders)
struct KeyCommandSignalTests {
    private func readPid(_ url: URL) async throws -> pid_t {
        var pid: pid_t?
        try await waitUntil("the key command's pid", every: .milliseconds(10)) {
            pid = (try? String(contentsOf: url, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }
        return try #require(pid)
    }

    // Foundation starts the binary with default signal dispositions, as launchd and a login shell do. `first` is sent
    // before the signal that should stop sand; with `firstLogs`, sand and the key command must both go on after it,
    // until that line is in the log. `logs` is a line the log must hold once sand has exited. With `terminal`, sand's
    // standard input is a terminal, and the drain's request must be there after the first signal and gone at the end.
    private func expectSignalStopsTheKeyCommand(
        _ arguments: [String],
        signal signalValue: Int32,
        first: Int32? = nil,
        firstLogs: String? = nil,
        logs: String? = nil,
        terminal: Bool = false,
        extraPath: [String] = []
    ) async throws {
        // sand ends a key command after a minute. A test process held up that long finds the key command gone, and soon
        // sand too, before it has sent its signals, which says nothing about signals, so that run is made again.
        for _ in 1...3 {
            if try await signalStopsTheKeyCommand(arguments, signal: signalValue, first: first, firstLogs: firstLogs, logs: logs, terminal: terminal, extraPath: extraPath) {
                return
            }
        }
        Issue.record("three runs reached sand's time limit on the key command: the test process was held up each time, or the signal did not stop sand")
    }

    /// False when the run reached sand's own time limit on the key command, and nothing was checked.
    private func signalStopsTheKeyCommand(
        _ arguments: [String],
        signal signalValue: Int32,
        first: Int32?,
        firstLogs: String?,
        logs: String?,
        terminal: Bool,
        extraPath: [String]
    ) async throws -> Bool {
        let directory = try TemporaryFolders.make("key-signal")
        let pidFile = directory.appendingPathComponent("sleep.pid")
        let log = directory.appendingPathComponent("sand.log")
        let config = directory.appendingPathComponent("sand.yml")
        let yaml = ConfigYAML.githubWarm(key: "privateKeyCommand: \(ConfigYAML.list(["/bin/sh", "-c", "/bin/sleep 600 & echo $! > \"$1\"; wait", "sh", pidFile.path]))")
        try yaml.writeUnsynced(to: config, atomically: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)

        let process = Process()
        process.executableURL = try sandExecutable()
        process.arguments = arguments + ["--config", config.path, "--log-file", log.path]
        process.environment = [
            "HOME": directory.path,
            "CFFIXED_USER_HOME": directory.path,
            "PATH": (extraPath + ["/usr/bin", "/bin"]).joined(separator: ":"),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pty = terminal ? try PseudoTerminal() : nil
        if let pty {
            process.standardInput = pty.secondary
        }
        let started = ContinuousClock.now
        try process.run()
        var leftover: pid_t?
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            if let leftover {
                kill(leftover, SIGKILL)
            }
        }
        // sand ends the key command at its limit and exits a moment later, so the limit is read from the clock: the
        // key command can be gone while sand still runs.
        func reachedTheKeyCommandsLimit() -> Bool {
            ContinuousClock.now - started >= .seconds(PrivateKeyCommand.defaultTimeLimit)
        }
        let request = StopRequest(directory: directory.appendingPathComponent(".local/state/sand"))
        let sleepPid = try await readPid(pidFile)
        leftover = sleepPid
        func logged(_ line: String) -> Bool {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains(line)
        }
        if let first {
            kill(process.processIdentifier, first)
        }
        if let firstLogs {
            try await waitUntil("the line after the first signal", every: .milliseconds(10)) { logged(firstLogs) || !process.isRunning }
            let holdsTheLine = logged(firstLogs), running = process.isRunning, keyCommandRuns = kill(sleepPid, 0) == 0
            let requested = request.exists
            if reachedTheKeyCommandsLimit() {
                return false
            }
            #expect(holdsTheLine, "the log does not hold: \(firstLogs)")
            #expect(running)
            #expect(keyCommandRuns, "the first signal stopped the key command")
            if terminal {
                #expect(requested)
            }
        }
        kill(process.processIdentifier, signalValue)

        try await waitUntil("sand to exit", every: .milliseconds(10)) { !process.isRunning }
        if reachedTheKeyCommandsLimit() {
            return false
        }
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + signalValue)
        if let logs {
            #expect(logged(logs), "the log does not hold: \(logs)")
        }
        if terminal {
            #expect(!request.exists, "the request outlived a sand started from a terminal")
        }
        withExtendedLifetime(pty) {}
        let gone = try await eventually(every: .milliseconds(10)) { kill(sleepPid, 0) != 0 }
        #expect(gone, "the key command's sleep is still running")
        if gone {
            leftover = nil
        }
        return true
    }

    // sand run checks that tart, ssh and scp exist before it loads the key, and loads the key before it calls any of them.
    private func fakeTools() throws -> String {
        let bin = try TemporaryFolders.make("key-signal-bin")
        for name in ["tart", "ssh", "scp"] {
            let url = bin.appendingPathComponent(name)
            try "#!/bin/sh\nexit 1\n".writeUnsynced(to: url, atomically: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return bin.path
    }

    @Test func aSIGTERMDuringStartStopsTheKeyCommand() async throws {
        try await expectSignalStopsTheKeyCommand(["run"], signal: SIGTERM, extraPath: [try fakeTools()])
    }

    // The first SIGINT drains: sand goes on loading its key, and no runner will start. The second stops now.
    @Test func aSIGINTDuringStartDrainsAndASecondStopsTheKeyCommand() async throws {
        try await expectSignalStopsTheKeyCommand(
            ["run"],
            signal: SIGINT,
            first: SIGINT,
            firstLogs: "drain to stop: started by SIGINT while no runner serves; no runner starts; a second Ctrl-C stops now",
            extraPath: [try fakeTools()]
        )
    }

    // From a terminal, a second Ctrl-C ends the run before its drain does, and the request goes with it.
    @Test func aSecondSIGINTFromATerminalTakesTheRequestAway() async throws {
        try await expectSignalStopsTheKeyCommand(
            ["run"],
            signal: SIGINT,
            first: SIGINT,
            firstLogs: "drain to stop: started by SIGINT while no runner serves; no runner starts; a second Ctrl-C stops now",
            terminal: true,
            extraPath: [try fakeTools()]
        )
    }

    // SIGQUIT leaves VMs as a kill does, but sand still stops the key command it started, which no signal reaches.
    @Test func aSIGQUITDuringStartExitsAtOnceAndStopsTheKeyCommand() async throws {
        try await expectSignalStopsTheKeyCommand(
            ["run"],
            signal: SIGQUIT,
            logs: "sand.shutdown received signal 3, exiting at once without cleanup; no VM is running",
            extraPath: [try fakeTools()]
        )
    }

    // sand run keeps a SIGHUP for the reload, so it neither exits nor stops the key command, and a SIGTERM after it
    // still stops both.
    @Test func hangupDuringStartIsKeptForTheReload() async throws {
        try await expectSignalStopsTheKeyCommand(["run"], signal: SIGTERM, first: SIGHUP, extraPath: [try fakeTools()])
    }

    // Without tart on PATH, sand doctor skips the tart check and goes on to load the key.
    @Test(arguments: stoppingSignals)
    func signalDuringDoctorStopsTheKeyCommand(signal signalValue: Int32) async throws {
        try await expectSignalStopsTheKeyCommand(["doctor"], signal: signalValue)
    }

    // The guard's exit waits until the stopped command's thread has either returned or been held, which forces the
    // order that let sand doctor exit with 1: a caller that gets the command's failure exits before the guard does.
    @Test func theCommandAGuardStoppedNeverOvertakesItsExit() async {
        let folder = TemporaryFolders.path("key-signal-order").path
        await #expect(processExitsWith: .exitCode(128 + SIGTERM)) { [folder = folder as String] in
            let returned = ReturnedFlag()
            let groups = KeyCommandGroups { groups in
                waitForEither(returned, orHeld: 1, in: groups)
            }
            let running = try await startGuardedSleep(in: folder, groups: groups)
            kill(getpid(), SIGTERM)
            _ = await running.value
            returned.set()
            exit(1)
        }
    }

    // A command started on another thread once a guard has begun its exit, as a reload after a 401 in sand destroy
    // can be, waits for that exit instead of handing its refusal to a caller that reports it and exits with 1.
    @Test func aCommandStartedDuringAGuardsExitWaitsForIt() async {
        let folder = TemporaryFolders.path("key-signal-late-start").path
        await #expect(processExitsWith: .exitCode(128 + SIGTERM)) { [folder = folder as String] in
            let returned = ReturnedFlag()
            let groups = KeyCommandGroups { groups in
                Task {
                    _ = try? await PrivateKeyCommand(groups: groups).run(program: "/usr/bin/true", arguments: [])
                    returned.set()
                    exit(1)
                }
                waitForEither(returned, orHeld: 2, in: groups)
            }
            let running = try await startGuardedSleep(in: folder, groups: groups)
            kill(getpid(), SIGTERM)
            _ = await running.value
            exit(2)
        }
    }

    // A command that finished by itself may have let its caller go on to exit(), so a guard's signal that finds
    // nothing running ends sand by the signal's default action instead of a second exit(). A command started before
    // the signal lands waits for it instead of ignoring it.
    @Test func aGuardsSignalAfterTheLastCommandGetsTheDefaultAction() async {
        await #expect(processExitsWith: .signal(SIGTERM)) {
            signal(SIGTERM, SIG_DFL)
            let groups = KeyCommandGroups()
            guard (try? await PrivateKeyCommand(groups: groups).run(program: "/usr/bin/printf", arguments: ["x"])) == Array("x".utf8) else {
                exit(50)
            }
            groups.exitOnSignal(SIGTERM)
            _ = try? await PrivateKeyCommand(groups: groups).run(program: "/usr/bin/printf", arguments: ["x"])
            exit(51)
        }
    }

    // Ignored again by the time a late guard runs, as after a process replacement in sand run that failed, the signal
    // belongs to sand's own handler, so the guard exits as it always did instead of raising it into that handler.
    @Test func aGuardsLateSignalThatSandHandlesItselfStillExits() async {
        await #expect(processExitsWith: .exitCode(128 + SIGTERM)) {
            signal(SIGTERM, SIG_DFL)
            let groups = KeyCommandGroups()
            guard (try? await PrivateKeyCommand(groups: groups).run(program: "/usr/bin/printf", arguments: ["x"])) == Array("x".utf8) else {
                exit(50)
            }
            signal(SIGTERM, SIG_IGN)
            groups.exitOnSignal(SIGTERM)
            exit(51)
        }
    }
}

// A pseudo terminal whose secondary side stands in for the terminal a person starts sand from.
private final class PseudoTerminal {
    let primary: Int32
    let secondary: FileHandle

    init() throws {
        primary = posix_openpt(O_RDWR | O_NOCTTY)
        guard primary >= 0, grantpt(primary) == 0, unlockpt(primary) == 0, let name = ptsname(primary) else {
            throw POSIXError(.ENOTTY)
        }
        let fd = open(name, O_RDWR | O_NOCTTY)
        guard fd >= 0 else {
            close(primary)
            throw POSIXError(.ENOTTY)
        }
        secondary = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    deinit {
        close(primary)
    }
}

// A pull runs in its own process group, as every process Foundation starts does, so a terminal's Ctrl-C does not reach
// it, and sand has to stop it.
@Suite(.removesTemporaryFolders)
struct PrepareProcessTests {
    private func fakeTart(in directory: URL, pidFile: URL) throws -> URL {
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tart = bin.appendingPathComponent("tart")
        try """
            #!/bin/sh
            [ "$1" = pull ] || exit 0
            echo $$ > '\(pidFile.path)'
            exec /bin/sleep 600
            """.writeUnsynced(to: tart, atomically: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tart.path)
        return bin
    }

    private func config(in directory: URL, source: String) throws -> URL {
        let config = directory.appendingPathComponent("sand.yml")
        try ConfigYAML.script(vm: "{ source: \(source) }").writeUnsynced(to: config, atomically: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        return config
    }

    private func sand(_ arguments: [String], home: URL, bin: URL) throws -> Process {
        let process = Process()
        process.executableURL = try sandExecutable()
        process.arguments = arguments
        process.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    @Test(arguments: [["prepare"], ["run", "--dry-run"]])
    func aSIGINTDuringAPullStopsThePullAndExits130(_ command: [String]) async throws {
        let directory = try TemporaryFolders.make("prepare-signal")
        let pidFile = directory.appendingPathComponent("pull.pid")
        let bin = try fakeTart(in: directory, pidFile: pidFile)
        let config = try config(in: directory, source: #"{ type: oci, image: "ghcr.io/acme/macos:1" }"#)

        let process = try sand(command + ["--config", config.path], home: directory, bin: bin)
        var leftover: pid_t?
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            if let leftover {
                kill(leftover, SIGKILL)
            }
        }
        var pullPid: pid_t?
        try await waitUntil("the pull's pid", every: .milliseconds(10)) {
            pullPid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pullPid != nil
        }
        let pull = try #require(pullPid)
        leftover = pull
        kill(process.processIdentifier, SIGINT)

        try await waitUntil("sand to exit", every: .milliseconds(10)) { !process.isRunning }
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + SIGINT)
        let gone = try await eventually(every: .milliseconds(10)) { kill(pull, 0) != 0 }
        #expect(gone, "the pull is still running")
        if gone {
            leftover = nil
        }
    }

    // Scripts written for the upstream project call sand run --dry-run, which still works and says what replaced it.
    @Test(arguments: [(["prepare", "--no-tool-caches"], false), (["run", "--dry-run"], true)])
    func theDryRunIsPrepareAndSaysSo(_ command: [String], noticed: Bool) async throws {
        let directory = try TemporaryFolders.make("prepare-alias")
        let bin = try fakeTart(in: directory, pidFile: directory.appendingPathComponent("pull.pid"))
        let config = try config(in: directory, source: "{ type: local, name: golden }")
        let log = directory.appendingPathComponent("sand.log")

        let process = try sand(command + ["--config", config.path, "--log-file", log.path], home: directory, bin: bin)
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        try await waitUntil("sand to exit", every: .milliseconds(10)) { !process.isRunning }

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(process.terminationReason == .exit && process.terminationStatus == 0)
        #expect(lines.filter { $0.contains(Prepare.dryRunNotice) }.count == (noticed ? 1 : 0), "\(lines)")
        #expect(lines.contains { $0.contains("=== sand prepare start ===") })
        #expect(lines.contains { $0.contains("prepare: local source golden for box; skipping registry pull") })
        #expect(lines.contains { $0.contains("prepare complete") })
        #expect(!lines.contains { $0.contains("dry-run:") || $0.contains("sand run start") })
    }
}

// With SIGTERM's default action, which an exit test's process may not inherit, the guards install as in sand doctor.
private func startGuardedSleep(in folder: String, groups: KeyCommandGroups) async throws -> Task<[UInt8]?, Never> {
    signal(SIGTERM, SIG_DFL)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let fifo = folder + "/pid"
    guard mkfifo(fifo, 0o600) == 0 else {
        exit(40)
    }
    let command = PrivateKeyCommand(killGrace: 1, groups: groups)
    let running = Task { try? await command.run(program: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 600", "sh", fifo]) }
    guard await readFIFO(fifo)?.isEmpty == false else {
        exit(41)
    }
    return running
}

// Run from `beforeSignalExit`, on the guard's Dispatch thread, so it polls there instead of waiting for a task that
// needs one of the few shared threads. Once a command's caller has its result, the guard's exit never comes, so the
// caller's own exit decides the status.
private func waitForEither(_ returned: ReturnedFlag, orHeld count: Int, in groups: KeyCommandGroups) {
    let deadline = ContinuousClock.now + .seconds(30)
    while !returned.isSet, groups.heldForExit < count, ContinuousClock.now < deadline {
        usleep(2_000)
    }
    // A limit that ran out must not pass for the order the test checks.
    guard returned.isSet || groups.heldForExit >= count else {
        exit(43)
    }
    while returned.isSet {
        pause()
    }
}
