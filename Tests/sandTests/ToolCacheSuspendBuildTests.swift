import Foundation
import Testing
@testable import sand

/// A build of sand run that may be suspended: the rig's builder answers the order of a suspend and a resume, the
/// order's pauses move a clock of their own, and the build's running time is counted on a clock the test moves.
final class SuspendBuild: Sendable {
    static let epoch: Double = 1_800_000_000
    static let proven = ToolCacheSuspension.Proven(
        cycles: 2, suspendSeconds: [12], resumeSeconds: [6], answeredSeconds: [5], clockSetSeconds: [40], addressChanged: false, fallbackRenewal: false, shareRemounted: false
    )

    let rig: CycleRig
    let order = Box(Duration.zero)
    let ahead = Box(Duration.zero)
    let start = ContinuousClock.now
    let store: ToolCacheSuspension.Store
    let key = ToolCacheSuspension.Key(hostOSBuild: ToolCacheDisk.systemOSBuild, tartVersion: "2.42.0", sandVersion: "test", platform: .macos, network: .nat, daemon: false)
    let shareReads = Box<[String]>([])
    // The check value the builder holds, in place of its build record's.
    let checkValue = Box<(@Sendable () -> String)?>(nil)

    init(_ rig: CycleRig, verdict: ToolCacheSuspension.Verdict = .proven) {
        self.rig = rig
        store = ToolCacheSuspension.Store(path: rig.root.appendingPathComponent("suspend.json"))
        switch verdict {
        case .proven:
            store.record(.init(key: key, proven: Self.proven, unavailable: nil, at: Date()))
        case .unavailable(let reason):
            store.markUnavailable(key, reason: reason, now: Date())
        case .unknown:
            break
        }
        let files = rig.files
        let order = order
        let reads = shareReads
        let held = checkValue
        @Sendable func check() -> String {
            held.get?().trimmingCharacters(in: .whitespacesAndNewlines) ?? ToolCacheBuildRecord.read(files.buildRecord)?.shareCheck ?? ""
        }
        rig.host.onExecCommand("in/share-check") { _, _ in
            succeeded("\(check())\n\(Int(Self.epoch + order.get.seconds) - 40)\n")
        }
        rig.host.onExecCommand("sand-tool-cache-build/share-check") { _, _ in
            let next = reads.get.first
            reads.update { if !$0.isEmpty { $0.removeFirst() } }
            return succeeded(next ?? "\(check())\n")
        }
        rig.host.onExecCommand("ps -A -o pgid") { _, _ in succeeded("stopped 2\n") }
        rig.host.onStart(" -s ") { _ in
            ProcessHandle(waitAsync: { succeeded(String(format: "%.3f\n", Self.epoch + order.get.seconds)) }, terminate: {})
        }
    }

    var setup: ToolCacheSuspension.Setup {
        var timing = ToolCacheSuspension.Timing()
        let order = order
        timing.clock = { [start] in start + order.get }
        timing.sleep = { duration in
            order.update { $0 += duration }
            await Task.yield()
        }
        timing.macClock = { Self.epoch + order.get.seconds }
        return ToolCacheSuspension.Setup(
            store: store, host: ToolCacheSuspension.Host(processRunner: rig.host, hostOSBuild: ToolCacheDisk.systemOSBuild, sandVersion: "test", daemon: false, tartVersion: "2.42.0"),
            timing: timing, tartHome: rig.tartHome
        )
    }

    func environment(limits: ToolCacheLimits = ToolCacheLimits()) -> ToolCacheBuildEnvironment {
        var environment = rig.environment(limits: limits)
        environment.suspension = setup
        environment.clock = { [start, ahead] in start + ahead.get }
        return environment
    }

    func cycle(_ control: ToolCacheSuspendControl?) -> ToolCacheBuildCycle {
        ToolCacheBuildCycle(target: rig.target, environment: environment(), control: control)
    }

    var record: ToolCacheBuildRecord? {
        ToolCacheBuildRecord.read(rig.files.buildRecord)
    }

    /// The first tool step runs until the gate opens.
    func holdFirstTool() -> (reached: Box<Bool>, gate: Box<Bool>) {
        let reached = Box(false)
        let gate = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            if call == 1 {
                reached.set(true)
                while !gate.get {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            return succeeded("SAND_TCB installed Tool 1.0 4\n")
        } }
        return (reached, gate)
    }

    /// Waits for a build the test expects to end while its first tool is held. One that goes on instead is let through
    /// and stopped, so the test fails rather than waiting for it for ever.
    func ended(_ task: Task<ToolCacheLock, Error>, gate: Box<Bool>, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let done = Box(false)
        let watcher = Task {
            _ = try? await task.value
            done.set(true)
        }
        defer { watcher.cancel() }
        guard try await eventually({ done.get }) else {
            Issue.record("the build went on", sourceLocation: sourceLocation)
            gate.set(true)
            task.cancel()
            throw CancellationError()
        }
    }

    func build(_ control: ToolCacheSuspendControl?) -> Task<ToolCacheLock, Error> {
        let cycle = cycle(control)
        let base = rig.base
        return Task {
            let prepared = try await cycle.prepare(previous: nil)
            return try await cycle.build(prepared, base: base, slot: "in a free macOS slot")
        }
    }
}

private func job(_ id: Int) -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci", labels: ["self-hosted", "macos-27"], runnerGroupId: nil,
        runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

private func isSuspended(_ answer: ToolCacheSuspendControl.Answer) -> Bool {
    if case .suspended = answer {
        return true
    }
    return false
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct ToolCacheSuspendBuildTests {
    // MARK: Who may be suspended

    @Test func aBuilderOfAProvenKeyBootsSuspendableWithOneShareOnTheDefaultTag() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)

        _ = try await build.build(ToolCacheSuspendControl()).value

        let run = try #require(rig.host.runArguments(rig.builderVM))
        #expect(run.contains("--suspendable"))
        #expect(run.filter { $0 == "--dir" }.count == 1)
        #expect(!run.contains { $0.contains("tag=") })
    }

    @Test func aBuildOfSandPrepareOrOfAKeyNotProvenBootsAsBefore() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        _ = try await build.build(ToolCacheSuspendControl()).value
        #expect(rig.host.runArguments(rig.builderVM)?.contains("--suspendable") == false)

        let prepare = try CycleRig()
        _ = try await SuspendBuild(prepare).build(nil).value
        #expect(prepare.host.runArguments(prepare.builderVM)?.contains("--suspendable") == false)
    }

    enum Blocked: String, CaseIterable, Sendable {
        case notProven
        case unavailable
        case noSudo
        case beforePrepare
    }

    @Test(arguments: Blocked.allCases)
    func aBuildThatCannotBeSuspendedNowSaysWhy(blocked: Blocked) async throws {
        let rig = try CycleRig()
        let verdict: ToolCacheSuspension.Verdict = switch blocked {
        case .notProven: .unknown
        case .unavailable: .unavailable("a suspend failed: SuspendFailed")
        default: .proven
        }
        let build = SuspendBuild(rig, verdict: verdict)
        if blocked == .noSudo {
            let key = try #require(ImageFactsStore.key(for: rig.golden, detector: GuestOSDetector(tartHome: rig.tartHome)))
            _ = rig.facts.update(key) { $0.sudo = false }
        }
        let reached = Box(false)
        let gate = Box(false)
        let match = blocked == .beforePrepare ? "SAND_TCB_STEP=prepare" : "SAND_TCB_STEP=tool"
        rig.answers.update { $0[match] = { call in
            if call == 1 {
                reached.set(true)
                while !gate.get {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            return succeeded(blocked == .beforePrepare ? "SAND_TCB macos 26.1\nSAND_TCB user admin uid=501 gid=20\n" : "")
        } }
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs") { reached.get }

        let expected = switch blocked {
        case .notProven: "suspension is not proven on this Mac for macOS builders on NAT"
        case .unavailable: "suspension is unavailable on this Mac for macOS builders on NAT: a suspend failed: SuspendFailed"
        case .noSudo: "the facts of image golden do not say passwordless sudo works in it"
        case .beforePrepare: "its prepare step has not copied the share onto the builder's own disk yet"
        }
        #expect(control.blocker == expected)
        #expect(await control.requestSuspend() == .refused(expected))
        #expect(!rig.host.isSuspended(rig.builderVM))
        // A build suspended against this rule would wait for a grant for ever.
        if control.isSuspended {
            control.grantResume()
        }
        gate.set(true)
        _ = try await task.value
    }

    // MARK: A suspend and a resume

    @Test func aRequestSuspendsTheBuildAtItsNextPollAndAGrantResumesItWhereItWas() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }

        let answer = await control.requestSuspend()

        #expect(isSuspended(answer))
        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(control.isSuspended)
        let record = try #require(build.record)
        #expect(record.suspended && record.suspends == 1 && record.stepRunning == "tool 1" && record.stepPid == DetachedGuest.pid)
        #expect(record.suspendedAt != nil)
        let commands = rig.host.execCommands
        #expect(commands.contains { $0.contains("sudo -n kill -STOP -- -\(DetachedGuest.pid)") })
        #expect(!commands.contains { $0.contains("kill -CONT") })

        build.ahead.set(.seconds(3_600))
        control.grantResume()
        try await waitUntil("the resume") { build.record?.suspended == false }
        gate.set(true)
        let lock = try await task.value

        let after = rig.host.execCommands
        let check = try #require(after.lastIndex { $0.contains("in/share-check") })
        let share = try #require(after.lastIndex { $0.contains("sand-tool-cache-build/share-check") })
        let resume = try #require(after.firstIndex { $0.contains("sudo -n kill -CONT -- -\(DetachedGuest.pid)") })
        #expect(check < share && share < resume)
        #expect(rig.host.runCount(rig.builderVM) == 2)
        #expect(lock.suspends == 1)
        #expect((lock.suspendedSeconds ?? 0) >= 3_600)
        #expect((lock.runningSeconds ?? 0) < 60)
        #expect(lock.addressChanges == 0)
        #expect(rig.guest.steps.map(\.id).filter { $0 == "tool-1" }.count == 1)
        #expect(rig.lines.count("[info] host.slot tool cache build of github resumed after 1h suspended; address kept 0.0s after the resume, guest clock set forward 40.0s, shared folder read correctly") == 1)
    }

    @Test(arguments: [("en7", "en7"), ("en0;reboot", nil)] as [(String, String?)])
    func theBuildRecordKeepsTheDefaultRoutesInterfaceOnlyInPlainCharacters(printed: String, kept: String?) async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        rig.answers.update { $0["SAND_TCB_STEP=prepare"] = { _ in
            succeeded("SAND_TCB user admin uid=501 gid=20\nSAND_TCB macos 26.1\nSAND_TCB share /Volumes/My Shared Files\nSAND_TCB interface \(printed)\n")
        } }
        let task = build.build(ToolCacheSuspendControl())
        try await waitUntil("the first tool") { reached.get }

        #expect(build.record?.guestInterface == kept)
        #expect(build.record?.sharePath == "/Volumes/My Shared Files")
        #expect(build.record?.guestAddress == "10.0.0.2")
        gate.set(true)
        _ = try await task.value
    }

    @Test func aBuildMayBeSuspendedAsOftenAsAJobNeedsItsPlace() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }

        for round in 1...10 {
            #expect(isSuspended(await control.requestSuspend()), "suspend \(round)")
            control.grantResume()
            try await waitUntil("resume \(round)") { build.record?.suspended == false && control.blocker == nil && !control.isSuspended }
        }
        gate.set(true)
        let lock = try await task.value

        #expect(lock.suspends == 10)
        #expect(rig.host.runCount(rig.builderVM) == 11)
    }

    // The build's time limit counts only running time, so a build suspended again and again would hold its place for
    // ever without this rule.
    @Test func aBuildSuspendedForMoreThan24HoursInAllIsEndedAndTriedAgainAfterTheBackoff() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))

        build.ahead.set(.seconds(86_401))
        try await build.ended(task, gate: gate)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await task.value
        }

        #expect(failure?.step == "suspended")
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record == nil)
        #expect(rig.leftovers.isEmpty)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github (macos-arm64) has been suspended for more than 24 hours in all, so sand ends it; this Mac had too little idle time for it. It is tried again after the usual backoff, and sand prepare builds it while sand is stopped") == 1)
    }

    @Test func aStopWhileSuspendedKeepsTheBuilderItsShareAndItsRecordAndAddsThePause() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, _) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))
        build.ahead.set(.seconds(600))

        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }

        #expect(rig.host.isSuspended(rig.builderVM))
        let record = try #require(build.record)
        #expect(record.suspended)
        #expect(record.suspendedSeconds >= 600)
        #expect(record.runningSeconds < 60)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(FileManager.default.fileExists(atPath: try #require(record.share)))
        #expect(rig.lines.count("stays suspended with") == 1)
    }

    @Test func aResumeThatFailsStopsTheBuildPartWayAndSuspendsNoMoreBuildersOfItsKey() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))
        build.shareReads.set(Array(repeating: "stale\n", count: 100))

        control.grantResume()
        try await build.ended(task, gate: gate)
        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }

        let record = try #require(build.record)
        #expect(!record.suspended && record.stepRunning == "tool 1")
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.store.verdict(for: build.key) == .unavailable("after a resume, the shared folder did not read correctly after it was mounted again"))
        #expect(!rig.host.execCommands.contains { $0.contains("kill -CONT") })
        #expect(rig.lines.count("[warning] host.slot tool cache build of github: after the resume, the shared folder did not read correctly after it was mounted again; sand stops the build part way, picks it up from its record, and suspends no more macOS builders on NAT on this Mac until sand, Tart or macOS changes") == 1)
    }

    @Test func aSuspendThatFailsStopsTheBuildPartWayAndMarksItsKeyUnavailable() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        rig.host.failTart("suspend", times: 1, stderr: "Error: SuspendFailed")
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }

        #expect(await control.requestSuspend() == .stopped("tart suspend failed: Error: SuspendFailed"))
        try await build.ended(task, gate: gate)
        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        #expect(build.store.verdict(for: build.key) == .unavailable("a suspend failed: tart suspend failed: Error: SuspendFailed"))
        #expect(build.record?.stepRunning == "tool 1")
    }

    // MARK: A builder an earlier sand left suspended

    private func leaveSuspended(_ rig: CycleRig, _ build: SuspendBuild) async throws {
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))
        task.cancel()
        _ = try? await task.value
        gate.set(true)
    }

    @Test func aBuilderAnEarlierSandLeftSuspendedIsResumedAndItsStepGoesOn() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(rig, build)
        let steps = rig.guest.steps.count
        let counted = try #require(build.record).suspendedSeconds
        // Only time suspended while sand serves counts.
        build.ahead.update { $0 += .seconds(18_000) }

        let lock = try await build.build(ToolCacheSuspendControl()).value

        #expect(lock.suspends == 1)
        #expect(lock.suspendedSeconds == counted)
        let resumedSteps = rig.guest.steps.dropFirst(steps).map(\.id)
        #expect(!resumedSteps.contains("prepare") && !resumedSteps.contains("cleanup"))
        #expect(resumedSteps.first == "tool-1")
        #expect(rig.host.callCount("tart clone") == 1)
        #expect(rig.lines.count("tool cache build of github resumed after ") == 1)
    }

    enum OldState: String, CaseIterable, Sendable {
        case threeHours
        case dayAndMore
        case beforeAnUpdate
    }

    @Test(arguments: OldState.allCases)
    func aSavedStateFromBeforeAMacOSUpdateOrOlderThan24HoursIsDiscardedAndTheBuildPickedUp(state: OldState) async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(rig, build)
        var record = try #require(build.record)
        switch state {
        case .threeHours:
            record.suspendedAt = Date(timeIntervalSince1970: 1_000_000 - 10_800)
        case .dayAndMore:
            record.suspendedAt = Date(timeIntervalSince1970: 1_000_000 - 90_000)
        case .beforeAnUpdate:
            record.hostOSBuild = "24A335"
        }
        try record.write(to: rig.files.buildRecord)

        _ = try await build.build(ToolCacheSuspendControl()).value

        if state == .threeHours {
            #expect(rig.host.callCount("tart clone") == 1)
            #expect(rig.lines.count("tool cache build of github resumed after ") == 1)
            return
        }
        #expect(rig.host.callCount("tart clone") == 2)
        #expect(rig.guest.texts.last { $0.contains("SAND_TCB_STEP=prepare") }?.contains("SAND_TCB_PICKUP=1\n") == true)
        let line = state == .beforeAnUpdate
            ? "tool cache build of github: its suspended state is from before a macOS update, so sand discards it and picks the build up again from its record"
            : "tool cache build of github: its suspended state is more than 24 hours old, so sand discards it and picks the build up again from its record"
        #expect(rig.lines.count(line) == 1)
    }

    @Test func theLeftoverCleanupKeepsTheShareASuspendedBuilderHasMounted() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(rig, build)
        let record = try #require(build.record)

        await ToolCacheLeftovers(root: rig.root, tart: rig.environment().tart, attachment: .flockOnly, logger: Logger(label: "test", minimumLevel: .critical))
            .clean(image: rig.image, listed: nil, keep: .matching(rig.spec.fingerprint))

        #expect(FileManager.default.fileExists(atPath: try #require(record.share)))
        #expect(rig.host.isSuspended(rig.builderVM))
    }

    // MARK: The placer

    struct Placed {
        let builds: ToolCacheBuilds
        let placer: ToolCacheBuildPlacer
        let slots = MacOSSlots(warmReservations: [])
        let memory = MemoryBudget(budgetMb: 8_192, warmReservations: [])
        let manual = ManualDemandClock()
        let refusals = MacOSLimitRefusals()

        init(_ build: SuspendBuild, environment: ToolCacheBuildEnvironment? = nil) throws {
            let rig = build.rig
            // The ledger counts the builder's memory, which the base's hardware gives.
            let base = Config.RunnerConfig(
                name: "slot",
                vm: Config.VM(
                    source: rig.golden, hardware: .init(ramGb: 4, cpuCores: nil, display: nil, audio: nil), mounts: [], run: .default, diskSizeGb: 80,
                    ssh: rig.base.vm.ssh, guest: "macos", toolCache: .built(rig.image)
                ),
                provisioner: rig.base.provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
            )
            builds = ToolCacheBuilds(targets: [rig.target], environment: environment ?? build.environment(), root: rig.root)
            placer = ToolCacheBuildPlacer(
                builds: builds, bases: [.init(config: base, onDemand: false)], slots: slots, memory: memory,
                tart: Tart(processRunner: rig.host, logger: Logger(label: "test", minimumLevel: .critical)), guestDetector: GuestOSDetector(tartHome: rig.tartHome),
                clock: manual.clock, limitRefusals: refusals, logger: Logger(label: "sand.tool-cache", minimumLevel: .debug, sink: rig.lines.sink)
            )
        }

        func pass(after duration: Duration = .zero, _ demand: ToolCacheBuildPlacer.Demand = .init()) async {
            manual.advance(by: duration)
            await placer.pass(demand)
        }
    }

    @Test func aJobThatNeedsTheBuildsSlotGetsItByASuspendAndTheBuildResumesOnceTheMacIsIdleAgain() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }

        // A first build needs no window once suspension is proven.
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        let held = await placed.memory.view().freeMb

        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("the suspend") { await placed.slots.holders().isEmpty }
        #expect(rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the tool cache build of github while sand suspends the build") == 1)
        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(await placed.memory.view().freeMb > held)
        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github suspended after ") == 1)
        #expect(rig.lines.count("to free a macOS slot for a queued job of ios/app (self-hosted, macos-27); it resumes when the Mac is idle again") == 1)

        await placed.pass(after: .seconds(1))
        #expect(rig.lines.count("tool cache build of github waits: to resume, the Mac has to stay idle for 5m first") == 1)
        await placed.pass(after: .seconds(299))
        #expect(await placed.slots.holders().isEmpty)
        await placed.pass(after: .seconds(2))
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        try await waitUntil("the resume") { build.record?.suspended == false }
        #expect(await placed.memory.view().freeMb == held)

        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.image))
        await placed.builds.cancelAll(reason: "the stop")
    }

    @Test func aJobWaitingForABuildThatCannotBeSuspendedIsToldWhy() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unavailable("a suspend failed: SuspendFailed"))
        let (reached, gate) = build.holdFirstTool()
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        await placed.pass(after: .seconds(300))
        try await waitUntil("the step runs") { reached.get }
        // The builder has run 40 of its 90 minutes, which the build counts and the placer's own clock does not see.
        build.ahead.set(.seconds(2_400))

        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))

        #expect(rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the tool cache build of github, which sand does not end for a job and cannot suspend now (suspension is unavailable on this Mac for macOS builders on NAT: a suspend failed: SuspendFailed); it runs at most 50m more") == 1)
        #expect(!rig.host.isSuspended(rig.builderVM))
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    @Test func aBootRefusedAtTheLimitInASlotASuspendFreedRecordsFreesNoMacOSSlot() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("the suspend") { await placed.slots.holders().isEmpty }

        placed.refusals.note("Error: VZErrorDomain Code=6 VirtualMachineLimitExceeded")
        await placed.pass(after: .seconds(1))

        #expect(build.store.verdict(for: build.key) == .unavailable(ToolCacheBuildPlacer.freesNoSlot))
        #expect(rig.lines.count("records suspend: frees no macOS slot and suspends no more macOS builders on this Mac") == 1)
        await placed.pass(after: .seconds(301))
        try await waitUntil("the resume") { build.record?.suspended == false }

        // The same build is not suspended again for the next job: its key is unavailable now.
        await placed.pass(.init(jobs: [job(2)], waitingForSlot: [job(2)]))
        try await waitUntil("the waiting line") {
            rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the tool cache build of github, which sand does not end for a job and cannot suspend now (suspension is unavailable on this Mac for macOS builders on NAT: suspend: frees no macOS slot)") == 1
        }
        #expect(rig.host.callCount("tart suspend") == 1)
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A VM sand did not start may take the slot a suspend freed; a refusal then says nothing of the suspend.
    @Test func aRefusalWhileTheLimitsWorthOfOtherMacOSVMsRanRecordsNothing() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("the suspend") { await placed.slots.holders().isEmpty }

        placed.refusals.note("Error: VZErrorDomain Code=6 VirtualMachineLimitExceeded", othersRunning: 2)
        await placed.pass(after: .seconds(1))

        #expect(build.store.verdict(for: build.key) == .proven)
        await placed.pass(after: .seconds(301))
        try await waitUntil("the resume") { build.record?.suspended == false }
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        await placed.builds.cancelAll(reason: "the stop")
    }

    // A VM started by hand between the placer's check and the resume: the saved state was never tried, and stays.
    @Test func aResumeRefusedAtApplesLimitLeavesTheBuilderSuspendedForTheNextBuild() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))
        let vm = rig.builderVM
        rig.host.endTartRun(stderr: "Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded") { $0.contains(vm) }

        control.grantResume()
        try await build.ended(task, gate: gate)
        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }

        #expect(rig.host.isSuspended(rig.builderVM))
        let record = try #require(build.record)
        #expect(record.suspended)
        #expect(FileManager.default.fileExists(atPath: try #require(record.share)))
        #expect(build.store.verdict(for: build.key) == .proven)
        #expect(rig.lines.count("tool cache build of github could not be resumed: Apple's limit of running macOS VMs refused it (Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded); it stays suspended with its saved state, and sand resumes it at the next idle moment") == 1)
    }

    @Test func aProbeOnAThrowawayCloneRunsBeforeTheFirstBuildThatWouldRelyOnIt() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        let root = rig.root
        @Sendable func probeCheck() -> String {
            let folder = root.appendingPathComponent("probe")
            let vm = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.first ?? ""
            return (try? String(contentsOf: folder.appendingPathComponent(vm).appendingPathComponent("share/share-check"), encoding: .utf8)) ?? ""
        }
        build.checkValue.set(probeCheck)
        rig.host.onExecCommand("cp \"$S/sand-tool-cache-build/share-check\"") { _, _ in succeeded("share /Volumes/My Shared Files\ninterface en0\n") }
        let counted = Box(0)
        rig.host.onExecCommand("probe.count\"; [ -f") { _, _ in
            counted.update { $0 += 3 }
            return succeeded("ok \(counted.get)\n")
        }
        rig.host.onExecCommand("echo ok") { _, _ in succeeded("ok\n") }
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }

        await placed.pass()
        try await waitUntil("the probe to end") { build.store.verdict(for: build.key) != .unknown }

        #expect(build.store.verdict(for: build.key) == .proven)
        let probe = ToolCacheSuspension.Probe.vmName(build.key, source: "golden")
        #expect(rig.host.runCount(probe) == 3)
        #expect(rig.host.runArguments(probe)?.contains("--suspendable") == true)
        #expect(!rig.host.isListed(probe))
        let proven = try #require(build.store.entries().first?.proven)
        #expect(proven.cycles == 2 && proven.suspendSeconds.count == 2 && proven.answeredSeconds.count == 2 && !proven.fallbackRenewal)
        #expect(rig.lines.count("[info] host.slot suspension proven on this Mac for macOS builders on NAT (2 cycles,") == 1)
        try await waitUntil("the probe's slot") { await placed.slots.holders().isEmpty }
        await placed.pass()
        try await waitUntil("the build after the probe") { await placed.slots.holders() == [.builder(rig.builderVM)] || FileManager.default.fileExists(atPath: rig.image) }
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.image))
        await placed.builds.cancelAll(reason: "the stop")
    }

    // Under a stop every command fails at once, which says nothing of this Mac.
    @Test func aProbeStoppedDuringACycleRecordsNothing() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        rig.host.onExecCommand("cp \"$S/sand-tool-cache-build/share-check\"") { _, _ in succeeded("share /Volumes/My Shared Files\n") }
        rig.host.onExecCommand("probe.count\"; [ -f") { _, _ in succeeded("ok 1\n") }
        let reached = Box(false)
        let host = rig.host
        rig.host.answerTart("ip") { _ in
            guard host.callCount("tart suspend") > 0 else {
                return succeeded("10.0.0.2\n")
            }
            reached.set(true)
            while true {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let probe = ToolCacheSuspension.Probe(environment: build.environment(), setup: build.setup, root: rig.root)
        let base = rig.base
        let key = build.key
        let task = Task { await probe.probe(base: base, key: key) }
        try await waitUntil("the address lookup after the first resume") { reached.get }

        task.cancel()

        #expect(await task.value == .stopped)
        #expect(build.store.entries().isEmpty)
        #expect(rig.lines.count("suspension is unavailable") == 0)
        #expect(!rig.host.isListed(ToolCacheSuspension.Probe.vmName(key, source: "golden")))
    }

    @Test func aKeyAnotherSandProvesIsLeftToItAndSaidOnce() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        let placed = try Placed(build)
        let held = try #require(ImageFactsBootLock.acquire(root: rig.root, vm: ToolCacheSuspension.Probe.vmName(build.key, source: "golden")))
        defer { held.release() }
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }

        await placed.pass()
        try await waitUntil("the probe's slot") { await placed.slots.holders().isEmpty && rig.lines.count("waits while sand proves suspension") == 1 }
        for _ in 1...3 {
            await placed.pass(after: .seconds(5))
        }

        #expect(rig.lines.count("[info] sand.tool-cache tool cache build of github waits: another sand proves suspension on this Mac for macOS builders on NAT now") == 1)
        #expect(rig.lines.count("waits while sand proves suspension") == 1)
        #expect(rig.host.runCount(ToolCacheSuspension.Probe.vmName(build.key, source: "golden")) == 0)
        #expect(build.store.entries().isEmpty)
        await placed.builds.cancelAll(reason: "the stop")
    }

    @Test func aJobWaitingForTheProbesSlotIsToldWhy() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        rig.host.onExecCommand("cp \"$S/sand-tool-cache-build/share-check\"") { _, _ in succeeded("share /Volumes/My Shared Files\n") }
        let gate = Box(false)
        let reached = Box(false)
        rig.host.onExecCommand("probe.count\"; [ -f") { _, _ in
            reached.set(true)
            while !gate.get {
                try await Task.sleep(for: .milliseconds(2))
            }
            return succeeded("ok 1\n")
        }
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the probe runs") { reached.get }

        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))

        #expect(rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the suspension probe for macOS builders on NAT, which sand does not end for a job; it gives the slot back when it ends") == 1)
        gate.set(true)
        await placed.builds.cancelAll(reason: "the stop")
        try await waitUntil("the probe's slot") { await placed.slots.holders().isEmpty }
    }

    // MARK: A config that no longer builds the cache

    @Test func aSuspendedBuilderOfACacheNoConfigBuildsGoesAtTheNextStart() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        try await leaveSuspended(rig, build)
        let record = try #require(build.record)
        // The image is known to sand's state, as the build that took its guard left it.
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        held.release()
        let config = try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runnerTypes:
              - name: agent
                vm:
                  source: { type: local, name: golden }
                  guest: macos
                  ssh: { user: admin, password: admin, verify: off }
                  toolCaches: []
                stopAfter: 1
            script:
              - { name: pool, runnerType: agent, run: ./agent.sh }
            """).path)

        let setup = try await RunSetup.make(
            config: config, only: [], level: .critical, logSink: nil, processRunner: rig.host, guestDetector: GuestOSDetector(tartHome: rig.tartHome),
            stateDirectory: rig.root.deletingLastPathComponent(), keys: GitHubAppKeys(), demandSession: FakeGitHubSession(),
            hostFacts: HostFacts(physicalMb: 24_576), hostReading: FakeHostReading(outsideMb: 2_000), diskReading: FakeDiskReading(freeBytes: 50_000_000_000),
            toolCacheHTTP: rig.data.http, logger: Logger(label: "sand", minimumLevel: .critical)
        )

        #expect(setup.toolCacheBuilds == nil)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record == nil)
        #expect(!FileManager.default.fileExists(atPath: record.newImage))
        #expect(!FileManager.default.fileExists(atPath: try #require(record.share)))
        setup.close()
    }

    @Test func aProbeThatFailsRecordsTheKeyUnavailableWithItsReason() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig, verdict: .unknown)
        rig.host.onExecCommand("cp \"$S/sand-tool-cache-build/share-check\"") { _, _ in succeeded("share /Volumes/My Shared Files\n") }
        rig.host.onExecCommand("probe.count\"; [ -f") { _, _ in succeeded("ok 1\n") }
        rig.host.failTart("suspend", times: 1, stderr: "Error: SuspendFailed")
        let entry = await ToolCacheSuspension.Probe(environment: build.environment(), setup: build.setup, root: rig.root).run(base: rig.base, key: build.key)

        #expect(entry?.unavailable == "cycle 1: tart suspend failed: Error: SuspendFailed")
        #expect(build.store.verdict(for: build.key) == .unavailable("cycle 1: tart suspend failed: Error: SuspendFailed"))
        #expect(rig.lines.count("suspension is unavailable on this Mac for macOS builders on NAT: cycle 1: tart suspend failed: Error: SuspendFailed; builds run to their end and a job that needs their place waits") == 1)
    }

    // MARK: doctor and validate

    @Test func doctorAndValidateSayWhatTheRecordHoldsForEachNetworkModeTheBuildersUse() throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        var softnet = build.key
        softnet.network = .softnet
        build.store.markUnavailable(softnet, reason: "after a resume, the guest's clock could not be set", now: Date())
        let config = try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runners:
              - name: plain
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github] }
                provisioner: { type: script, config: { run: ./job.sh } }
              - name: closed
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github], run: { softnet: true } }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path)

        let lines = ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, sandVersion: "test")

        #expect(lines == [
            ToolCacheSuspension.provenLine(build.key, SuspendBuild.proven),
            "suspension is unavailable on this Mac for macOS builders on softnet: after a resume, the guest's clock could not be set; builds run to their end and a job that needs their place waits",
        ])
        let again = "(recorded under another sand, Tart or macOS, so sand proves it again before a build relies on it)"
        #expect(ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, hostOSBuild: "other", sandVersion: "test").first?.hasSuffix(again) == true)
        #expect(ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, sandVersion: "other").first?.hasSuffix(again) == true)
        #expect(ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, sandVersion: "test", tartVersion: "2.43.0").first?.hasSuffix(again) == true)
        #expect(ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, sandVersion: "test", tartVersion: "2.42.0").first?.hasSuffix(")") == true)
        #expect(ToolCacheSuspension.statusLines(config: config, guest: { _ in .macos }, store: build.store, sandVersion: "test", tartVersion: "2.42.0").first?.contains("recorded under") == false)
    }
}

// MARK: A job's VM refused beside a suspended builder

extension ToolCacheSuspendBuildTests {
    private static let limitRefusal = "Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded"
    private static let stoppedLine = "[warning] sand.tool-cache tool cache build of github: its suspended builder kept a job's VM from starting at Apple's limit of running macOS VMs, so sand stopped the build part way and records suspend: frees no macOS slot; its new image and build record stay, so a later idle moment or sand prepare picks it up"

    /// Apple's limit on a Mac where the suspended builder still holds its place: a boot of `vm` is refused until the
    /// builder is deleted with its saved state.
    private static func refuseWhileTheBuilderIsSaved(_ rig: CycleRig, vm: String) {
        let saved = Box(true)
        let builder = rig.builderVM
        rig.host.onTart("delete") { arguments in
            if arguments.contains(builder) {
                saved.set(false)
            }
        }
        rig.host.endTartRun(stderr: Self.limitRefusal) { arguments in arguments.dropFirst().first == vm && saved.get }
    }

    /// A build under way that the placer suspended for a queued job.
    private static func suspendForAJob(_ placed: Placed, _ rig: CycleRig, reached: Box<Bool>) async throws {
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        await placed.pass(.init(jobs: [job(1)], waitingForSlot: [job(1)]))
        try await waitUntil("the suspend") { await placed.slots.holders().isEmpty }
        #expect(rig.host.isSuspended(rig.builderVM))
    }

    /// A warm runner of the base image on the rig's host, which boots again after each job until it is cancelled.
    /// `jobs` gets the number of the boot each job ran in.
    private static func warmRunner(_ rig: CycleRig, refusals: MacOSLimitRefusals, jobs: Box<[Int]>) -> Runner {
        rig.host.onStart("./job.sh") { [host = rig.host] _ in
            jobs.update { $0.append(host.runCount("slot")) }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: rig.diskutil, logger: logger)
        let config = Config.RunnerConfig(
            name: "slot", vm: rig.base.vm, provisioner: .init(type: .script, script: .init(run: "./job.sh"), github: nil), preRun: nil, postRun: nil, stopAfter: nil,
            healthCheck: nil
        )
        return Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(), runnerCache: RunnerCache(), config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger), control: RunnerControl(), vmName: "slot",
            logLabel: "slot", logLevel: .critical, logSink: nil, sshRetryDelays: [0.01], sshWaitInterval: 0.001, guestDetector: GuestOSDetector(tartHome: rig.tartHome),
            restartBackoff: RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.001, multiplier: 1), limitRefusals: refusals
        )
    }

    @Test func aWarmVMRefusedBesideTheSuspendedBuilderStopsTheBuildPartWayAndTheNextBootRunsTheJob() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        defer { gate.set(true) }
        let placed = try Placed(build)
        try await Self.suspendForAJob(placed, rig, reached: reached)
        let record = try #require(build.record)
        let share = try #require(record.share)
        Self.refuseWhileTheBuilderIsSaved(rig, vm: "slot")
        let jobs = Box<[Int]>([])

        let task = Task { [runner = Self.warmRunner(rig, refusals: placed.refusals, jobs: jobs)] in try await runner.run() }
        defer { task.cancel() }
        try await waitUntil("the job in the next VM") { !jobs.get.isEmpty }
        task.cancel()
        _ = try? await task.value

        #expect(jobs.get.first == 2)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record?.suspended == false)
        #expect(build.record?.newImage == record.newImage)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(!FileManager.default.fileExists(atPath: share))
        #expect(await placed.builds.control(rig.image) == nil)
        #expect(ToolCacheAttempt.read(ToolCacheGuard.directory(root: rig.root, image: rig.image))?.state != .failed)
        #expect(build.store.verdict(for: build.key) == .unavailable(ToolCacheBuildPlacer.freesNoSlot))
        #expect(rig.lines.count(Self.stoppedLine) == 1)
        #expect(rig.lines.count("tool cache build failed") == 0)
        await placed.builds.cancelAll(reason: "the stop")
    }

    @Test func anOnDemandVMRefusedBesideABuilderAnEarlierSandLeftSuspendedStopsThatBuildAndTheNextBootListens() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        defer { gate.set(true) }
        let earlier = try Placed(build)
        try await Self.suspendForAJob(earlier, rig, reached: reached)
        await earlier.builds.cancelAll(reason: "the stop")
        #expect(rig.host.isSuspended(rig.builderVM))
        let record = try #require(build.record)
        let share = try #require(record.share)
        let builds = ToolCacheBuilds(targets: [rig.target], environment: build.environment(), root: rig.root)
        await builds.start()
        try await waitUntil("the host work") { await builds.readyImages.count == 1 }
        Self.refuseWhileTheBuilderIsSaved(rig, vm: "macos-27-od1")
        let f = try await SchedulerFixture(yaml: Self.yaml(rig), toolCacheBuilds: builds, sharedHost: rig.host)
        f.demand.setJobs([f.job(1)])

        await f.scheduler.step()
        try await f.waitFor("the refused boot") { await f.scheduler.typeBackoffs[.runnerType(0)]?.failures == 1 }
        try await f.waitForPhase("macos-27-od1", nil)
        try await f.advance(.seconds(10))
        try await f.listen(session: 1, vm: "macos-27-od1")

        #expect(rig.host.runCount("macos-27-od1") == 2)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record?.suspended == false)
        #expect(build.record?.newImage == record.newImage)
        #expect(FileManager.default.fileExists(atPath: record.newImage))
        #expect(!FileManager.default.fileExists(atPath: share))
        #expect(await builds.phase(rig.image) == .ready)
        #expect(await builds.suspendedImages.isEmpty)
        #expect(build.store.verdict(for: build.key) == .unavailable(ToolCacheBuildPlacer.freesNoSlot))
        #expect(f.lines.count(Self.stoppedLine) == 1)
        await builds.cancelAll(reason: "the stop")
        await f.scheduler.shutdown()
    }

    @Test func noBuildIsStoppedWhileNoneIsSuspended() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        defer { gate.set(true) }
        let placed = try Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the step runs") { reached.get }

        await placed.refusals.refusedBesideSuspendedBuilder()

        #expect(await placed.builds.control(rig.image)?.stopRequested == false)
        #expect(rig.host.isRunning(rig.builderVM))
        gate.set(true)
        try await waitUntil("the build to end") { await placed.slots.holders().isEmpty }
        #expect(FileManager.default.fileExists(atPath: rig.files.lockFile))
        #expect(build.store.verdict(for: build.key) == .proven)
        #expect(rig.lines.count("its suspended builder kept a job's VM from starting") == 0)
        await placed.builds.cancelAll(reason: "the stop")
    }

    // Two macOS VMs sand did not start reach Apple's limit on their own, so the suspended builder kept nothing out.
    @Test func noBuildIsStoppedWhenTheOtherMacOSVMsAloneReachTheLimit() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let (reached, gate) = build.holdFirstTool()
        defer { gate.set(true) }
        let placed = try Placed(build)
        try await Self.suspendForAJob(placed, rig, reached: reached)
        rig.host.place("by-hand-1", running: true)
        rig.host.place("by-hand-2", running: true)
        Self.refuseWhileTheBuilderIsSaved(rig, vm: "slot")

        let task = Task { [runner = Self.warmRunner(rig, refusals: placed.refusals, jobs: Box([]))] in try await runner.run() }
        try await waitUntil("two refused boots") { rig.host.runCount("slot") >= 2 }
        task.cancel()
        _ = try? await task.value

        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(build.record?.suspended == true)
        #expect(await placed.builds.control(rig.image)?.stopRequested == false)
        #expect(build.store.verdict(for: build.key) == .proven)
        #expect(rig.lines.count("its suspended builder kept a job's VM from starting") == 0)
        await placed.builds.cancelAll(reason: "the stop")
    }

    private static func yaml(_ rig: CycleRig) -> String {
        """
        \(rig.hostCaches)
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: local, name: golden }
              cache: { host: CACHE }
              toolCaches: [github]
            healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
        \(SchedulerFixture.defaultGitHub)
        """
    }
}
