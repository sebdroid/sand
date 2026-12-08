import Foundation
import os

enum LogFileError: LocalizedError {
    case openFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .openFailed(path, reason):
            return "cannot open log file \(path): \(reason)"
        }
    }
}

final class LogFileSink: @unchecked Sendable {
    private let handle: FileHandle?
    private let terminal: LogTerminal?
    private let dateFormatter: ISO8601DateFormatter
    private let lock = NSLock()
    private let osLog = os.Logger(subsystem: "sand", category: "logfile")
    private var failing = false

    init(handle: FileHandle?, terminal: LogTerminal? = nil) {
        self.handle = handle
        self.terminal = terminal
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = formatter
    }

    convenience init(path: String, terminal: LogTerminal? = nil) throws {
        let expandedPath = Config.expandPath(path)
        let directory = URL(fileURLWithPath: expandedPath).deletingLastPathComponent()
        var existing = directory
        var isDirectory: ObjCBool = false
        while !FileManager.default.fileExists(atPath: existing.path, isDirectory: &isDirectory) {
            existing.deleteLastPathComponent()
        }
        guard isDirectory.boolValue else {
            throw LogFileError.openFailed(path: expandedPath, reason: "\(existing.path) is not a directory")
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LogFileError.openFailed(path: expandedPath, reason: fileErrorReason(error))
        }
        // O_CLOEXEC keeps tart and ssh children from holding the log, and a restart that replaces the process image
        // from inheriting a second descriptor for it.
        let descriptor = open(expandedPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw LogFileError.openFailed(path: expandedPath, reason: String(cString: strerror(errno)).lowercased())
        }
        self.init(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), terminal: terminal)
    }

    deinit {
        try? handle?.close()
    }

    func write(level: LogLevel, label: String, message: String) {
        let normalized = message.replacingOccurrences(of: "\n", with: "\\n")
        lock.withLock {
            let timestamp = dateFormatter.string(from: Date())
            let line = "\(timestamp) [\(level.rawValue)] \(label) \(normalized)\n"
            terminal?.write(line)
            guard let handle else {
                return
            }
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
