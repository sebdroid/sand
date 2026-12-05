import Darwin
import Foundation
import Testing
@testable import sand

private final class TestBundleLocator {}

private let stoppingSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

// These start the sand binary, so the signal reaches a real process whose key command is still running.
@Suite(.removesTemporaryFolders)
struct KeyCommandSignalTests {
    private func sandExecutable() throws -> URL {
        let url = Bundle(for: TestBundleLocator.self).bundleURL.deletingLastPathComponent().appendingPathComponent("sand")
        try #require(FileManager.default.isExecutableFile(atPath: url.path), "sand executable not found at \(url.path)")
        return url
    }

    private func processIsGone(_ pid: pid_t) async -> Bool {
        for _ in 0..<300 {
            if kill(pid, 0) != 0 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func readPid(_ url: URL) async -> pid_t? {
        for _ in 0..<1000 {
            if let text = try? String(contentsOf: url, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private func waitForExit(_ process: Process) async -> Bool {
        for _ in 0..<1500 {
            if !process.isRunning {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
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
        let sleepPid = try #require(await readPid(pidFile))
        if let first {
            kill(process.processIdentifier, first)
        }
        kill(process.processIdentifier, signalValue)

        #expect(await waitForExit(process))
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 128 + signalValue)
        let gone = await processIsGone(sleepPid)
        #expect(gone)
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
}
