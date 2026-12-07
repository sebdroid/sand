import Foundation

actor VMShutdownCoordinator {
    private var activeName: String?
    private var started = true
    private var leftover = false
    private var leftoverHoldsJob: (@Sendable () async -> Bool)?
    private var sparingLeftovers = false
    private var cleanupTask: Task<Void, Never>?
    private var deregistration: (@Sendable () async -> Void)?
    private var deregistrationTask: Task<Void, Never>?
    private var stopDeadline: ContinuousClock.Instant?
    private let destroyer: VMDestroyer
    private let logger: Logger

    nonisolated var sshFiles: SSHFileStore? {
        destroyer.sshFiles
    }

    init(destroyer: VMDestroyer, logger: Logger) {
        self.destroyer = destroyer
        self.logger = logger
    }

    // A clone is activated before tart run, and until `starting()` there is nothing to stop. Unknown counts as started.
    func activate(name: String, started: Bool = true) {
        activeName = name
        self.started = started
        leftover = false
        leftoverHoldsJob = nil
        cleanupTask = nil
        deregistration = nil
        deregistrationTask = nil
        logger.info("shutdown coordinator activated for VM \(name)")
    }

    // A VM an earlier sand left, which a signal shutdown stops like any other. A restart for a reload leaves it to
    // the new process, which waits for its job the same way.
    func activateLeftover(name: String, holdsJob: @escaping @Sendable () async -> Bool = { false }, deregistration: @escaping @Sendable () async -> Void) {
        guard !sparingLeftovers else {
            return
        }
        activate(name: name)
        leftover = true
        leftoverHoldsJob = holdsJob
        self.deregistration = deregistration
    }

    // True while the active VM is a leftover whose runner may still hold a job.
    func leftoverMayHoldJob() async -> Bool {
        guard leftover, activeName != nil, let leftoverHoldsJob else {
            return false
        }
        return await leftoverHoldsJob()
    }

    // Once the wait for a leftover ends, so a later cleanup cannot act on its name.
    func deactivate() {
        guard cleanupTask == nil else {
            return
        }
        activeName = nil
        leftover = false
        leftoverHoldsJob = nil
        deregistration = nil
        deregistrationTask = nil
    }

    func spareLeftovers() {
        sparingLeftovers = true
        guard leftover, cleanupTask == nil else {
            return
        }
        logger.info("leaving leftover VM \(activeName ?? "?") to the restarted sand")
        deactivate()
    }

    func starting() {
        started = true
    }

    // Any cleanup from now on stops the VM by `deadline`, as far as tart stop's shortest limit allows.
    func stopVM(by deadline: ContinuousClock.Instant) {
        stopDeadline = deadline
    }

    func setDeregistration(_ action: @escaping @Sendable () async -> Void) {
        deregistration = action
    }

    // A stop's deregistration before the VM goes, which a leftover whose runner may hold a job waits out. Without a
    // suspension before deregister() reads the action, a leftover activated during this call is not deleted early.
    func deregisterEarly() async {
        if leftover, await leftoverMayHoldJob() {
            return
        }
        await deregister()
    }

    // Each attempt waits for the one before it, so an early attempt and the one after destroy never race on the same runner.
    func deregister() async {
        guard let deregistration else {
            return
        }
        let previous = deregistrationTask
        let task = Task {
            await previous?.value
            await deregistration()
        }
        deregistrationTask = task
        await task.value
    }

    func cleanup(reason: String? = nil) async {
        let reasonLabel = reason ?? "unspecified"
        if let cleanupTask {
            logger.debug("cleanup already started; waiting for it (reason: \(reasonLabel))")
            await cleanupTask.value
            return
        }
        guard let name = activeName else {
            logger.debug("cleanup skipped: no active VM (reason: \(reasonLabel))")
            return
        }
        logger.info("cleanup start for VM \(name) (reason: \(reasonLabel))")
        let task = Task { [destroyer, logger, started, stopDeadline] in
            _ = try? await destroyer.destroy(name: name, stop: started, stopTimeout: VMDestroyer.stopTimeout(by: stopDeadline))
            // tart run can take the VM's lock between destroy's stop and delete, so delete fails; once the lock is held a second stop reaches it.
            if (try? await destroyer.tart.isRunning(name: name)) == true {
                logger.warning("VM \(name) started while it was being destroyed; destroying it again")
                _ = try? await destroyer.destroy(name: name, stopTimeout: VMDestroyer.stopTimeout(by: stopDeadline))
            }
            await self.deregister()
        }
        cleanupTask = task
        await task.value
        logger.info("cleanup complete for VM \(name)")
        if cleanupTask == task {
            activeName = nil
            cleanupTask = nil
        }
    }
}
