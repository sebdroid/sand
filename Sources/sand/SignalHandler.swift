import Darwin
import Foundation

final class SignalHandler: @unchecked Sendable {
    private let lock = NSLock()
    private let exitLock = NSLock()
    private var shutdownTask: Task<Void, Never>?
    private let logger: Logger
    private let timeout: TimeInterval
    private var sources: [DispatchSourceSignal] = []

    init(signals: [Int32], logger: Logger, timeout: TimeInterval, shutdown: @escaping @Sendable () async -> Void) {
        self.logger = logger
        self.timeout = timeout
        for signalValue in signals {
            signal(signalValue, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
            source.setEventHandler { [weak self] in
                self?.handle(signalValue, shutdown: shutdown)
            }
            source.resume()
            sources.append(source)
        }
    }

    // After a signal the shutdown task ends the process; returning here would let the command exit before cleanup finishes.
    func waitForShutdown() async {
        let task = lock.withLock { shutdownTask }
        await task?.value
    }

    private func handle(_ signalValue: Int32, shutdown: @escaping @Sendable () async -> Void) {
        let isFirst = lock.withLock {
            guard shutdownTask == nil else {
                return false
            }
            shutdownTask = Task {
                await shutdown()
                terminate(signalValue)
            }
            return true
        }
        guard isFirst else {
            logger.warning("received signal \(signalValue) again, exiting without finishing cleanup")
            terminate(signalValue)
        }
        logger.info("received signal \(signalValue), cleaning up")
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
            logger.warning("cleanup did not finish within \(timeout)s, exiting")
            terminate(signalValue)
        }
    }

    private func terminate(_ signalValue: Int32) -> Never {
        // Never unlocked: the watchdog, a second signal and the finished shutdown must not run exit() at the same time.
        exitLock.lock()
        exit(128 + signalValue)
    }
}

enum SignalExit {
    private static let lock = NSLock()

    static func exit(_ signalValue: Int32) -> Never {
        // Never unlocked: two signal paths must not run exit() at the same time.
        lock.lock()
        KeyCommandGroups.shared.stopAll()
        Darwin.exit(128 + signalValue)
    }
}
