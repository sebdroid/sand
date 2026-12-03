import Darwin
import Foundation

final class SignalHandler {
    private let lock = NSLock()
    private var didHandle = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private let logger: Logger
    private var sources: [DispatchSourceSignal] = []

    init(signals: [Int32], logger: Logger, shutdown: @escaping @Sendable () async -> Void) {
        self.logger = logger
        for signalValue in signals {
            signal(signalValue, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
            source.setEventHandler { [weak self] in
                guard let self else {
                    return
                }
                self.lock.lock()
                if self.didHandle {
                    self.lock.unlock()
                    return
                }
                self.didHandle = true
                self.lock.unlock()

                self.logger.info("received signal \(signalValue), cleaning up")
                let done = DispatchSemaphore(value: 0)
                Task {
                    await shutdown()
                    done.signal()
                }
                done.wait()
                let exitCode = Int32(128) + signalValue
                exit(exitCode)
            }
            source.resume()
            sources.append(source)
        }
    }

    // After a signal the handler ends the process; returning here would let the command exit before cleanup finishes.
    func waitForShutdown() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if didHandle {
                    parked.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
