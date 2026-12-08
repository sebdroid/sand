import Foundation
import Synchronization
import Testing
@testable import sand

private final class LineCollector: Sendable {
    private let collected = Mutex<[String]>([])

    var lines: [String] { collected.withLock { $0 } }

    var outputLines: OutputLines {
        OutputLines { [self] line in collected.withLock { $0.append(line) } }
    }
}

private func drainLines(_ chunks: [Data], limit: Int? = nil) throws -> (lines: [String], kept: String) {
    let pipe = Pipe()
    let collector = LineCollector()
    let drain = PipeDrain(pipe: pipe, limit: limit, lines: collector.outputLines)
    for chunk in chunks {
        try pipe.fileHandleForWriting.write(contentsOf: chunk)
    }
    try pipe.fileHandleForWriting.close()
    let kept = drain.finish()
    return (collector.lines, kept)
}

private func collectMarkers(_ stream: RunnerMarkerStream) async -> [RunnerMarker] {
    stream.finish()
    var markers: [RunnerMarker] = []
    for await marker in stream.markers {
        markers.append(marker)
    }
    return markers
}

@Suite(.removesTemporaryFolders)
struct OutputLinesTests {
    @Test func lineSplitAcrossThreeChunksArrivesOnceWhole() throws {
        let result = try drainLines([Data("Listen".utf8), Data("ing for ".utf8), Data("Jobs\n".utf8)])
        #expect(result.lines == ["Listening for Jobs"])
        #expect(result.kept == "Listening for Jobs\n")
    }

    @Test func longLineIsCutAndTheNextLineArrivesIntact() throws {
        let long = String(repeating: "x", count: 10 * 1024)
        let result = try drainLines([Data((long + "\nnext\n").utf8)])
        #expect(result.lines == [String(repeating: "x", count: OutputLines.maxLineBytes), "next"])
    }

    @Test func longLineSplitOverChunksIsCutOnce() throws {
        let chunk = Data(String(repeating: "y", count: 3_000).utf8)
        let result = try drainLines([chunk, chunk, chunk, Data("\nafter\n".utf8)])
        #expect(result.lines == [String(repeating: "y", count: OutputLines.maxLineBytes), "after"])
    }

    @Test func finalLineWithoutNewlineArrivesAtEOF() throws {
        let result = try drainLines([Data("first\nlast".utf8)])
        #expect(result.lines == ["first", "last"])
    }

    @Test func drainWithoutLinesKeepsItsOutput() throws {
        let pipe = Pipe()
        let drain = PipeDrain(pipe: pipe, limit: nil)
        try pipe.fileHandleForWriting.write(contentsOf: Data("one\ntwo".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(drain.finish() == "one\ntwo")
    }

    @Test func largeOutputDeliversEveryLineAndKeepsTheBoundedTail() async throws {
        let line = String(repeating: "0123456789abcdef", count: 4)
        let count = 49_152
        let total = count * (line.utf8.count + 1)
        let collector = LineCollector()
        let handle = try SystemProcessRunner().start(
            executable: "sh",
            arguments: ["-c", "yes \(line) | head -n \(count)"],
            environment: [:],
            outputLimit: SSHClient.outputLimit,
            lines: collector.outputLines
        )
        let result = try await handle.waitAsync()
        let lines = collector.lines
        #expect(lines.count == count)
        #expect(lines.allSatisfy { $0 == line })
        let note = "[sand: dropped \(total - SSHClient.outputLimit) bytes of earlier output]\n"
        #expect(result.stdout.hasPrefix(note))
        #expect(result.stdout.utf8.count == note.utf8.count + SSHClient.outputLimit)
    }

    @Test func runWithLinesHandsEachLineOverAndStillReturnsTheOutput() async throws {
        let collector = LineCollector()
        let result = try await SystemProcessRunner().run(
            executable: "sh",
            arguments: ["-c", "printf 'pulling\\r 13%%\\n'; printf 'on stderr\\n' >&2"],
            lines: collector.outputLines,
            wait: true
        )
        #expect(collector.lines.sorted() == ["on stderr", "pulling\r 13%"])
        #expect(result?.stdout == "pulling\r 13%\n")
    }

    @Test func markerOnStderrArrives() async throws {
        let stream = RunnerMarkerStream()
        let handle = try SystemProcessRunner().start(
            executable: "sh",
            arguments: ["-c", "printf 'Listening for Jobs\\n' >&2"],
            environment: [:],
            outputLimit: SSHClient.outputLimit,
            lines: stream.lines
        )
        _ = try await handle.waitAsync()
        #expect(await collectMarkers(stream) == [.listening])
    }

    @Test func onlyTheTwoMarkersReachTheStreamInOrder() async throws {
        let stream = RunnerMarkerStream()
        let output = [
            "√ Connected to GitHub",
            "",
            "Current runner version: '2.330.0'",
            "2026-01-01 10:00:00Z: Listening for Jobs",
            "noise",
            "2026-01-01 10:00:03Z: Running job: build",
            "2026-01-01 10:00:09Z: Job build completed with result: Succeeded"
        ].joined(separator: "\n") + "\n"
        let pipe = Pipe()
        let drain = PipeDrain(pipe: pipe, limit: nil, lines: stream.lines)
        try pipe.fileHandleForWriting.write(contentsOf: Data(output.utf8))
        try pipe.fileHandleForWriting.close()
        _ = drain.finish()
        #expect(await collectMarkers(stream) == [.listening, .runningJob])
    }

    @Test func markerStreamKeepsOnlyTheNewestFew() async {
        let stream = RunnerMarkerStream()
        for _ in 0..<1_000 {
            stream.lines.onLine("Listening for Jobs")
        }
        stream.lines.onLine("Running job: build")
        let markers = await collectMarkers(stream)
        #expect(markers.count == RunnerMarkerStream.bufferSize)
        #expect(markers.last == .runningJob)
    }

    @Test func sshStartPassesTheLineCallback() async throws {
        let host = FakeVMHost(vmName: "lines")
        host.onStart("run.sh", withLines: { _, lines in
            lines?.onLine("Listening for Jobs")
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        })
        let client = SSHClient(processRunner: host, host: "10.0.0.2", config: .standard, askpassPath: "/usr/bin/true")
        let stream = RunnerMarkerStream()
        _ = try await client.start(command: "run.sh", lines: stream.lines).waitAsync()
        #expect(await collectMarkers(stream) == [.listening])
    }
}
