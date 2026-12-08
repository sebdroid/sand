import Darwin
import Foundation

// A short boot of an image whose facts sand does not know yet, before a tool cache's build needs them: the macOS version
// of a macOS image, and which Linux a Linux image runs, which names its tool cache images. A clone with no shares and
// no disks, the facts step every boot runs, then the clone is stopped and deleted.
struct ImageFactsBoot: Sendable {
    static let prefix = "sand-facts-"

    let environment: ToolCacheBuildEnvironment
    // sand's tool cache state folder, which holds the lock each facts boot takes.
    let root: URL

    static func vmName(_ source: Config.VMSource) -> String {
        prefix + ToolCacheBuildSpec.sha256Hex(Data(source.resolvedSource.utf8)).prefix(12)
    }

    // Never throws: what the guest said is in the facts store, and nil means the boot learned nothing.
    @discardableResult
    func run(base: Config.RunnerConfig) async -> ImageFacts? {
        let logger = environment.logger
        let source = base.vm.source.resolvedSource
        guard let store = environment.facts else {
            return nil
        }
        let vm = Self.vmName(base.vm.source)
        guard let held = ImageFactsBootLock.acquire(root: root, vm: vm) else {
            logger.debug("system check boot of image \(source) skipped: another sand process boots \(vm) now")
            return nil
        }
        defer { held.release() }
        let started = ContinuousClock.now
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: environment.tart, logger: logger, sshFiles: environment.sshFiles), logger: logger)
        let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator, runnerCache: RunnerCache(facts: store))
        var failure: String?
        do {
            try await lifecycle.prepareSource(refresh: false)
            var attachments = try await lifecycle.cloneFresh(name: vm, deleteLeftover: true)
            attachments.mounts = []
            attachments.toolCaches = []
            switch try await lifecycle.boot(name: vm, attachments: attachments) {
            case .ready:
                break
            case .ipNotReady, .refusedBesideSuspendedBuilder:
                failure = "the VM did not come up: tart run ended before it was ready, or it got no IP address"
            case .sshNotReady:
                failure = "SSH to the VM did not answer"
            case .untrusted(let reason):
                failure = reason
            }
        } catch is CancellationError {
            failure = "it was stopped"
        } catch let refused as PullRefused {
            failure = refused.line
        } catch {
            failure = error.localizedDescription
        }
        await coordinator.cleanup(reason: "system check boot ended")
        let facts = ImageFactsStore.key(for: base.vm.source, detector: environment.guestDetector).flatMap { store.load($0) }
        let seconds = String(format: "%.0f", (ContinuousClock.now - started).seconds)
        let linux = environment.guestDetector.guest(for: base.vm) == .linux
        guard failure == nil, let facts, let system = linux ? facts.os : facts.macOS.map({ "macOS \($0)" }) else {
            logger.warning("system check boot of image \(source) failed: \(failure ?? (linux ? "the guest did not say which Linux it runs" : "the guest did not say its macOS version")) (\(seconds)s); the first VM that boots from this image reads its system instead")
            return nil
        }
        logger.info("system check boot of image \(source): \(system), sudo \(facts.sudo.map { $0 ? "yes" : "no" } ?? "unknown") (\(seconds)s)")
        return facts
    }
}

// One facts boot of an image at a time across sand processes, so no process stops another's VM, and a VM whose lock is
// free was left by a process that died.
final class ImageFactsBootLock: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private var released = false

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    static func directory(root: URL) -> URL {
        root.appendingPathComponent("facts", isDirectory: true)
    }

    // nil when another process holds it, or when the lock file cannot be made.
    static func acquire(root: URL, vm: String) -> ImageFactsBootLock? {
        let directory = directory(root: root)
        guard (try? StateFile.prepare(directory, privateParent: true)) != nil else {
            return nil
        }
        let descriptor = open(directory.appendingPathComponent(vm).path, O_RDWR | O_CREAT | O_CLOEXEC, StateFile.fileMode)
        guard descriptor >= 0 else {
            return nil
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return ImageFactsBootLock(descriptor: descriptor)
    }

    func release() {
        lock.withLock {
            guard !released else {
                return
            }
            released = true
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }
}
