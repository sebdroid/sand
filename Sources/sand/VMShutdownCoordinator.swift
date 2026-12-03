import Foundation

actor VMShutdownCoordinator {
    private var activeName: String?
    private var cleanupTask: Task<Void, Never>?
    private var deregistration: (@Sendable () async -> Void)?
    private var deregistrationTask: Task<Void, Never>?
    private let destroyer: VMDestroyer
    private let logger: Logger

    init(destroyer: VMDestroyer, logger: Logger) {
        self.destroyer = destroyer
        self.logger = logger
    }

    func activate(name: String) {
        activeName = name
        cleanupTask = nil
        deregistration = nil
        deregistrationTask = nil
        logger.info("shutdown coordinator activated for VM \(name)")
    }

    func setDeregistration(_ action: @escaping @Sendable () async -> Void) {
        deregistration = action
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
        let task = Task { [destroyer] in
            _ = try? await destroyer.destroy(name: name)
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
