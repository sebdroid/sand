import Foundation

struct TimeoutError: LocalizedError, CustomStringConvertible {
    let seconds: TimeInterval

    var description: String {
        "timed out after \(seconds)s"
    }

    var errorDescription: String? {
        description
    }
}

/// Runs `operation` and cancels it once `seconds` have passed. It returns only after the operation
/// has ended, so the operation must stop when cancelled (ProcessHandle.waitAsync terminates its process).
func runWithTimeout<T: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw TimeoutError(seconds: seconds)
        }
        defer {
            group.cancelAll()
        }
        guard let value = try await group.next() else {
            throw CancellationError()
        }
        return value
    }
}
