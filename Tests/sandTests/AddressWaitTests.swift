import Foundation
import Synchronization
import Testing
@testable import sand

/// Time that moves only when the wait sleeps or a fake `tart ip` says how long it took.
private final class AddressClock: Sendable {
    private let base = ContinuousClock.now
    private let offset = Mutex<Duration>(.zero)
    private let slept = Mutex<[Duration]>([])

    var elapsed: Duration { offset.withLock { $0 } }
    var sleeps: [Duration] { slept.withLock { $0 } }

    func advance(_ duration: Duration) {
        offset.withLock { $0 += duration }
    }

    var wait: AddressWait {
        AddressWait(
            now: { [self] in base + elapsed },
            sleep: { [self] duration in
                try Task.checkCancellation()
                slept.withLock { $0.append(duration) }
                advance(duration)
            }
        )
    }
}

private final class Lookups: Sendable {
    private let all = Mutex<[[String]]>([])

    var arguments: [[String]] { all.withLock { $0 } }

    func record(_ arguments: [String]) {
        all.withLock { $0.append(arguments) }
    }

    static func wait(_ arguments: [String]) -> Int {
        Int(arguments.last ?? "") ?? 0
    }
}

private final class Ended: Sendable {
    private let outcome = Mutex<Result<BootOutcome, Error>?>(nil)

    var result: Result<BootOutcome, Error>? { outcome.withLock { $0 } }

    func set(_ result: Result<BootOutcome, Error>) {
        outcome.withLock { $0 = result }
    }
}

private let softnet = Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: true)

@Suite(.removesTemporaryFolders)
struct AddressWaitTests {
    private struct Boot {
        let host = FakeVMHost(vmName: "lifecycle")
        let clock = AddressClock()
        let lookups = Lookups()
        let lines: LogLines

        init() throws {
            lines = try LogLines()
        }

        func lifecycle(run: Config.RunOptions = .default) -> VMLifecycle {
            let logger = Logger(label: "test", minimumLevel: .debug, sink: lines.sink)
            return makeLifecycle(host: host, control: RunnerControl(), run: run, logger: logger, addressWait: clock.wait)
        }

        // Each `tart ip` takes `took` of its own `--wait` on the fake clock before the fake answers.
        func lookupsTake(_ took: @escaping @Sendable (_ call: Int, _ wait: Int) -> Duration) {
            host.onTart("ip") { [lookups, clock] arguments in
                lookups.record(arguments)
                clock.advance(took(lookups.arguments.count, Lookups.wait(arguments)))
            }
        }

        // A boot run apart, so a test can act while it waits and see a boot that never ends as a failure, not a hang.
        func start(_ lifecycle: VMLifecycle, attachments: BootAttachments = BootAttachments()) -> (task: Task<Void, Never>, ended: Ended) {
            let ended = Ended()
            let task = Task { [host] in
                do {
                    ended.set(.success(try await lifecycle.boot(name: host.vmName, attachments: attachments)))
                } catch {
                    ended.set(.failure(error))
                }
            }
            return (task, ended)
        }
    }

    private static func blockUntilCancelled(_ call: Int) async throws -> ProcessResult {
        while true {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    @Test func anAddressThatComesAtOnceTakesOneLookupAndNoWait() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .zero }

        let outcome = try await boot.lifecycle().boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ready(_, let ip, _) = outcome else {
            Issue.record("expected a ready VM, got \(outcome)")
            return
        }
        #expect(ip == "10.0.0.2")
        #expect(boot.lookups.arguments == [["ip", "lifecycle", "--wait", "90"]])
        #expect(boot.clock.sleeps.isEmpty)
        #expect(boot.lines.count("[info] test wait up to 90s for the VM's IP address") == 1)
        #expect(boot.lines.count("has no IP address") == 0)
    }

    // In testing, a macOS guest on Softnet saw `tart ip --resolver agent` end after 21 to 34 seconds with this error,
    // and the next lookup had the address within a second.
    @Test func aLookupThatEndsEarlyIsAskedAgainWithTheTimeLeft() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { call, _ in call == 1 ? .seconds(30) : .milliseconds(400) }
        boot.host.failTart("ip", times: 1, stderr: "Error: RPC timed out before completing")

        let outcome = try await boot.lifecycle(run: softnet).boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ready = outcome else {
            Issue.record("expected a ready VM, got \(outcome)")
            return
        }
        #expect(boot.lookups.arguments == [
            ["ip", "lifecycle", "--resolver", "agent", "--wait", "120"],
            ["ip", "lifecycle", "--resolver", "agent", "--wait", "89"],
        ])
        #expect(boot.clock.sleeps == [AddressWait.pause])
        #expect(boot.lines.count("[info] test wait up to 120s for the VM's IP address from the guest agent") == 1)
        #expect(boot.lines.count("[info] test tart ip ended after 30s without an address, asking again: tart exited with code 1: Error: RPC timed out before completing") == 1)
    }

    @Test(arguments: [(Config.RunOptions.default, 90), (softnet, 120)])
    func anAddressThatNeverComesFailsTheBootOnceTheLimitHasPassed(run: Config.RunOptions, limit: Int) async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, wait in .seconds(wait) }
        boot.host.failTart("ip", times: 10, stderr: "no IP address found")

        let outcome = try await boot.lifecycle(run: run).boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ipNotReady = outcome else {
            Issue.record("expected the boot to fail for want of an address, got \(outcome)")
            return
        }
        #expect(boot.lookups.arguments.count == 1)
        #expect(boot.clock.elapsed == .seconds(limit))
        #expect(boot.lines.count("[warning] test VM lifecycle has no IP address after \(limit)s while Tart reported it running, so sand replaces it: tart exited with code 1: no IP address found") == 1)
        #expect(boot.lines.count("[warning]") == 1)
    }

    @Test func lookupsThatKeepEndingEarlyStillStopAtTheLimit() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, wait in .seconds(min(30, wait)) }
        boot.host.failTart("ip", times: 10, stderr: "Error: RPC timed out before completing")

        let outcome = try await boot.lifecycle(run: softnet).boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ipNotReady = outcome else {
            Issue.record("expected the boot to fail for want of an address, got \(outcome)")
            return
        }
        #expect(boot.lookups.arguments.map(Lookups.wait) == [120, 89, 58, 27])
        #expect(boot.clock.elapsed == .seconds(120))
        #expect(boot.lines.count("[warning] test VM lifecycle has no IP address after 120s") == 1)
    }

    @Test func aLookupThatKeepsFailingAtOnceGivesUpAfterThreeTries() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .milliseconds(200) }
        boot.host.failTart("ip", times: 10, stderr: "Error: the specified VM \"lifecycle\" does not exist")

        let outcome = try await boot.lifecycle().boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ipNotReady = outcome else {
            Issue.record("expected the boot to fail for want of an address, got \(outcome)")
            return
        }
        #expect(boot.lookups.arguments.map(Lookups.wait) == [90, 89, 88])
        #expect(boot.clock.sleeps == [AddressWait.pause, AddressWait.pause])
        #expect(boot.lines.count("asking again") == 2)
        #expect(boot.lines.count("[warning] test VM lifecycle has no IP address after 3s") == 1)
    }

    @Test func aSlowLookupBetweenQuickOnesStartsTheCountAgain() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { call, _ in call == 3 ? .seconds(20) : .zero }
        boot.host.failTart("ip", times: 4, stderr: "Error: RPC timed out before completing")

        let outcome = try await boot.lifecycle().boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ready = outcome else {
            Issue.record("expected a ready VM, got \(outcome)")
            return
        }
        #expect(boot.lookups.arguments.count == 5)
    }

    // In testing, a guest agent call that took longer than Tart's one second ended `tart ip` at once, and the next
    // lookup answered, so a guest that stays slow for a while must not count as one that never answers.
    @Test func lookupsThroughTheGuestAgentThatEndAtOnceAreAskedUntilTheLimit() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .milliseconds(200) }
        boot.host.failTart("ip", times: 20, stderr: "Error: RPC timed out before completing")

        let outcome = try await boot.lifecycle(run: softnet).boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ready(_, let ip, _) = outcome else {
            Issue.record("expected a ready VM, got \(outcome)")
            return
        }
        #expect(ip == "10.0.0.2")
        #expect(boot.lookups.arguments.count == 21)
        #expect(boot.lines.count("has no IP address") == 0)
    }

    @Test func onlyTheFirstAskAgainOfABootIsLoggedAtInfo() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .zero }
        boot.host.failTart("ip", times: 2, stderr: "Error: RPC timed out before completing")

        let outcome = try await boot.lifecycle(run: softnet).boot(name: boot.host.vmName, attachments: BootAttachments())

        guard case .ready = outcome else {
            Issue.record("expected a ready VM, got \(outcome)")
            return
        }
        #expect(boot.lines.count("[info] test tart ip ended after 0s without an address, asking again") == 1)
        #expect(boot.lines.count("[debug] test tart ip ended after 1s without an address, asking again") == 1)
    }

    @Test func aVMThatStopsDuringTheWaitFailsAtOnce() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .zero }
        boot.host.onIP(wait: 90, Self.blockUntilCancelled)
        let lifecycle = boot.lifecycle()
        let (task, ended) = boot.start(lifecycle)
        defer { task.cancel() }
        try await waitUntil("the lookup") { boot.lookups.arguments.count == 1 }

        try await lifecycle.tart.stop(name: boot.host.vmName)

        try await waitUntil("the boot to end") { ended.result != nil }
        guard case .success(.ipNotReady) = ended.result else {
            Issue.record("expected the boot to fail for want of an address, got \(String(describing: ended.result))")
            return
        }
        #expect(boot.lookups.arguments.count == 1)
        #expect(boot.clock.elapsed == .zero)
        #expect(boot.lines.count("scheduling restart: vmExitedBeforeIP") == 1)
        #expect(boot.lines.count("has no IP address") == 0)
    }

    @Test func aCancelDuringTheWaitEndsTheBootWithoutCountingAFailure() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .zero }
        // The lookup ends only after the wait on `tart run` has seen the cancel, so the boot must tell that cancel
        // apart from the VM ending.
        boot.host.onIP(wait: 90) { [host = boot.host] _ in
            while !(Task.isCancelled && host.runWaitCancelled(host.vmName)) {
                if Task.isCancelled {
                    await Task.yield()
                } else {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            }
            throw CancellationError()
        }
        let lifecycle = boot.lifecycle()
        await lifecycle.coordinator.activate(name: boot.host.vmName, started: false)
        let (task, ended) = boot.start(lifecycle)
        try await waitUntil("the lookup") { boot.lookups.arguments.count == 1 }

        task.cancel()

        try await waitUntil("the boot to end") { ended.result != nil }
        guard case .failure(let error) = ended.result, error is CancellationError else {
            Issue.record("expected the boot to end cancelled, got \(String(describing: ended.result))")
            return
        }
        #expect(boot.lookups.arguments.count == 1)
        #expect(boot.clock.sleeps.isEmpty)
        #expect(boot.lines.count("[warning]") == 0)
        #expect(!boot.host.isRunning(boot.host.vmName))
    }

    // With a disk attached, the boot logs how `tart run` ended only once the address wait is over, so a cancel of a
    // tool cache builder's boot logs it too.
    @Test func aCancelledBuilderBootStillLogsHowTartRunEnded() async throws {
        let boot = try Boot()
        defer { boot.lines.remove() }
        boot.lookupsTake { _, _ in .zero }
        boot.host.onIP(wait: 90) { [host = boot.host] _ in
            while !(Task.isCancelled && host.runWaitCancelled(host.vmName)) {
                if Task.isCancelled {
                    await Task.yield()
                } else {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            }
            throw CancellationError()
        }
        let lifecycle = boot.lifecycle()
        await lifecycle.coordinator.activate(name: boot.host.vmName, started: false)
        let (task, ended) = boot.start(lifecycle, attachments: BootAttachments(builderDisk: "/private/tmp/cache.new-x.img"))
        try await waitUntil("the lookup") { boot.lookups.arguments.count == 1 }
        #expect(boot.lines.count("tart run for \(boot.host.vmName) exited") == 0)

        task.cancel()

        try await waitUntil("the boot to end") { ended.result != nil }
        guard case .failure(let error) = ended.result, error is CancellationError else {
            Issue.record("expected the boot to end cancelled, got \(String(describing: ended.result))")
            return
        }
        try await waitUntil("the exit of tart run to be logged") { boot.lines.count("tart run for \(boot.host.vmName) exited") == 1 }
    }
}
