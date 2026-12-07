import Foundation
import Testing
@testable import sand

/// A fake written before standard input existed: it implements only the calls it always had.
private final class OldRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [[String]] = []

    var calls: [[String]] {
        lock.withLock { seen }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        lock.withLock { seen.append([executable] + arguments) }
        return succeeded("old")
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { succeeded() }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders)
struct StandardInputTests {
    @Test func bytesReachTheChildOnStandardInput() async throws {
        let bytes = Data((0..<256).map { UInt8($0) } + Array("line\n".utf8))
        let folder = try TemporaryFolders.make("stdin")
        let copy = folder.appendingPathComponent("copy").path
        _ = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "cat > '\(copy)'"],
            environment: [:],
            outputLimit: nil,
            standardInput: .data(bytes),
            wait: true
        )
        #expect(FileManager.default.contents(atPath: copy) == bytes)
    }

    // A script entry's secrets go to ssh this way, so start has to feed and close the pipe as run does.
    @Test func startFeedsTheChildAndClosesThePipe() async throws {
        let handle = try SystemProcessRunner().start(
            executable: "sh",
            arguments: ["-c", "IFS= read -r a && IFS= read -r b && echo \"$b $a\" && cat"],
            environment: [:],
            outputLimit: nil,
            lines: nil,
            standardInput: .data(Data("one\ntwo\n".utf8))
        )
        let result = try await handle.waitAsync()
        #expect(result.stdout == "two one\n")
    }

    @Test func aChildThatExitsBeforeReadingDoesNotEndSandWithSIGPIPE() async throws {
        let handle = try SystemProcessRunner().start(
            executable: "true",
            arguments: [],
            environment: [:],
            outputLimit: nil,
            lines: nil,
            standardInput: .data(Data(repeating: UInt8(ascii: "x"), count: 1_000_000))
        )
        #expect(try await handle.waitAsync().exitCode == 0)
    }

    @Test func inputLargerThanAPipeBufferArrivesWhole() async throws {
        let bytes = Data(repeating: UInt8(ascii: "x"), count: 300_000)
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "wc -c | tr -d ' '"],
            environment: [:],
            outputLimit: nil,
            standardInput: .data(bytes),
            wait: true
        )
        #expect(result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "300000")
    }

    @Test func aFileIsReadAsStandardInput() async throws {
        let file = try writeTempFile(contents: "from a file\n")
        let result = try await SystemProcessRunner().run(
            executable: "cat",
            arguments: [],
            environment: [:],
            outputLimit: nil,
            standardInput: .file(file.path),
            wait: true
        )
        #expect(result?.stdout == "from a file\n")
    }

    @Test func aChildThatReadsNothingStillEndsAndSandSurvives() async throws {
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "exec 0<&-; echo done"],
            environment: [:],
            outputLimit: nil,
            standardInput: .data(Data(repeating: 0, count: 1_000_000)),
            wait: true
        )
        #expect(result?.stdout == "done\n")
    }

    @Test func aMissingFileFailsBeforeAnythingRuns() async throws {
        let missing = TemporaryFolders.path("missing").path
        await #expect(throws: CocoaError.self) {
            _ = try await SystemProcessRunner().run(
                executable: "cat",
                arguments: [],
                environment: [:],
                outputLimit: nil,
                standardInput: .file(missing),
                wait: true
            )
        }
    }

    @Test func aFakeWithoutTheNewCallStillAnswers() async throws {
        let fake = OldRunner()
        let result = try await fake.run(
            executable: "tart",
            arguments: ["exec", "vm", "true"],
            environment: [:],
            outputLimit: 10,
            standardInput: .data(Data("x".utf8)),
            wait: true
        )
        #expect(result?.stdout == "old")
        #expect(fake.calls == [["tart", "exec", "vm", "true"]])
    }
}
