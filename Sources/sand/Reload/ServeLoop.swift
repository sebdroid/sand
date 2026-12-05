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

// What the run loop serves and restarts. RunSetup is the real one.
protocol RunningSetup: Sendable {
    var reloadDrain: ReloadDrain { get }
    var holdsStateLock: Bool { get }
    func run() async throws
    func stop(_ work: Task<Void, Error>) async
    // A restart for a reload. A leftover VM whose job a slot still waits for is left to the new process.
    func stopForRestart(_ work: Task<Void, Error>) async
    func close()
}

extension RunningSetup {
    func stopForRestart(_ work: Task<Void, Error>) async {
        await stop(work)
    }
}

@available(macOS 15.0, *)
extension RunSetup: RunningSetup {
    var reloadDrain: ReloadDrain {
        drain
    }

    func stop(_ work: Task<Void, Error>) async {
        await Run.stopRunners(work, controls: controls, coordinators: coordinators, scheduler: scheduler)
    }

    func stopForRestart(_ work: Task<Void, Error>) async {
        await Run.stopRunners(work, controls: controls, coordinators: coordinators, scheduler: scheduler, sparingLeftovers: true)
    }
}

// Whatever setup is served now, for the signal handler to stop.
actor CurrentRun {
    private var stopAction: (@Sendable () async -> Void)?

    func set(_ action: @escaping @Sendable () async -> Void) {
        stopAction = action
    }

    func stop() async {
        await stopAction?()
    }
}

// sand run's work: serve a setup until it ends or a reload restarts it. A restart stops the runners as a signal
// shutdown does, gives the state file's lock back and replaces the process image; if that fails, it starts again
// in this process on the checked config.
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
    var cleanupLimit: Duration = ServeLoop.cleanupLimit
    var sleep: Sleep = { try await Task.sleep(for: $0) }
    let started: @Sendable (ConfigSnapshot) -> Void
    let logger: Logger

    func run(config: Config, carriedRuns: [String: Int]) async throws {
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
            let work = Task { try await setup.run() }
            await current.set { await setup.stop(work) }
            switch await controller.serve(drain: setup.reloadDrain, holdsStateLock: setup.holdsStateLock, work: work) {
            case .ended:
                let result = await work.result
                await waitForShutdown()
                try result.get()
                return
            case .restart(let target):
                carriedRuns = await setup.reloadDrain.completedRuns()
                let stopped = await stop(setup, work: work)
                setup.close()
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

    // False when the runners had not stopped within the limit, as the shutdown watchdog counts it.
    private func stop(_ setup: any RunningSetup, work: Task<Void, Error>) async -> Bool {
        let stopping = Task { await setup.stopForRestart(work) }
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
                await stopping.value
                finish(true)
            }
            Task {
                await sleeper.value
                finish(false)
            }
        }
        sleeper.cancel()
        return stopped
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
        let carry = ReloadCarry(file: file.path, sha256: target.snapshot.sha256, runs: runs)
        var environment = environment
        environment[ReloadCarry.variable] = carry.encoded()
        let replacer = replacer
        let arguments = arguments
        let outcome = guardReplacement {
            replacer.replace(path: launchPath, arguments: arguments, environment: environment)
        }
        if case .failed(let code) = outcome {
            carry.remove()
            logger.error("cannot restart with \(launchPath): \(String(cString: strerror(code)).lowercased())")
        }
        return outcome
    }
}
