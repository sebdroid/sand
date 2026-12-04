import Foundation
import Testing
@testable import sand

struct LogFileSinkPermissionTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func mode(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @Test func newLogFileIsOwnerOnly() throws {
        let path = try makeDirectory().appendingPathComponent("sand.log").path
        _ = try LogFileSink(path: path)
        #expect(try mode(of: path) == 0o600)
    }

    @Test func existingLogFileKeepsItsMode() throws {
        let path = try makeDirectory().appendingPathComponent("sand.log").path
        #expect(FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644]))
        _ = try LogFileSink(path: path)
        #expect(try mode(of: path) == 0o644)
    }
}
