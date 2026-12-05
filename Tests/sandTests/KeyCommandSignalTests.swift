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

// The signal reaches a real process whose key command is still running: the sand binary, or an exit test's own.
@Suite(.removesTemporaryFolders)
struct KeyCommandSignalTests {
    private func sandExecutable() throws -> URL {
        let url = Bundle(for: TestBundleLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("sand")
        try #require(FileManager.default.isExecutableFile(atPath: url.path), "sand executable not found at \(url.path)")
        return url
    }

    private func readPid(_ url: URL) async throws -> pid_t {
        var pid: pid_t?
        try await waitUntil("the key command's pid", every: .milliseconds(10)) {
            pid = (try? String(contentsOf: url, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }
        return try #require(pid)
    }

    // Foundation starts the binary with default signal dispositions, as launchd and a login shell do. `first` is sent
    // before the signal that should stop sand.
    private func expectSignalStopsTheKeyCommand(_ arguments: [String], signal signalValue: Int32, first: Int32? = nil, extraPath: [String] = []) async throws {
        let directory = try TemporaryFolders.make("key-signal")
        let pidFile = directory.appendingPathComponent("sleep.pid")
        let config = directory.appendingPathComponent("sand.yml")
        let yaml = """
        runners:
          - name: mac-1
            vm:
              source:
                type: local
                name: golden
            provisioner:
              type: github
              config:
                appId: 1
                organization: acme
                runnerName: mac-1
                privateKeyCommand: ['/bin/sh', '-c', '/bin/sleep 600 & echo $! > "$1"; wait', 'sh', '\(pidFile.path)']
        """
        try yaml.write(to: config, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)

        let process = Process()
        process.executableURL = try sandExecutable()
        process.arguments = arguments + ["--config", config.path]
        process.environment = [
            "HOME": directory.path,
            "CFFIXED_USER_HOME": directory.path,
            "PATH": (extraPath + ["/usr/bin", "/bin"]).joined(separator: ":"),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        let sleepPid = try await readPid(pidFile)
        if let first {
            kill(process.processIdentifier, first)
        }
        kill(process.processIdentifier, signalValue)

        try await waitUntil("sand to exit", every: .milliseconds(10)) { !process.isRunning }
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + signalValue)
        let gone = try await eventually(every: .milliseconds(10)) { kill(sleepPid, 0) != 0 }
        #expect(gone, "the key command's sleep is still running")
        if !gone {
            kill(sleepPid, SIGKILL)
        }
    }

    // sand run checks that tart, ssh and scp exist before it loads the key, and loads the key before it calls any of them.
    private func fakeTools() throws -> String {
        let bin = try TemporaryFolders.make("key-signal-bin")
        for name in ["tart", "ssh", "scp"] {
            let url = bin.appendingPathComponent(name)
            try "#!/bin/sh\nexit 1\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return bin.path
    }

    @Test(arguments: [SIGINT, SIGTERM])
    func signalDuringStartStopsTheKeyCommand(signal signalValue: Int32) async throws {
        try await expectSignalStopsTheKeyCommand(["run"], signal: signalValue, extraPath: [try fakeTools()])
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
            let running = try startGuardedSleep(in: folder, groups: groups)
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
            let running = try startGuardedSleep(in: folder, groups: groups)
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

// With SIGTERM's default action, which an exit test's process may not inherit, the guards install as in sand doctor.
private func startGuardedSleep(in folder: String, groups: KeyCommandGroups) throws -> Task<[UInt8]?, Never> {
    signal(SIGTERM, SIG_DFL)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let fifo = folder + "/pid"
    guard mkfifo(fifo, 0o600) == 0 else {
        exit(40)
    }
    let command = PrivateKeyCommand(killGrace: 1, groups: groups)
    let running = Task { try? await command.run(program: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 600", "sh", fifo]) }
    guard FileHandle(forReadingAtPath: fifo).map({ !$0.readDataToEndOfFile().isEmpty }) == true else {
        exit(41)
    }
    return running
}

// Run from `beforeSignalExit`: once a command's caller has its result, the guard's exit never comes, so the caller's
// own exit decides the status.
private func waitForEither(_ returned: ReturnedFlag, orHeld count: Int, in groups: KeyCommandGroups) {
    let settled = DispatchSemaphore(value: 0)
    Task {
        _ = try? await eventually { returned.isSet || groups.heldForExit >= count }
        settled.signal()
    }
    settled.wait()
    while returned.isSet {
        pause()
    }
}
