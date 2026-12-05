import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .serialized)
struct ProcessRunnerTests {
    @Test func failedErrorDescriptionOmitsArguments() {
        let error = ProcessRunnerError.failed(
            exitCode: 255,
            stdout: "",
            stderr: "ssh: connect to host 10.0.0.1 port 22: Connection refused\n",
            command: ["ssh"] + SSHClient.connectionOptions + ["-p", "22", "admin@10.0.0.1", "/bin/bash -lc 'config.sh --token SECRET'"]
        )
        let description = String(describing: error)
        #expect(description == "ssh exited with code 255: ssh: connect to host 10.0.0.1 port 22: Connection refused")
        #expect(!description.contains("SECRET"))
    }

    @Test func failedErrorDescriptionWithoutStderr() {
        let error = ProcessRunnerError.failed(exitCode: 1, stdout: "out", stderr: " \n", command: ["tart", "clone", "a", "b"])
        #expect(String(describing: error) == "tart exited with code 1")
    }

    @Test func redactReplacesSecrets() {
        let command = "~/actions-runner/config.sh --url https://github.com/org --token ABC123 --ephemeral"
        let redacted = Runner.redact(command, secrets: ["ABC123", ""])
        #expect(redacted == "~/actions-runner/config.sh --url https://github.com/org --token [REDACTED] --ephemeral")
    }

    @Test func waitCollectsOutputLargerThanPipeBuffer() async throws {
        let result = try await withTimeout(seconds: 30) {
            try await SystemProcessRunner().run(
                executable: "sh",
                arguments: ["-c", "head -c 200000 /dev/zero | tr '\\0' a; head -c 100000 /dev/zero | tr '\\0' b >&2"],
                wait: true
            )
        }
        #expect(result?.stdout.count == 200_000)
        #expect(result?.stderr.count == 100_000)
    }

    @Test func detachedProcessIsNotBlockedByUnreadOutput() async throws {
        let marker = try TemporaryFolders.make("marker").appendingPathComponent("marker").path
        _ = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "head -c 200000 /dev/zero; head -c 200000 /dev/zero >&2; touch '\(marker)'"],
            wait: false
        )
        try await waitUntil("the marker", every: .milliseconds(10)) { FileManager.default.fileExists(atPath: marker) }
    }

    @Test func cancelledWaitCanLeaveProcessRunning() async throws {
        let folder = try TemporaryFolders.make("marker")
        let release = folder.appendingPathComponent("release").path
        let marker = folder.appendingPathComponent("marker").path
        let handle = try SystemProcessRunner().start(
            executable: "sh",
            arguments: ["-c", "while [ ! -e '\(release)' ]; do sleep 0.01; done; touch '\(marker)'"]
        )
        let waiter = Task { try await handle.waitAsync(terminateOnCancel: false) }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(FileManager.default.createFile(atPath: release, contents: nil))
        let result = try await withTimeout(seconds: 30) { try await handle.waitAsync() }
        #expect(result.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: marker))
    }

    // A fake handle ends on a cancelled wait as a process does, so tests of a session's cancel mean what they say.
    @Test(arguments: [true, false])
    func aFakeHandleEndsOnACancelledWaitOnlyWhenAskedTo(terminateOnCancel: Bool) async throws {
        let listener = FakeListener(log: EventLog())
        let handle = listener.handle(nil)
        let waiter = Task { try await handle.waitAsync(terminateOnCancel: terminateOnCancel) }
        waiter.cancel()
        _ = try? await waiter.value
        if terminateOnCancel {
            try await waitUntil("the fake to end") { listener.terminated }
        } else {
            #expect(!listener.terminated)
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: UInt64,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                return nil
            }
            defer { group.cancelAll() }
            guard let result = try await group.next(), let value = result else {
                throw CancellationError()
            }
            return value
        }
    }
}
