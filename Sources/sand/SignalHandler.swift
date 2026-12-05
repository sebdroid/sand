import Darwin
import Foundation

final class SignalHandler: @unchecked Sendable {
    enum ReplaceOutcome: Equatable {
        case shutdownUnderway
        case failed(Int32)
    }

    private let lock = NSLock()
    private var shutdownTask: Task<Void, Never>?
    private var replacing = false
    private var pendingSignal: Int32?
    private let signals: [Int32]
    private let shutdown: @Sendable () async -> Void
    private let logger: Logger
    private let timeout: TimeInterval
    private let keyCommands: KeyCommandGroups
    private var sources: [DispatchSourceSignal] = []

    init(signals: [Int32], logger: Logger, timeout: TimeInterval, keyCommands: KeyCommandGroups = .shared, shutdown: @escaping @Sendable () async -> Void) {
        self.signals = signals
        self.keyCommands = keyCommands
        self.shutdown = shutdown
        self.logger = logger
        self.timeout = timeout
        for signalValue in signals {
            signal(signalValue, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
            source.setEventHandler { [weak self] in
                self?.handle(signalValue)
            }
            source.resume()
            sources.append(source)
        }
    }

    // Replaces the process image unless a signal shutdown has begun, which then ends the process itself. Nothing runs
    // by now, so the signals get their default action for the last instant, and a signal that came just before
    // that ends the process as a shutdown would. Returns only when the image was not replaced.
    func replaceProcess(_ replace: () -> Int32) -> ReplaceOutcome {
        let proceed = lock.withLock { () -> Bool in
            guard shutdownTask == nil else {
                return false
            }
            replacing = true
            return true
        }
        guard proceed else {
            return .shutdownUnderway
        }
        SignalExit.lock.lock()
        for signalValue in signals {
            signal(signalValue, SIG_DFL)
        }
        if let pending = lock.withLock({ pendingSignal }) {
            SignalExit.exitHoldingLock(pending)
        }
        // A key command still running, such as a reload after a 401, would outlive the image as a child nobody waits for.
        keyCommands.stopAll()
        fflush(stdout)
        fflush(stderr)
        let error = replace()
        keyCommands.reopen()
        for signalValue in signals {
            signal(signalValue, SIG_IGN)
        }
        SignalExit.lock.unlock()
        let pending = lock.withLock { () -> Int32? in
            replacing = false
            defer { pendingSignal = nil }
            return pendingSignal
        }
        if let pending {
            handle(pending)
        }
        return .failed(error)
    }

    // After a signal the shutdown task ends the process; returning here would let the command exit before cleanup finishes.
    func waitForShutdown() async {
        let task = lock.withLock { shutdownTask }
        await task?.value
    }

    private func handle(_ signalValue: Int32) {
        let deferred = lock.withLock { () -> Bool in
            guard replacing else {
                return false
            }
            pendingSignal = pendingSignal ?? signalValue
            return true
        }
        guard !deferred else {
            return
        }
        let shutdown = shutdown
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
        SignalExit.exit(signalValue)
    }
}

enum SignalExit {
    // Taken for good by an exit, so two signal paths never run exit() at the same time, and held by a process
    // replacement while it runs.
    static let lock = NSLock()

    static func exit(_ signalValue: Int32) -> Never {
        lock.lock()
        exitHoldingLock(signalValue)
    }

    static func exitHoldingLock(_ signalValue: Int32) -> Never {
        KeyCommandGroups.shared.stopAll()
        Darwin.exit(128 + signalValue)
    }
}

// SIGHUP asks sand run to reload and SIGUSR1 to drain to a stop. Each is ignored from the start, so one that comes
// before its handler is attached is kept for it instead of ending sand: kqueue records a signal even while it is
// ignored, and Foundation's Process gives every child the default actions back.
final class PendingSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var pending = 0
    private let source: DispatchSourceSignal

    init(_ signalValue: Int32) {
        signal(signalValue, SIG_IGN)
        source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
        source.setEventHandler { [weak self] in
            self?.received()
        }
        source.resume()
    }

    func attach(_ handler: @escaping @Sendable () -> Void) {
        let pending = lock.withLock { () -> Int in
            self.handler = handler
            defer { self.pending = 0 }
            return self.pending
        }
        for _ in 0..<pending {
            handler()
        }
    }

    private func received() {
        let handler = lock.withLock { () -> (@Sendable () -> Void)? in
            if self.handler == nil {
                pending += 1
            }
            return self.handler
        }
        handler?()
    }
}
