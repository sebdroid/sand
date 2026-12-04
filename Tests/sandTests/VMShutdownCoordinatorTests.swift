import Foundation
import Testing
@testable import sand

private actor StopGate {
    private var stopStarted = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var deleted = false

    func enterStop() async {
        stopStarted = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters = []
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilStopStarted() async {
        if stopStarted {
            return
        }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func markDeleted() {
        deleted = true
    }
}

private struct GatedStopRunner: ProcessRunning {
    let gate: StopGate

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        switch arguments.first {
        case "stop":
            await gate.enterStop()
        case "delete":
            await gate.markDeleted()
        default:
            break
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

@Suite(.serialized)
struct VMShutdownCoordinatorTests {
    @Test func concurrentCleanupWaitsForInFlightDestroy() async throws {
        let gate = StopGate()
        let logger = Logger(label: "shutdown.test", minimumLevel: .critical)
        let logPath = FileManager.default.temporaryDirectory.appendingPathComponent("sand-shutdown-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: logPath) }
        let coordinator = VMShutdownCoordinator(
            destroyer: VMDestroyer(tart: makeTart(GatedStopRunner(gate: gate)), logger: logger),
            logger: Logger(label: "shutdown.test", minimumLevel: .debug, sink: try LogFileSink(path: logPath))
        )
        await coordinator.activate(name: "vm")
        let first = Task { await coordinator.cleanup(reason: "runner") }
        await gate.waitUntilStopStarted()
        let second = Task {
            await coordinator.cleanup(reason: "signal")
            return await gate.deleted
        }
        var log = ""
        for _ in 0..<1000 where !log.contains("cleanup already started") {
            try await Task.sleep(nanoseconds: 2_000_000)
            log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        }
        #expect(log.contains("cleanup already started"), "the second cleanup must start while the first is still destroying the VM")
        await gate.release()
        let deletedBeforeSecondReturned = await second.value
        await first.value
        #expect(deletedBeforeSecondReturned)
    }

    @Test func cleanupWithoutActiveVMIsNoop() async {
        let gate = StopGate()
        let logger = Logger(label: "shutdown.test", minimumLevel: .critical)
        let coordinator = VMShutdownCoordinator(
            destroyer: VMDestroyer(tart: makeTart(GatedStopRunner(gate: gate)), logger: logger),
            logger: logger
        )
        await coordinator.cleanup(reason: "signal")
        let deleted = await gate.deleted
        #expect(!deleted)
    }

    @Test func cleanupDeregistersAfterDestroyingVM() async {
        let gate = StopGate()
        let logger = Logger(label: "shutdown.test", minimumLevel: .critical)
        let coordinator = VMShutdownCoordinator(
            destroyer: VMDestroyer(tart: makeTart(GatedStopRunner(gate: gate)), logger: logger),
            logger: logger
        )
        let deletedAtDeregistration = DeregistrationProbe()
        await coordinator.activate(name: "vm")
        await coordinator.setDeregistration {
            await deletedAtDeregistration.record(await gate.deleted)
        }
        let cleanup = Task { await coordinator.cleanup(reason: "runner") }
        await gate.waitUntilStopStarted()
        await gate.release()
        await cleanup.value
        let observed = await deletedAtDeregistration.values
        #expect(observed == [true])
    }
}

private actor DeregistrationProbe {
    private(set) var values: [Bool] = []

    func record(_ value: Bool) {
        values.append(value)
    }
}
