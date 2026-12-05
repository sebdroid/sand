import Foundation

enum RunnerMarker: Sendable, Equatable {
    case listening
    case runningJob

    init?(line: String) {
        if line.contains("Listening for Jobs") {
            self = .listening
        } else if line.contains("Running job: ") {
            self = .runningJob
        } else {
            return nil
        }
    }
}

// Only the two markers leave the guest's output, and the buffer keeps the newest few, so a guest printing either in a loop cannot grow memory.
struct RunnerMarkerStream: Sendable {
    static let bufferSize = 8

    let lines: OutputLines
    let markers: AsyncStream<RunnerMarker>
    private let continuation: AsyncStream<RunnerMarker>.Continuation

    init() {
        let (markers, continuation) = AsyncStream.makeStream(of: RunnerMarker.self, bufferingPolicy: .bufferingNewest(Self.bufferSize))
        self.markers = markers
        self.continuation = continuation
        lines = OutputLines { line in
            if let marker = RunnerMarker(line: line) {
                continuation.yield(marker)
            }
        }
    }

    func finish() {
        continuation.finish()
    }
}
