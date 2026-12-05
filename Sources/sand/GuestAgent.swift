import Foundation

enum GuestAgentWait: Equatable, Sendable {
    case answered
    // ArgumentParser's usage error: this Tart has no exec command.
    case noExecCommand(String)
    case silent(String)
}

extension Tart {
    static let usageExitCode: Int32 = 64

    /// Polls `tart exec <vm> true` until the guest agent runs it or `timeout` has passed. A Tart without `exec`
    /// answers at once, so it is reported without waiting out the timeout.
    func waitForGuestAgent(name: String, timeout: TimeInterval, interval: TimeInterval) async throws -> GuestAgentWait {
        let deadline = ContinuousClock.now + .seconds(timeout)
        var lastError = "no answer"
        while true {
            let remaining = max(1, (deadline - ContinuousClock.now) / .seconds(1))
            do {
                _ = try await runWithTimeout(remaining) {
                    try await exec(name: name, command: ["true"])
                }
                return .answered
            } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) where exitCode == Self.usageExitCode {
                return .noExecCommand(Self.firstLine(stderr))
            } catch {
                try Task.checkCancellation()
                lastError = Self.firstLine(String(describing: error))
            }
            guard ContinuousClock.now < deadline else {
                return .silent(lastError)
            }
            try await Task.sleep(for: .seconds(interval))
        }
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.trimmingCharacters(in: .whitespaces).escapingControlCharacters()
    }
}
