import Foundation

struct VMDestroyer {
    static let stopLimit = 30
    static let shortestStopLimit = 5

    let tart: Tart
    let logger: Logger
    var sshFiles: SSHFileStore? = nil

    // The time tart stop gives the guest before it forces the VM off: the usual limit, or less so that the stop ends
    // by `deadline`, but never under the shortest.
    static func stopTimeout(by deadline: ContinuousClock.Instant?) -> Int {
        guard let deadline else {
            return stopLimit
        }
        let left = (deadline - .now).components.seconds
        return Int(min(Int64(stopLimit), max(Int64(shortestStopLimit), left)))
    }

    func destroy(name: String, stop: Bool = true, stopTimeout: Int = VMDestroyer.stopLimit) async throws {
        defer {
            sshFiles?.remove(vm: name)
        }
        if stop {
            logger.info("stop VM \(name)")
            do {
                try await tart.stop(name: name, timeout: stopTimeout)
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
