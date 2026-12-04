import Foundation
import Testing
@testable import sand

struct LogSafetyTests {
    @Test func writeToUnwritableHandleReturns() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let readOnly = try #require(FileHandle(forReadingAtPath: path))
        let sink = LogFileSink(handle: readOnly)

        sink.write(level: .info, label: "test", message: "first")
        sink.write(level: .info, label: "test", message: "second")
    }

    @Test func writeAppendsLineToHandle() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let handle = try #require(FileHandle(forWritingAtPath: path))
        let sink = LogFileSink(handle: handle)

        sink.write(level: .info, label: "test", message: "hello\nworld")

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.hasSuffix("[info] test hello\\nworld\n"))
    }

    @Test(arguments: [
        ("\u{1B}[31mred", "\\x1b[31mred"),
        ("\u{1B}]0;title\u{07}", "\\x1b]0;title\\x07"),
        ("nul\u{0}", "nul\\x00"),
        ("csi\u{9B}2J", "csi\\x9b2J"),
        ("del\u{7F}", "del\\x7f"),
        ("lone\rcr", "lone\\x0dcr"),
        ("crlf\r\nline", "crlf\nline"),
        ("tab\tand\nnewline", "tab\tand\nnewline"),
        ("café 🚀", "café 🚀")
    ])
    func escapesControlCharacters(input: String, expected: String) {
        #expect(input.escapingControlCharacters() == expected)
    }

    @Test func escapingTwiceChangesNothing() {
        let once = "\u{1B}[2J\r\u{85}done".escapingControlCharacters()
        #expect(once == "\\x1b[2J\\x0d\\x85done")
        #expect(once.escapingControlCharacters() == once)
    }

    @Test func loggerWritesEscapedMessageToFile() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let handle = try #require(FileHandle(forWritingAtPath: path))
        let logger = Logger(label: "test", minimumLevel: .info, sink: LogFileSink(handle: handle))

        logger.info("guest \u{1B}[2J\u{1B}]0;pwned\u{07} said\r\nhi\u{9B}")

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.hasSuffix("[info] test guest \\x1b[2J\\x1b]0;pwned\\x07 said\\nhi\\x9b\n"))
        let controls = contents.unicodeScalars.filter { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
        #expect(String(controls) == "\n")
    }

    @Test func processErrorDescriptionEscapesStderr() {
        let error = ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "bad\u{1B}[2J\r\n", command: ["ssh", "host"])
        #expect(error.description == "ssh exited with code 255: bad\\x1b[2J")
    }
}
