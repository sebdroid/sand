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

    @Test func theLogFileIsClosedOnExec() throws {
        let path = try makeDirectory().appendingPathComponent("sand.log").path
        let sink = try LogFileSink(path: path)
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var flags: [Int32] = []
        for descriptor in 0..<getdtablesize() {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0,
                  URL(fileURLWithPath: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath().path == resolved else {
                continue
            }
            flags.append(fcntl(descriptor, F_GETFD))
        }
        #expect(flags.count == 1)
        #expect(flags.allSatisfy { $0 & FD_CLOEXEC != 0 })
        withExtendedLifetime(sink) {}
    }
}
