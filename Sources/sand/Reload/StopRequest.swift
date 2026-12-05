import Foundation

// A drain to stop kept in the state directory, so that a sand that launchd starts again, after a crash, a kill, a
// restart of the job or a reboot, serves nothing until the file is deleted.
struct StopRequest: Sendable {
    static let fileName = "drain-to-stop"

    let directory: URL

    var url: URL {
        directory.appendingPathComponent(Self.fileName)
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // The signal that asked, which the file's line starts with.
    var signal: StopSignal? {
        let line = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return line.split(separator: " ", maxSplits: 1).first.flatMap { StopSignal(rawValue: String($0)) }
    }

    func record(_ signal: StopSignal = .sigusr1) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let line = "\(signal.rawValue) to pid \(getpid()) at \(ISO8601DateFormatter().string(from: Date()))\n"
        try Data(line.utf8).write(to: url, options: .atomic)
    }

    func remove() {
        unlink(url.path)
    }
}

enum StopSignal: String, Sendable {
    case sigusr1 = "SIGUSR1"
    case sigint = "SIGINT"
}
