import Foundation
import os

enum LogFileError: Error {
    case openFailed(String)
}

final class LogFileSink: @unchecked Sendable {
    private let handle: FileHandle
    private let dateFormatter: ISO8601DateFormatter
    private let lock = NSLock()
    private let osLog = os.Logger(subsystem: "sand", category: "logfile")
    private var failing = false

    init(handle: FileHandle) {
        self.handle = handle
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = formatter
    }

    convenience init(path: String) throws {
        let expandedPath = Config.expandPath(path)
        let url = URL(fileURLWithPath: expandedPath)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: expandedPath) {
            FileManager.default.createFile(atPath: expandedPath, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = FileHandle(forWritingAtPath: expandedPath) else {
            throw LogFileError.openFailed("Failed to open log file at \(expandedPath)")
        }
        self.init(handle: handle)
        try handle.seekToEnd()
    }

    deinit {
        try? handle.close()
    }

    func write(level: LogLevel, label: String, message: String) {
        let normalized = message.replacingOccurrences(of: "\n", with: "\\n")
        lock.withLock {
            let timestamp = dateFormatter.string(from: Date())
            let line = "\(timestamp) [\(level.rawValue)] \(label) \(normalized)\n"
            do {
                try handle.write(contentsOf: Data(line.utf8))
                failing = false
            } catch {
                if !failing {
                    failing = true
                    osLog.error("log file write failed, dropping lines until writes succeed again: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}
