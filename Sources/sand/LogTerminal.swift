import Foundation

final class LogTerminal: @unchecked Sendable {
    private let handle: FileHandle

    init(handle: FileHandle) {
        self.handle = handle
    }

    // Only a terminal: under launchd standard error is sand-launchd.log, which would hold every line of sand.log again.
    static func standardError(isTerminal: Bool = isatty(STDERR_FILENO) == 1) -> LogTerminal? {
        isTerminal ? LogTerminal(handle: .standardError) : nil
    }

    func write(_ line: String) {
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
