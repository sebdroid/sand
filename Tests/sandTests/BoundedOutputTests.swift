import Foundation
import Testing
@testable import sand

private final class LimitRecordingRunner: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let outputLimit: Int?
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var calls: [Call] { lock.withLock { _calls } }

    private func record(_ executable: String, _ outputLimit: Int?) {
        lock.withLock { _calls.append(Call(executable: executable, outputLimit: outputLimit)) }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult? {
        record(executable, outputLimit)
        return ProcessResult(stdout: arguments.first == "list" ? "[]" : "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle {
        record(executable, outputLimit)
        return ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders)
struct BoundedOutputTests {
    private func droppedNote(_ count: Int) -> String {
        "[sand: dropped \(count) bytes of earlier output]\n"
    }

    private func run(_ script: String, outputLimit: Int?) async throws -> ProcessResult? {
        try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", script],
            environment: [:],
            outputLimit: outputLimit,
            wait: true
        )
    }

    @Test func invalidUTF8ByteKeepsTheRestOfStdout() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "printf 'before \\377 after\\nSAND_EXIT=0\\n'"],
            wait: true
        )
        let stdout = try #require(result?.stdout)
        #expect(stdout == "before \u{FFFD} after\nSAND_EXIT=0\n")
    }

    @Test func invalidUTF8ByteKeepsStderr() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "printf 'oops \\377' >&2"],
            wait: true
        )
        #expect(result?.stderr == "oops \u{FFFD}")
    }

    @Test func cappedStdoutKeepsTheTailAndNotesDroppedBytes() async throws {
        let result = try await run("head -c 200000 /dev/zero | tr '\\0' a; echo END", outputLimit: 1000)
        let stdout = try #require(result?.stdout)
        #expect(stdout == droppedNote(199_004) + String(repeating: "a", count: 996) + "END\n")
    }

    @Test func outputUnderTheLimitIsUntouched() async throws {
        let result = try await run("printf 'short\\n'", outputLimit: 1000)
        #expect(result?.stdout == "short\n")
    }

    @Test func stderrIsCappedSeparatelyFromStdout() async throws {
        let error = await #expect(throws: ProcessRunnerError.self) {
            _ = try await run("printf small; head -c 50000 /dev/zero | tr '\\0' b >&2; printf TAIL >&2; exit 3", outputLimit: 1000)
        }
        guard case let .failed(exitCode, stdout, stderr, _)? = error else {
            Issue.record("expected a failed error")
            return
        }
        #expect(exitCode == 3)
        #expect(stdout == "small")
        #expect(stderr == droppedNote(49_004) + String(repeating: "b", count: 996) + "TAIL")
    }

    @Test func cutInsideAMultibyteCharacterDropsTheWholeCharacter() async throws {
        let result = try await run("printf '%.0s\\303\\251' $(seq 1000)", outputLimit: 101)
        let stdout = try #require(result?.stdout)
        #expect(stdout == droppedNote(1900) + String(repeating: "\u{E9}", count: 50))
    }

    @Test func healthCheckMarkerSurvivesTheCap() async throws {
        let marker = "__SAND_HEALTHCHECK_EXIT_CODE__:0"
        let result = try await run("head -c 300000 /dev/zero | tr '\\0' x; printf '\\377\\n\(marker)\\n'", outputLimit: 1000)
        let stdout = try #require(result?.stdout)
        #expect(stdout.hasPrefix("[sand: dropped "))
        #expect(stdout.split(whereSeparator: \.isNewline).last.map(String.init) == marker)
    }

    @Test func sshLimitKeepsTheLastMebibyteOfALargeStream() async throws {
        let total = 5 << 20
        let result = try await run("head -c \(total) /dev/zero | tr '\\0' z", outputLimit: SSHClient.outputLimit)
        let stdout = try #require(result?.stdout)
        let note = droppedNote(total - SSHClient.outputLimit)
        #expect(stdout.hasPrefix(note))
        #expect(stdout.utf8.count == note.utf8.count + SSHClient.outputLimit)
    }

    @Test func uncappedRunKeepsEverything() async throws {
        let total = 3 << 20
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "head -c \(total) /dev/zero | tr '\\0' a"],
            wait: true
        )
        #expect(result?.stdout.utf8.count == total)
    }

    @Test func drainStaysBoundedWhileReading() async throws {
        let pipe = Pipe()
        let drain = PipeDrain(pipe: pipe, limit: 1000)
        let total = 4 << 20
        let writer = pipe.fileHandleForWriting.fileDescriptor
        try #require(fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK) == 0)
        // The writer has a thread of its own and waits on the pipe, so the copy goes at the drain's pace, and a drain that
        // stops reading for a whole minute or closes the pipe ends it early. The end is non-blocking because poll only
        // promises room for some of a chunk.
        let (written, largestBuffer) = await withCheckedContinuation { continuation in
            Thread {
                let chunk = [UInt8](repeating: UInt8(ascii: "q"), count: 64 << 10)
                var written = 0
                var largest = 0
                while written < total {
                    var room = pollfd(fd: writer, events: Int16(POLLOUT), revents: 0)
                    guard poll(&room, 1, 60_000) > 0 else {
                        break
                    }
                    let count = chunk.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, min($0.count, total - written)) }
                    guard count >= 0 || errno == EAGAIN || errno == EINTR else {
                        break
                    }
                    if count > 0 {
                        written += count
                        largest = max(largest, drain.bufferedByteCount)
                    }
                }
                continuation.resume(returning: (written, largest))
            }.start()
        }
        #expect(written == total)
        #expect(largestBuffer <= 2000)
        try pipe.fileHandleForWriting.close()
        #expect(drain.finish() == droppedNote(total - 1000) + String(repeating: "q", count: 1000))
    }

    @Test func sshClientCapsExecStartAndCopy() async throws {
        let runner = LimitRecordingRunner()
        let client = SSHClient(
            processRunner: runner,
            host: "10.0.0.1",
            config: .init(user: "admin", password: "pw", port: 22),
            askpassPath: "/opt/homebrew/bin/sand"
        )
        _ = try await client.exec(command: "true")
        _ = try client.start(command: "run.sh")
        _ = try await client.copy(localPath: "/tmp/a", remotePath: "/tmp/b")
        #expect(runner.calls == [
            .init(executable: "ssh", outputLimit: SSHClient.outputLimit),
            .init(executable: "ssh", outputLimit: SSHClient.outputLimit),
            .init(executable: "scp", outputLimit: SSHClient.outputLimit)
        ])
    }

    @Test func tartOutputIsNeverCapped() async throws {
        let runner = LimitRecordingRunner()
        let tart = Tart(processRunner: runner, logger: Logger(label: "tart.test", minimumLevel: .critical))
        _ = try await tart.status(name: "slot")
        _ = try tart.run(name: "slot")
        #expect(runner.calls == [
            .init(executable: "tart", outputLimit: nil),
            .init(executable: "tart", outputLimit: nil)
        ])
    }
}
