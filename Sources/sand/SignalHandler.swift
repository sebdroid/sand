import Darwin
import Foundation

// A signal stops now: the shutdown runs within the timeout, and one more signal during it exits at once. The drain
// signal goes to the drain first while one is attached, and the quit signal exits at once without the shutdown. A stop
// that cut nothing off exits 0: one whose shutdown finished and found no job, or one after a finished drain to a stop.
final class SignalHandler: @unchecked Sendable {
    enum ReplaceOutcome: Equatable {
        case shutdownUnderway
        case failed(Int32)
    }

    private let lock = NSLock()
    private var shutdownTask: Task<Void, Never>?
    private var replacing = false
    private var finished = false
    private var pendingSignals: [Int32] = []
    private var drainSignal: Int32?
    private var drain: (@Sendable () -> Bool)?
    private var beforeExit: (@Sendable () -> Void)?
    private let signals: [Int32]
    private let quitSignal: Int32?
    private let shutdown: @Sendable () async -> Void
    private let cutOffJobs: @Sendable () async -> Bool
    private let logger: Logger
    private let timeout: TimeInterval
    private let keyCommands: KeyCommandGroups
    private let runningVMs: @Sendable () -> [String]
    private var sources: [DispatchSourceSignal] = []

    init(
        signals: [Int32],
        quit quitSignal: Int32? = nil,
        logger: Logger,
        timeout: TimeInterval,
        keyCommands: KeyCommandGroups = .shared,
        runningVMs: @escaping @Sendable () -> [String] = { [] },
        cutOffJobs: @escaping @Sendable () async -> Bool = { true },
        shutdown: @escaping @Sendable () async -> Void
    ) {
        self.signals = signals + [quitSignal].compactMap { $0 }
        self.quitSignal = quitSignal
        self.keyCommands = keyCommands
        self.runningVMs = runningVMs
        self.shutdown = shutdown
        self.cutOffJobs = cutOffJobs
        self.logger = logger
        self.timeout = timeout
        for signalValue in self.signals {
            signal(signalValue, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalValue, queue: DispatchQueue.global())
            source.setEventHandler { [weak self, weak source] in
                guard let self else {
                    return
                }
                for _ in 0..<self.count(signalValue, events: source?.data ?? 1) {
                    self.handle(signalValue)
                }
            }
            source.resume()
            sources.append(source)
        }
    }

    // While no stop has begun, the signal goes to `drain`, which returns false when this one should stop now instead.
    func attachDrain(on signalValue: Int32, _ drain: @escaping @Sendable () -> Bool) {
        lock.withLock {
            drainSignal = signalValue
            self.drain = drain
        }
    }

    // Ignored once a signal's stop has begun, which may still cut jobs off and so decides the exit itself.
    func drainFinished() {
        lock.withLock {
            if shutdownTask == nil {
                finished = true
            }
        }
    }

    // Runs just before any exit this handler makes, the quit's included.
    func atExit(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { beforeExit = action }
    }

    // The signals a replacement under way has kept, or nil when none is under way. For tests.
    var deferred: [Int32]? {
        lock.withLock { replacing ? pendingSignals : nil }
    }

    // Signals that come before the handler runs make one event. Two quick SIGINTs still count as two, so that the
    // second stops now, but two of another signal that come together, such as from a supervisor and a script, still
    // clean up once.
    func count(_ signalValue: Int32, events: UInt) -> Int {
        let isDrainSignal = lock.withLock { signalValue == drainSignal }
        return isDrainSignal && events > 1 ? 2 : 1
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
        let (early, beforeExit) = lock.withLock { (pendingSignals, self.beforeExit) }
        if let quitSignal, early.contains(quitSignal) {
            logQuit(quitSignal)
            beforeExit?()
            SignalExit.exitHoldingLock(128 + quitSignal, keyCommandGrace: 0)
        }
        if let first = early.first {
            beforeExit?()
            SignalExit.exitHoldingLock(128 + first)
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
        let pending = lock.withLock { () -> [Int32] in
            replacing = false
            defer { pendingSignals = [] }
            return pendingSignals
        }
        for signalValue in pending {
            handle(signalValue)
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
            pendingSignals.append(signalValue)
            return true
        }
        guard !deferred else {
            return
        }
        if signalValue == quitSignal {
            logQuit(signalValue)
            terminate(signalValue, keyCommandGrace: 0)
        }
        let drain = lock.withLock { shutdownTask == nil && signalValue == drainSignal ? self.drain : nil }
        if let drain, drain() {
            return
        }
        let (shutdown, cutOffJobs, logger) = (shutdown, cutOffJobs, logger)
        let isFirst = lock.withLock {
            guard shutdownTask == nil else {
                return false
            }
            shutdownTask = Task {
                await shutdown()
                let clean = await !cutOffJobs()
                if clean, !lock.withLock({ finished }) {
                    logger.info("the stop cut off no job; exiting 0")
                }
                terminate(signalValue, clean: clean)
            }
            return true
        }
        guard isFirst else {
            logger.warning("received signal \(signalValue) again, exiting without finishing cleanup")
            terminate(signalValue)
        }
        if lock.withLock({ finished }) {
            logger.info("received signal \(signalValue) after the drain to stop finished; exiting 0")
        } else {
            logger.info("received signal \(signalValue), cleaning up")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
            logger.warning("cleanup did not finish within \(timeout)s, exiting")
            terminate(signalValue)
        }
    }

    // The VMs go on, as after a kill, so the line names them for whoever starts sand next.
    private func logQuit(_ signalValue: Int32) {
        let vms = runningVMs()
        let left = vms.isEmpty ? "no VM is running" : "VMs left running: \(vms.joined(separator: ", ")); the next start deals with them"
        logger.warning("received signal \(signalValue), exiting at once without cleanup; \(left)")
    }

    private func terminate(_ signalValue: Int32, clean: Bool = false, keyCommandGrace: TimeInterval = PrivateKeyCommand.defaultKillGrace) -> Never {
        let (beforeExit, finished) = lock.withLock { (self.beforeExit, self.finished) }
        let code = (clean || finished) && signalValue != quitSignal ? 0 : 128 + signalValue
        SignalExit.exit(code, keyCommandGrace: keyCommandGrace, before: beforeExit ?? {})
    }
}

enum SignalExit {
    // Taken for good by an exit, so two signal paths never run exit() at the same time, and held by a process
    // replacement while it runs.
    static let lock = NSLock()

    static func exit(_ code: Int32, keyCommandGrace: TimeInterval = PrivateKeyCommand.defaultKillGrace, before: () -> Void = {}) -> Never {
        lock.lock()
        before()
        exitHoldingLock(code, keyCommandGrace: keyCommandGrace)
    }

    // A key command runs in its own process group, which no signal to sand reaches, so it is stopped here, or it would
    // outlive sand.
    static func exitHoldingLock(_ code: Int32, keyCommandGrace: TimeInterval = PrivateKeyCommand.defaultKillGrace) -> Never {
        KeyCommandGroups.shared.stopAllForExit(grace: keyCommandGrace)
        Darwin.exit(code)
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
