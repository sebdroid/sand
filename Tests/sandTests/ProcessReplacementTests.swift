import Darwin
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders) struct LaunchPathTests {
    @Test func anAbsoluteArgv0IsKept() {
        #expect(LaunchPath.resolve(argv0: "/usr/local/bin/sand", currentDirectory: "/tmp", path: "/bin") == "/usr/local/bin/sand")
    }

    @Test func aRelativeArgv0WithASlashIsMadeAbsoluteAgainstTheStartDirectory() {
        #expect(LaunchPath.resolve(argv0: "./.build/debug/sand", currentDirectory: "/work/sand", path: "/bin") == "/work/sand/.build/debug/sand")
        #expect(LaunchPath.resolve(argv0: "bin/../sand", currentDirectory: "/opt", path: nil) == "/opt/sand")
    }

    @Test func aBareNameIsLookedUpOnPathAndASymlinkIsNotResolved() throws {
        let root = TemporaryFolders.path("launch")
        let versions = root.appendingPathComponent("libexec/v1")
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let program = versions.appendingPathComponent("sand")
        #expect(FileManager.default.createFile(atPath: program.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
        let link = bin.appendingPathComponent("sand")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: program.path)

        let empty = root.appendingPathComponent("empty").path
        #expect(LaunchPath.resolve(argv0: "sand", currentDirectory: "/", path: "\(empty):\(bin.path)") == link.path)
        #expect(LaunchPath.resolve(argv0: "sand", currentDirectory: "/", path: empty) == nil)
        #expect(LaunchPath.target(of: link.path) == program.path)
        #expect(LaunchPath.target(of: program.path) == program.path)
    }
}

@Suite(.removesTemporaryFolders) struct ReloadCarryTests {
    private func directory() -> URL {
        TemporaryFolders.path("carry").appendingPathComponent("state/sand")
    }

    @Test func theCarriedContentIsWrittenForTheUserOnlyAndReadBackAsTheConfig() throws {
        let snapshot = ConfigSnapshot(path: "/Users/runner/sand.yml", data: Data("runners: []\n".utf8))
        let url = try ReloadCarry.write(snapshot, directory: directory())
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let carry = ReloadCarry(file: url.path, sha256: snapshot.sha256, runs: ["slot": 1])
        #expect(carry.snapshot(path: "/Users/runner/sand.yml") == snapshot)

        try Data("runners: [] # other\n".utf8).write(to: url)
        #expect(carry.snapshot(path: "/Users/runner/sand.yml") == nil)
        carry.remove()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func theVariableIsReadAndUnsetOnce() {
        let carry = ReloadCarry(file: "/x/reload-carry.yml", sha256: "abc", runs: ["slot": 2, "runner2": 0])
        var environment = [ReloadCarry.variable: carry.encoded()]
        let taken = ReloadCarry.take(get: { environment[$0] }, unset: { environment[$0] = nil })
        #expect(taken == carry)
        #expect(environment.isEmpty)
        #expect(ReloadCarry.take(get: { environment[$0] }, unset: { environment[$0] = nil }) == nil)
    }

    // A runner type's count travels beside the entries' labels. A sand that knows no such key looks up only its labels,
    // so the extra key is passed over, and a type that is renamed starts counting again.
    @Test func aRunnerTypesCountIsCarriedUnderItsOwnKey() {
        let carry = ReloadCarry(file: "/x/reload-carry.yml", sha256: "abc", runs: [RunBudget.key(runnerType: "agent"): 3, "slot": 1])
        var environment = [ReloadCarry.variable: carry.encoded()]
        #expect(carry.encoded().contains(#""runnerType agent":3"#))
        let taken = ReloadCarry.take(get: { environment[$0] }, unset: { environment[$0] = nil })
        #expect(taken?.runs["runnerType agent"] == 3)
        #expect(taken?.runs["slot"] == 1 && taken?.runs["runnerType other"] == nil)
    }

    @Test func aVariableThatDoesNotDecodeIsStillUnset() {
        var environment = [ReloadCarry.variable: "not json"]
        #expect(ReloadCarry.take(get: { environment[$0] }, unset: { environment[$0] = nil }) == nil)
        #expect(environment.isEmpty)
    }

    @Test func aReleasedLockCanBeTakenAgainByTheSameProcess() throws {
        let directory = directory()
        let store = try OnDemandStateStore.open(directory: directory)
        #expect(throws: OnDemandStateError.self) { try OnDemandStateStore.open(directory: directory) }
        store.releaseLock()
        store.releaseLock()
        _ = try OnDemandStateStore.open(directory: directory)
    }

    @Test func theSignalSetHoldsEachSignalsBit() {
        #expect(PosixSpawnReplacement.signalSet([]) == 0)
        #expect(PosixSpawnReplacement.signalSet([SIGHUP]) == 1)
        #expect(PosixSpawnReplacement.signalSet([SIGINT, SIGTERM]) == (1 << 1) | (1 << 14))
    }
}

@Suite(.removesTemporaryFolders) struct ProcessReplacementExitTests {
    // The shell checks that it kept the pid, that a descriptor without O_CLOEXEC was closed, that an ignored SIGHUP
    // stayed ignored, and then that SIGTERM, ignored before the replacement, ends it again.
    @Test func theReplacementKeepsThePidClosesDescriptorsAndResetsSignals() async {
        let path = TemporaryFolders.path("replace").path
        await #expect(processExitsWith: .signal(SIGTERM)) { [path = path as String] in
            let descriptor = open(path, O_WRONLY | O_CREAT, 0o600)
            guard descriptor >= 0, dup2(descriptor, 9) == 9 else {
                exit(20)
            }
            signal(SIGHUP, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let script = """
                [ "$$" = "$EXPECTED_PID" ] || exit 11
                if (: >&9) 2>/dev/null; then exit 12; fi
                kill -HUP $$
                kill -TERM $$
                exit 13
                """
            let error = PosixSpawnReplacement().replace(path: "/bin/sh", arguments: ["sh", "-c", script], environment: ["EXPECTED_PID": "\(getpid())", "PATH": "/usr/bin:/bin"])
            exit(error == 0 ? 21 : 22)
        }
    }

    // sand ignores SIGQUIT to handle it, and a shell cannot take back a signal it was started with ignored.
    @Test func theReplacementGivesSIGQUITItsDefaultActionBack() async {
        await #expect(processExitsWith: .signal(SIGQUIT)) {
            signal(SIGQUIT, SIG_IGN)
            var limit = rlimit(rlim_cur: 0, rlim_max: 0)
            setrlimit(RLIMIT_CORE, &limit)
            let error = PosixSpawnReplacement().replace(path: "/bin/sh", arguments: ["sh", "-c", "kill -QUIT $$; exit 13"], environment: ["PATH": "/usr/bin:/bin"])
            exit(error == 0 ? 21 : 22)
        }
    }

    @Test func aSignalShutdownUnderWayIsNeverReplaced() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let (shutdownStarted, started) = AsyncStream.makeStream(of: Void.self)
            let (replaceReturned, returned) = AsyncStream.makeStream(of: Void.self)
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {
                started.yield()
                for await _ in replaceReturned {
                    break
                }
            }
            kill(getpid(), SIGTERM)
            for await _ in shutdownStarted {
                break
            }
            guard handler.replaceProcess({ exit(30) }) == .shutdownUnderway else {
                exit(31)
            }
            returned.yield()
            try await Task.sleep(for: .seconds(30))
        }
    }

    // The command writes its pid into a fifo and then waits, so reading the fifo returns once it runs.
    @Test func aReplacementStopsARunningKeyCommandAndAFailedOneLetsKeysLoadAgain() async {
        let folder = TemporaryFolders.path("replace-key").path
        await #expect(processExitsWith: .exitCode(0)) { [folder = folder as String] in
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let fifo = folder + "/pid"
            guard mkfifo(fifo, 0o600) == 0 else {
                exit(40)
            }
            let groups = KeyCommandGroups(guardsSignals: false)
            let command = PrivateKeyCommand(killGrace: 1, groups: groups)
            let running = Task { try await command.run(program: "/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 600", "sh", fifo]) }
            let text = FileHandle(forReadingAtPath: fifo).map { String(decoding: $0.readDataToEndOfFile(), as: UTF8.self) } ?? ""
            guard let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                exit(41)
            }
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60, keyCommands: groups) {}
            let outcome = handler.replaceProcess {
                // The command's own thread can reap it as soon as stopAll lets go of the groups.
                var info = siginfo_t()
                let found = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                guard found == 0 ? info.si_pid == pid : errno == ECHILD else {
                    exit(42)
                }
                return ENOENT
            }
            guard outcome == .failed(ENOENT), case .failure = await running.result else {
                exit(43)
            }
            guard (try? await command.run(program: "/usr/bin/printf", arguments: ["x"])) == Array("x".utf8) else {
                exit(44)
            }
            exit(0)
        }
    }

    @Test func aFailedReplacementPutsTheSignalHandlersBack() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {}
            guard handler.replaceProcess({ ENOENT }) == .failed(ENOENT) else {
                exit(32)
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .seconds(30))
        }
    }
}
