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
}
