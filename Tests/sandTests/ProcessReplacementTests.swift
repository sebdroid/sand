import Darwin
import Foundation
import Testing
@testable import sand

@Suite struct LaunchPathTests {
    @Test func anAbsoluteArgv0IsKept() {
        #expect(LaunchPath.resolve(argv0: "/usr/local/bin/sand", currentDirectory: "/tmp", path: "/bin") == "/usr/local/bin/sand")
    }

    @Test func aRelativeArgv0WithASlashIsMadeAbsoluteAgainstTheStartDirectory() {
        #expect(LaunchPath.resolve(argv0: "./.build/debug/sand", currentDirectory: "/work/sand", path: "/bin") == "/work/sand/.build/debug/sand")
        #expect(LaunchPath.resolve(argv0: "bin/../sand", currentDirectory: "/opt", path: nil) == "/opt/sand")
    }

    @Test func aBareNameIsLookedUpOnPathAndASymlinkIsNotResolved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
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

@Suite struct ReloadCarryTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("carry-\(UUID().uuidString)/state/sand")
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

@Suite struct ProcessReplacementExitTests {
    // The shell checks that it kept the pid, that a descriptor without O_CLOEXEC was closed, that an ignored SIGHUP
    // stayed ignored, and then that SIGTERM, ignored before the replacement, ends it again.
    @Test func theReplacementKeepsThePidClosesDescriptorsAndResetsSignals() async {
        await #expect(processExitsWith: .signal(SIGTERM)) {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("replace-\(UUID().uuidString)").path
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

    @Test func aSignalShutdownUnderWayIsNeverReplaced() async {
        await #expect(processExitsWith: .exitCode(143)) {
            let handler = SignalHandler(signals: [SIGTERM], logger: Logger(label: "signal.test", minimumLevel: .critical), timeout: 60) {
                try? await Task.sleep(for: .milliseconds(300))
            }
            kill(getpid(), SIGTERM)
            try await Task.sleep(for: .milliseconds(100))
            guard handler.replaceProcess({ exit(30) }) == .shutdownUnderway else {
                exit(31)
            }
            try await Task.sleep(for: .seconds(30))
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
