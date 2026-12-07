import ArgumentParser
import Darwin
import Foundation
import Synchronization

// True for the first caller only. A class, because Swift 6.3 does not let a task's closure capture a local Mutex.
private final class FirstResult: Sendable {
    private let taken = Mutex(false)

    func take() -> Bool {
        taken.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}

// What a stop left: VMs that still run, such as one a killed sand left behind, and runners the state file still
// records, which the next start cleans up.
struct LeftBehind: Sendable, Equatable {
    var runningVMs: [String] = []
    var records: [String] = []

    var isEmpty: Bool {
        runningVMs.isEmpty && records.isEmpty
    }
}

// What the run loop serves and restarts. RunSetup is the real one.
protocol RunningSetup: Sendable {
    var reloadDrain: ReloadDrain { get }
    var holdsStateLock: Bool { get }
    // The keys the setup signs with and the values its script entries' VMs get, which a config change that needs no
    // reload replaces in place.
    var appKeys: GitHubAppKeys { get }
    var scriptInputs: ScriptInputs { get }
    // The parks of failed VMs, of which a new script secret loaded in place lifts its entry's.
    var parks: TypeParks? { get }
    // The tool cache build a reload settles before its drain.
    var reloadBuilds: ReloadBuilds? { get }
    func run() async throws
    // True when the stop cut off a job, or work that may have been one.
    func stop(_ work: Task<Void, Error>) async -> Bool
    // A restart for a reload. A leftover VM whose job a slot still waits for is left to the new process.
    func stopForRestart(_ work: Task<Void, Error>) async -> Bool
    func leftBehind() async -> LeftBehind
    func close()
}

extension RunningSetup {
    var parks: TypeParks? {
        nil
    }

    var reloadBuilds: ReloadBuilds? {
        nil
    }

    func stopForRestart(_ work: Task<Void, Error>) async -> Bool {
        await stop(work)
    }
}

@available(macOS 15.0, *)
extension RunSetup: RunningSetup {
    var reloadDrain: ReloadDrain {
        drain
    }

    var appKeys: GitHubAppKeys {
        keys
    }

    func stop(_ work: Task<Void, Error>) async -> Bool {
        await Run.stopRunners(work, slots: warmSlots, scheduler: scheduler, builds: toolCacheBuilds, logger: stopLogger)
    }

    func stopForRestart(_ work: Task<Void, Error>) async -> Bool {
        await Run.stopRunners(work, slots: warmSlots, scheduler: scheduler, builds: toolCacheBuilds, logger: stopLogger, sparingLeftovers: true)
    }

    // After the stop. A warm VM a killed sand left running is not this process's, so only a list finds it.
    func leftBehind() async -> LeftBehind {
        let records = await scheduler?.recordedVMs() ?? []
        let names = Set(runners.map(\.vmName) + records)
        let listed: [Tart.ListedVM]
        if let tart = runners.first?.tart {
            listed = (try? await tart.list()) ?? []
        } else {
            listed = await scheduler?.listedVMs() ?? []
        }
        let running = listed.filter { $0.running && names.contains($0.name) }.map(\.name)
        return LeftBehind(runningVMs: running.sorted(), records: records.sorted())
    }
}

// Whatever setup is served now, for the signal handler to stop. Each stop action returns whether it cut a job off,
// and a stop before anything is served cuts off the start.
actor CurrentRun {
    private var stopAction: (@Sendable () async -> Bool)?
    private var stopped = false
    private(set) var cutOffJobs = false

    func set(_ action: @escaping @Sendable () async -> Bool) {
        stopAction = action
    }

    // Starts work that a stop cancels and waits for, which counts as cut off. Nil once a stop has come, which then
    // ends the process, so that nothing starts that would outlive it.
    func start(_ body: @escaping @Sendable () async throws -> Void) -> Task<Void, Error>? {
        guard !stopped else {
            return nil
        }
        let work = Task { try await body() }
        stopAction = {
            work.cancel()
            _ = await work.result
            return true
        }
        return work
    }

    func stop() async {
        stopped = true
        cutOffJobs = await stopAction?() ?? true
    }
}

// sand run's work: serve a setup until it ends, a reload restarts it or a drain to stop ends it. A restart stops the
// runners as a signal shutdown does, gives the state file's lock back and replaces the process image; if that fails,
// it starts again in this process on the checked config. A drain to stop stops the runners the same way and then
// exits 0, whichever signal asked for it, or, unless sand runs from a terminal, waits to be stopped, since a
// supervisor such as launchd with KeepAlive would start it again. A stop signal after that also exits 0.
struct ServeLoop: Sendable {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let cleanupLimit: Duration = .seconds(45)

    let controller: ReloadController
    let makeSetup: @Sendable (Config, [String: Int]) async throws -> any RunningSetup
    let current: CurrentRun
    let replacer: ProcessReplacing
    let guardReplacement: @Sendable (() -> Int32) -> SignalHandler.ReplaceOutcome
    let waitForShutdown: @Sendable () async -> Void
    let launchPath: String?
    let arguments: [String]
    let environment: [String: String]
    let stateDirectory: URL
    // serve.lock's descriptor, which the new image of a reload keeps.
    var serveLock: Int32? = nil
    var cleanupLimit: Duration = ServeLoop.cleanupLimit
    var sleep: Sleep = { try await Task.sleep(for: $0) }
    let started: @Sendable (ConfigSnapshot) -> Void
    var exitsAfterStop: @Sendable () -> Bool = { isatty(STDIN_FILENO) == 1 && getppid() != 1 }
    var drainFinished: @Sendable () -> Void = {}
    // A sand that waits to be stopped serves nothing, so it gives serve.lock back and sand prepare may build.
    var releaseServeLock: @Sendable () -> Void = {}
    let logger: Logger

    private var stopRequest: StopRequest {
        StopRequest(directory: stateDirectory)
    }

    // From the SIGUSR1 handler, or for a SIGINT that the drain takes. The file goes first, so a sand that a reload's
    // restart starts in the next instant finds it.
    func requestStop(_ signal: StopSignal = .sigusr1) {
        do {
            try stopRequest.record(signal)
        } catch {
            logger.warning("drain to stop: cannot keep the request in \(stopRequest.url.path): \(fileErrorReason(error)); a sand started again before the drain ends would serve")
        }
        controller.drainToStop(signal: signal)
    }

    // From the SIGINT handler: the first one drains to a stop as SIGUSR1 does. False tells the handler to stop now,
    // for a second SIGINT or once the runners have ended.
    func interrupt() -> Bool {
        guard controller.takeInterrupt() else {
            return false
        }
        requestStop(.sigint)
        return true
    }

    // A request from a terminal is this run's own and ends with it, however it ends, or a sand that launchd starts
    // later would take it up and serve nothing. The signal handler calls this before it exits.
    func removeRequestFromTerminal() {
        if exitsAfterStop() {
            stopRequest.remove()
        }
    }

    // Before the SIGUSR1 handler is attached. A request an earlier sand kept stands for a sand that a supervisor or a
    // reload started, so a crash, a reboot or a restart of the job cannot put the host back into service. A sand
    // started from a terminal was started by hand, and serves.
    func takeLeftRequest(startedByReload: Bool) {
        let request = stopRequest
        guard request.exists else {
            return
        }
        guard startedByReload || !exitsAfterStop() else {
            request.remove()
            logger.info("drain to stop: removed the request an earlier sand left in \(request.url.path), since this sand was started from a terminal")
            return
        }
        logger.info("drain to stop: started by the request an earlier sand left in \(request.url.path); no new jobs, and sand serves again only once that file is deleted")
        // A SIGINT that came just before a reload replaced the process is still this process's own.
        controller.drainToStop(announced: true, signal: startedByReload ? request.signal ?? .sigusr1 : .sigusr1)
    }

    func run(config: Config, carriedRuns: [String: Int]) async throws {
        defer { removeRequestFromTerminal() }
        var config = config
        var carriedRuns = carriedRuns
        while true {
            let setup: any RunningSetup
            do {
                setup = try await makeSetup(config, carriedRuns)
            } catch {
                // A signal can stop a key command while the setup is made; the shutdown then ends the process.
                await waitForShutdown()
                throw error
            }
            // A drain to stop asked for before this setup began must keep its runners from booting at all.
            if controller.stopRequested {
                await setup.reloadDrain.begin(.stop)
            }
            let close = Self.closeOnce(setup)
            let work = Task { try await setup.run() }
            await current.set {
                let cutOff = await setup.stop(work)
                close()
                return cutOff
            }
            switch await controller.serve(drain: setup.reloadDrain, holdsStateLock: setup.holdsStateLock, keys: setup.appKeys, secrets: setup.scriptInputs, parks: setup.parks, builds: setup.reloadBuilds, work: work) {
            case .ended:
                let result = await work.result
                await current.set {
                    close()
                    return false
                }
                await waitForShutdown()
                close()
                try result.get()
                return
            case .stop(let workEnded):
                let result = workEnded ? await work.result : nil
                try await endDrainToStop(setup, close: close, work: work, result: result)
                return
            case .restart(let target):
                carriedRuns = await setup.reloadDrain.completedRuns()
                let (stopping, stopped) = await stop(setup, close: close, work: work, forRestart: true)
                if controller.stopRequested {
                    logger.info("drain to stop: \((controller.stopSignal ?? .sigusr1).rawValue) during the reload's restart; sand stops once its VMs have stopped, without restarting")
                    try await endStopped(setup, close: close, stopping: stopping, stopped: stopped, result: nil)
                    return
                }
                close()
                if let launchPath, replace(target, runs: carriedRuns, launchPath: launchPath) == .shutdownUnderway {
                    await waitForShutdown()
                    return
                }
                guard stopped else {
                    logger.error("the runners did not stop within \(DoctorJobs.describe(cleanupLimit)), so sand cannot start again in this process; exiting")
                    throw ExitCode(EXIT_FAILURE)
                }
                logger.warning("reload: started again in this process; \(launchPath ?? arguments.first ?? "sand") was not run")
                await controller.restarted(on: target.snapshot)
                started(target.snapshot)
                config = target.config
            }
        }
    }

    // A signal ends the process without returning here, so the stop action it runs closes the setup too, once its runners
    // have stopped.
    private static func closeOnce(_ setup: any RunningSetup) -> @Sendable () -> Void {
        let first = FirstResult()
        return {
            if first.take() {
                setup.close()
            }
        }
    }

    private func endDrainToStop(_ setup: any RunningSetup, close: @escaping @Sendable () -> Void, work: Task<Void, Error>, result: Result<Void, Error>?) async throws {
        let (stopping, stopped) = await stop(setup, close: close, work: work)
        try await endStopped(setup, close: close, stopping: stopping, stopped: stopped, result: result)
    }

    // Logs what the stop left and exits; or, unless sand runs from a terminal, waits to be stopped and keeps the request
    // for the next start. The lock goes back only once the runners have stopped, or in the foreground when sand gives up
    // on them and exits.
    private func endStopped(_ setup: any RunningSetup, close: @Sendable () -> Void, stopping: Task<Bool, Never>, stopped: Bool, result: Result<Void, Error>?) async throws {
        controller.drainEnded()
        let exits = exitsAfterStop()
        if exits {
            stopRequest.remove()
        }
        var stopped = stopped
        if !stopped {
            let then = exits ? "sand exits without them, and the next start cleans up what is left" : "sand keeps waiting for them"
            logger.error("drain to stop: incomplete; the runners did not stop within \(DoctorJobs.describe(cleanupLimit)); \(then)")
            if !exits {
                _ = await stopping.value
                stopped = true
            }
        }
        // A work that failed keeps its exit status.
        if stopped, result.map({ (try? $0.get()) != nil }) ?? true {
            drainFinished()
        }
        let left = stopped ? await setup.leftBehind() : LeftBehind()
        close()
        await current.set { false }
        await waitForShutdown()
        guard stopped else {
            throw ExitCode(EXIT_FAILURE)
        }
        logger.info("drain to stop: done; \(Self.describe(left)); \(exits ? "exiting" : "waiting to be stopped, since a supervisor would start sand again")")
        guard exits else {
            releaseServeLock()
            await controller.stayStopped()
            return
        }
        try result?.get()
    }

    static func describe(_ left: LeftBehind) -> String {
        guard !left.isEmpty else {
            return "the VMs are stopped"
        }
        var parts: [String] = []
        if !left.runningVMs.isEmpty {
            parts.append("VMs still run: \(left.runningVMs.joined(separator: ", ")), and may hold a job")
        }
        if !left.records.isEmpty {
            parts.append("the state file still records \(left.records.joined(separator: ", ")) for the next start")
        }
        return parts.joined(separator: "; ")
    }

    // False when the runners had not stopped within the limit, as the shutdown watchdog counts it. A signal shutdown
    // during the stop waits for this same stop.
    private func stop(_ setup: any RunningSetup, close: @escaping @Sendable () -> Void, work: Task<Void, Error>, forRestart: Bool = false) async -> (stopping: Task<Bool, Never>, stopped: Bool) {
        let stopping = Task { forRestart ? await setup.stopForRestart(work) : await setup.stop(work) }
        await current.set {
            let cutOff = await stopping.value
            close()
            return cutOff
        }
        let sleep = sleep
        let limit = cleanupLimit
        let sleeper = Task { try? await sleep(limit) }
        let first = FirstResult()
        let stopped = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            @Sendable func finish(_ value: Bool) {
                if first.take() {
                    continuation.resume(returning: value)
                }
            }
            Task {
                _ = await stopping.value
                finish(true)
            }
            Task {
                await sleeper.value
                finish(false)
            }
        }
        sleeper.cancel()
        return (stopping, stopped)
    }

    // Returns only when the image was not replaced.
    private func replace(_ target: ReloadTarget, runs: [String: Int], launchPath: String) -> SignalHandler.ReplaceOutcome? {
        let file: URL
        do {
            file = try ReloadCarry.write(target.snapshot, directory: stateDirectory)
        } catch {
            logger.error("cannot keep the checked config for the new process in \(stateDirectory.path): \(fileErrorReason(error))")
            return nil
        }
        let carry = ReloadCarry(file: file.path, sha256: target.snapshot.sha256, runs: runs, serveLock: serveLock)
        var environment = environment
        environment[ReloadCarry.variable] = carry.encoded()
        let replacer = replacer
        let arguments = arguments
        let inheriting = serveLock.map { [$0] } ?? []
        let outcome = guardReplacement {
            replacer.replace(path: launchPath, arguments: arguments, environment: environment, inheriting: inheriting)
        }
        if case .failed(let code) = outcome {
            carry.remove()
            logger.error("cannot restart with \(launchPath): \(String(cString: strerror(code)).lowercased())")
        }
        return outcome
    }
}
