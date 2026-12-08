import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunBudgetTests {
    private static let exitsZero = ProcessResult(stdout: "", stderr: "", exitCode: 0)

    @Test func aClaimGivenBackLeavesTheRunForAnotherLoop() async {
        let budget = RunBudget(limit: 1)
        #expect(await budget.claim())
        #expect(await !budget.claim())
        await budget.finish(counted: false)
        #expect(await budget.hasRoom)
        #expect(await budget.finished == 0)
        #expect(await budget.claim())
        await budget.finish(counted: true)
        #expect(await budget.finished == 1)
        #expect(await !budget.hasRoom)
        #expect(RunBudget.key(runnerType: "agent") == "runnerType agent")
    }

    @Test func aWaitForTheLastRunEndsWhenItIsClaimedAndOnAStop() async throws {
        let budget = RunBudget(limit: 2, finished: 1)
        let spent = Latch()
        let waiter = Task {
            try await budget.waitUntilSpent()
            spent.open()
        }
        let stopped = Task { try await budget.waitUntilSpent() }
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(!spent.isOpen)

        #expect(await budget.claim())
        try await waiter.value
        #expect(spent.isOpen)
        await budget.finish(counted: true)
        try await budget.waitUntilSpent()
    }

    @Test func twoLoopsSharingABudgetOfFiveStartExactlyFiveRuns() async throws {
        let budget = RunBudget(limit: 5)
        let first = try ScriptLoop(stopAfter: 5, ends: Self.exitsZero, budget: budget, vmName: "pool-1")
        let second = try ScriptLoop(stopAfter: 5, ends: Self.exitsZero, budget: budget, vmName: "pool-2")

        async let one: Void = first.runner.run()
        async let two: Void = second.runner.run()
        _ = try await (one, two)

        #expect(first.host.callCount("tart clone") + second.host.callCount("tart clone") == 5)
        #expect(await budget.finished == 5)
    }

    @Test func runsCarriedFromBeforeAReloadLeaveTheRest() async throws {
        let budget = RunBudget(limit: 5, finished: 3)
        let loop = try ScriptLoop(stopAfter: 5, ends: Self.exitsZero, budget: budget)

        try await loop.runner.run()

        #expect(loop.host.callCount("tart clone") == 2)
        #expect(await budget.finished == 5)
    }

    @Test func aRunEndedByTheDrainCommandGivesItsClaimBack() async throws {
        let budget = RunBudget(limit: 1)
        let loop = try ScriptLoop(stopAfter: 1, budget: budget)
        loop.drainCommand.stops([true])
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("the drain command") { await loop.handle.scriptDrained }
        script.end(exitCode: 0)
        try await loop.phase(.parked)

        #expect(await budget.finished == 0)
        #expect(await budget.hasRoom)
        task.cancel()
        _ = await task.result
    }

    @Test func theLoopThatFindsNoRunLeftEndsAtOnceAndFreesItsMacOSSlot() async throws {
        let budget = RunBudget(limit: 1)
        let slots = MacOSSlots(warmReservations: [])
        let loops = [
            try ScriptLoop(stopAfter: 1, budget: budget, slots: slots, vmName: "pool-1"),
            try ScriptLoop(stopAfter: 1, budget: budget, slots: slots, vmName: "pool-2"),
        ]
        let ended = [Latch(), Latch()]
        let tasks = zip(loops, ended).map { loop, latch in
            Task {
                try? await loop.runner.run()
                latch.open()
            }
        }

        try await waitUntil("one loop to end") { ended.contains { $0.isOpen } }
        let running = try #require(ended.firstIndex { !$0.isOpen })
        try await waitUntil("its script") { loops[running].sessions.count == 1 }
        try await waitUntil("the other slot to be free") { await slots.holders().count == 1 }
        #expect(loops[1 - running].host.callCount("tart clone") == 0)

        try await loops[running].sessions.session(1).end(exitCode: 0)
        try await waitUntil("the last loop to end") { ended.allSatisfy(\.isOpen) }
        #expect(await budget.finished == 1)
        #expect(await slots.holders().isEmpty)
        tasks.forEach { $0.cancel() }
    }
}
