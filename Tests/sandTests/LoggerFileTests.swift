import Foundation
import Testing
@testable import sand

@Suite(.serialized)
struct LoggerFileTests {
    @Test func loggerWritesToFile() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let path = tempDir.appendingPathComponent("sand.log").path
        let sink = try LogFileSink(path: path)
        let logger = Logger(label: "test.logger", minimumLevel: .info, sink: sink)
        logger.info("hello")

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.contains("[info] test.logger hello"))
    }

    @Test func concurrentLoggersWriteEveryLine() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let path = tempDir.appendingPathComponent("sand.log").path
        let sink = try LogFileSink(path: path)
        let taskCount = ProcessInfo.processInfo.activeProcessorCount * 4
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<taskCount {
                group.addTask {
                    let logger = Logger(label: "runner\(index)", minimumLevel: .info, sink: sink)
                    for line in 0..<50 {
                        logger.info("line \(line)")
                    }
                }
            }
        }

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        #expect(contents.split(separator: "\n").count == taskCount * 50)
    }
}
