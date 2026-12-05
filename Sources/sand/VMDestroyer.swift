import Foundation

struct VMDestroyer {
    let tart: Tart
    let logger: Logger
    var sshFiles: SSHFileStore? = nil

    func destroy(name: String, stop: Bool = true) async throws {
        defer {
            sshFiles?.remove(vm: name)
        }
        if stop {
            logger.info("stop VM \(name)")
            do {
                try await tart.stop(name: name, timeout: 30)
            } catch {
                logger.warning("failed to stop VM \(name): \(String(describing: error))")
            }
        }
        logger.info("delete VM \(name)")
        do {
            try await tart.delete(name: name)
        } catch {
            logger.warning("failed to delete VM \(name): \(String(describing: error))")
            if (try? await tart.status(name: name)) == .missing {
                return
            }
            throw error
        }
    }
}
