import Foundation

enum StopOutcome: Sendable, Equatable {
    case gone
    case busy(String)
    case retry(String)
}

// The one way an on-demand runner's registration is removed. GitHub answers 204 for any ID, so only the recorded ID,
// or IDs found under the exact recorded name, are ever deleted.
enum StopRule {
    static func apply(_ registration: RecordedRegistration, registrations: RunnerRegistrations) async -> StopOutcome {
        if registration.runnerId != nil {
            return await delete(registration, registrations: registrations)
        }
        return await deleteByName(registration, registrations: registrations)
    }

    static func describe(_ hold: Hold) -> String {
        switch hold.reason {
        case .rateLimited:
            return "rate limited until \(DoctorJobs.clockTime(hold.untilDate))"
        case .missingPermission(let message):
            return "held until \(DoctorJobs.clockTime(hold.untilDate)): \(message)"
        }
    }

    private static func delete(_ registration: RecordedRegistration, registrations: RunnerRegistrations) async -> StopOutcome {
        switch await registrations.delete(registration) {
        case .deleted:
            return .gone
        case .notFound:
            // The DELETE does not document a 404, so only a second "not found" for the same ID counts as gone.
            switch await registrations.check(registration) {
            case .gone:
                return .gone
            case .exists:
                return .retry("runner \(registration.runnerId ?? 0) answered 404 to its delete but is still listed")
            case .held(let hold):
                return .retry(describe(hold))
            case .failed(let message):
                return .retry(message)
            }
        case .busy(let message):
            return .busy(message)
        case .held(let hold):
            return .retry(describe(hold))
        case .failed(let message):
            return .retry(message)
        }
    }

    // Each runner found under the exact recorded name is deleted by its ID, and a 422 for any of them still means
    // busy: a token runner never reports its ID, so it can be found this way while it runs a job.
    private static func deleteByName(_ registration: RecordedRegistration, registrations: RunnerRegistrations) async -> StopOutcome {
        switch await registrations.find(registration) {
        case .none:
            return .gone
        case .held(let hold):
            return .retry(describe(hold))
        case .failed(let message):
            return .retry(message)
        case .found(let ids):
            for id in ids {
                let found = RecordedRegistration(
                    apiURL: registration.apiURL,
                    app: registration.app,
                    scope: registration.scope,
                    runnerName: registration.runnerName,
                    runnerId: id
                )
                let outcome = await delete(found, registrations: registrations)
                guard outcome == .gone else {
                    return outcome
                }
            }
            switch await registrations.find(registration) {
            case .none:
                return .gone
            case .found:
                return .retry("runner \(registration.runnerName) is still listed after its delete")
            case .held(let hold):
                return .retry(describe(hold))
            case .failed(let message):
                return .retry(message)
            }
        }
    }
}

// Warns from 6 hours on because that is GitHub's default job timeout.
struct BusyWait: Sendable {
    static let repeatEvery: Duration = .seconds(600)
    static let warnAfter: Duration = .seconds(6 * 3_600)
    static let warnEvery: Duration = .seconds(3_600)

    let runner: String
    let vm: String
    private var since: ContinuousClock.Instant?
    private var lastLine: ContinuousClock.Instant?
    private var lastWarning: ContinuousClock.Instant?
    private var last: StopOutcome?

    init(runner: String, vm: String) {
        self.runner = runner
        self.vm = vm
    }

    mutating func answered(_ outcome: StopOutcome, at now: ContinuousClock.Instant, logger: Logger) {
        let line: String
        switch outcome {
        case .gone:
            return
        case .busy(let message):
            line = "keeping VM \(vm) while GitHub says runner \(runner) is busy: \(message)"
        case .retry(let message):
            line = "keeping VM \(vm) while GitHub cannot be asked about runner \(runner): \(message)"
        }
        let repeated = switch (last, outcome) {
        case (.busy?, .busy), (.retry?, .retry): true
        default: false
        }
        logger.log(repeated ? .debug : .info, line)
        if since == nil {
            since = now
            lastLine = now
        }
        last = outcome
    }

    mutating func remind(at now: ContinuousClock.Instant, logger: Logger) {
        guard let since, let lastLine, let last else {
            return
        }
        let said: String
        let wayOut: String
        switch last {
        case .gone:
            return
        case .busy(let message):
            said = "GitHub last said it is busy: \(message)"
            wayOut = "this is expected when the job's workflow sets timeout-minutes above 6 hours, and if the job is stuck, tart delete \(vm) ends the wait"
        case .retry(let message):
            said = "GitHub could not be asked: \(message)"
            wayOut = "if the job is done or stuck, tart delete \(vm) ends the wait"
        }
        let waited = now - since
        let line = "still waiting for runner \(runner) in VM \(vm) (\(DoctorJobs.describe(waited))); \(said)"
        if waited >= Self.warnAfter, lastWarning.map({ now - $0 >= Self.warnEvery }) ?? true {
            lastWarning = now
            self.lastLine = now
            logger.warning("\(line); \(wayOut)")
        } else if now - lastLine >= Self.repeatEvery {
            self.lastLine = now
            logger.info(line)
        }
    }
}

struct VMTeardown: Sendable {
    let tart: Tart
    let logger: Logger
    var sshFiles: SSHFileStore? = nil
    var runnerTrees: RunnerTreeFiles? = nil

    // VMDestroyer can fail silently between its stop and delete, so only a list without the name proves the VM is gone.
    // A VM that is not listed, such as one whose clone failed, gets no stop or delete.
    func destroy(_ name: String, stopTimeout: Int = VMDestroyer.stopLimit) async -> Bool {
        defer {
            sshFiles?.remove(vm: name)
        }
        if let listed = try? await tart.list(), !listed.contains(where: { $0.name == name }) {
            runnerTrees?.remove(vm: name)
            return true
        }
        do {
            try await VMDestroyer(tart: tart, logger: logger, runnerTrees: runnerTrees).destroy(name: name, stopTimeout: stopTimeout)
        } catch {
            logger.warning("teardown of VM \(name) failed: \(String(describing: error))")
        }
        do {
            return try await !tart.list().contains { $0.name == name }
        } catch {
            logger.warning("cannot list VMs to confirm \(name) is gone: \(String(describing: error))")
            return false
        }
    }

    // Unknown counts as running, so a VM sand cannot see is never taken for gone.
    func isRunning(_ name: String) async -> Bool {
        guard let vms = try? await tart.list() else {
            return true
        }
        return vms.first { $0.name == name }?.running ?? false
    }
}
