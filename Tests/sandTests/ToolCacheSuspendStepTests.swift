import Foundation
import Testing
@testable import sand

private let widgetSHA = "c0ffee" + String(repeating: "2", count: 34)
private let script = "curl -fsSLO https://example.com/sdk.zip && unzip sdk.zip"
private let held = "the script step holds a network connection"

private func job(_ id: Int) -> QueuedJob {
    QueuedJob(
        id: id, runId: id, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci", labels: ["self-hosted", "macos-27"], runnerGroupId: nil,
        runnerGroupName: nil, createdAt: Date(timeIntervalSince1970: 1_800_000_000), htmlUrl: nil
    )
}

private let waiting = ToolCacheBuildPlacer.Demand(jobs: [job(1)], waitingForSlot: [job(1)])

private func isSuspended(_ answer: ToolCacheSuspendControl.Answer) -> Bool {
    if case .suspended = answer {
        return true
    }
    return false
}

/// The connections the stopped step's group holds, as the guest's check counts them, and how often it was asked.
private final class Connections: Sendable {
    let count: Box<Int>
    let rig: CycleRig

    init(_ rig: CycleRig, count: Int) {
        self.rig = rig
        self.count = Box(count)
        let counted = self.count
        rig.host.onExecCommand("lsof -nP -a -g") { _, _ in succeeded("\(counted.get)\n") }
    }

    var checks: Int {
        rig.host.execCommands.filter { $0.contains("lsof -nP -a -g \(DetachedGuest.pid) -iTCP") }.count
    }
}

/// The guest step whose text holds match runs until the gate opens, then ends with the result.
private func hold(_ rig: CycleRig, _ match: String, then result: @escaping @Sendable () -> ProcessResult = { succeeded() }) -> (reached: Box<Bool>, gate: Box<Bool>) {
    let reached = Box(false)
    let gate = Box(false)
    rig.answers.update { $0[match] = { call in
        if call == 1 {
            reached.set(true)
            while !gate.get {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        return result()
    } }
    return (reached, gate)
}

private func holdScript(_ rig: CycleRig, then result: @escaping @Sendable () -> ProcessResult = { succeeded() }) -> (reached: Box<Bool>, gate: Box<Bool>) {
    hold(rig, "export SAND_TOOL_CACHE_VOLUME=", then: result)
}

private func stepsReport() -> String {
    "SAND_TCB stepsreport \(Data(#"{"steps":[],"kept":[],"nodeOptions":[],"notes":[],"candidates":[]}"#.utf8).base64EncodedString())\n"
}

/// A cache named widget of one setup action whose input defaults to the token, built by sand run on the rig's builder.
private struct WidgetBuild {
    let build: SuspendBuild
    let spec: ToolCacheBuildSpec
    let tokenFile: URL

    var rig: CycleRig {
        build.rig
    }

    init(token: String) async throws {
        let rig = try CycleRig()
        build = SuspendBuild(rig)
        tokenFile = try TemporaryFolders.make("token").appendingPathComponent("dotcom")
        try Data((token + "\n").utf8).writeUnsynced(to: tokenFile)
        let definition = Config.ToolCacheDefinition(steps: [.init(uses: "widget-org/setup-widget@v2", with: ["widget-version": "2.x"])])
        rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/commits/v2", text: widgetSHA)
        let files = ["action.yml": ActionFixtures.setupWidget, "dist/setup/index.js": "", "dist/pre/index.js": ""]
        rig.data.http.answer("https://api.github.com/repos/widget-org/setup-widget/tarball/\(widgetSHA)", body: try await ActionFixtures.tarball(files))
        spec = try #require(ToolCacheBuildSpec(Config.ToolCache(name: "widget", definition: definition, image: rig.image, dotComTokenPath: tokenFile.path)))
    }

    func start(_ control: ToolCacheSuspendControl) -> Task<ToolCacheLock, Error> {
        var environment = build.environment()
        environment.runner = ActionFixtures.runner()
        let cycle = ToolCacheBuildCycle(target: ToolCacheBuildTarget(spec: spec, sources: rig.sources.get), environment: environment, control: control)
        let base = rig.base
        return Task {
            let prepared = try await cycle.prepare(previous: nil)
            return try await cycle.build(prepared, base: base, slot: "in a free macOS slot")
        }
    }

    func write(_ token: String?) throws {
        if let token {
            try Data((token + "\n").utf8).writeUnsynced(to: tokenFile)
        } else {
            try FileManager.default.removeItem(at: tokenFile)
        }
    }

    var scans: [String] {
        rig.host.standardInputs.filter { $0.remote.contains("scan.tmp") }.map { String(decoding: $0.data, as: UTF8.self) }
    }

    var deliveries: Int {
        rig.host.standardInputs.filter { $0.remote.contains("token.tmp") }.count
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheSuspendStepTests {
    // MARK: Only while the step holds no connection

    @Test func aScriptHoldingAConnectionGoesOnAndIsSuspendedAtTheFirstQuietPoll() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let connections = Connections(rig, count: 1)
        let (reached, gate) = holdScript(rig)
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the script runs and may be suspended") { reached.get && control.blocker == nil }

        #expect(await control.requestSuspend() == .notNow(held))

        let commands = rig.host.execCommands
        let stop = try #require(commands.firstIndex { $0.contains("sudo -n kill -STOP -- -\(DetachedGuest.pid)") })
        let check = try #require(commands.firstIndex { $0.contains("lsof -nP -a -g \(DetachedGuest.pid) -iTCP") })
        let resume = try #require(commands.firstIndex { $0.contains("sudo -n kill -CONT -- -\(DetachedGuest.pid)") })
        #expect(stop < check && check < resume)
        #expect(!rig.host.isSuspended(rig.builderVM))
        #expect(!control.isSuspended)
        #expect(build.record?.suspended == false)

        #expect(await control.requestSuspend() == .notNow(held))
        #expect(connections.checks == 2)
        connections.count.set(0)
        #expect(isSuspended(await control.requestSuspend()))
        #expect(rig.host.isSuspended(rig.builderVM))

        control.grantResume()
        try await waitUntil("the resume") { build.record?.suspended == false && !control.isSuspended }
        gate.set(true)
        let lock = try await task.value
        #expect(lock.suspends == 1)
        #expect(connections.checks == 3)
    }

    @Test func aToolStepIsSuspendedWithNoCheck() async throws {
        let rig = try CycleRig()
        let build = SuspendBuild(rig)
        let connections = Connections(rig, count: 1)
        let (reached, gate) = build.holdFirstTool()
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the step runs and may be suspended") { reached.get && control.blocker == nil }

        #expect(isSuspended(await control.requestSuspend()))

        #expect(connections.checks == 0)
        control.grantResume()
        try await waitUntil("the resume") { build.record?.suspended == false && !control.isSuspended }
        gate.set(true)
        _ = try await task.value
    }

    // MARK: The job that waits

    @Test func aJobIsToldTheScriptHoldsAConnectionAndGetsTheSlotAtTheFirstQuietPoll() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let connections = Connections(rig, count: 1)
        let (reached, gate) = holdScript(rig)
        let placed = try ToolCacheSuspendBuildTests.Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the script runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }

        await placed.pass(waiting)
        try await waitUntil("the refusal") { rig.lines.count("cannot suspend now (\(held))") == 1 }
        #expect(rig.lines.count("a queued job of ios/app (self-hosted, macos-27) waits for the macOS slot of the tool cache build of github, which cannot suspend now (\(held)); sand asks again at its next polls, and stops the build part way when no moment to suspend it comes within 1m of the first refusal") == 1)
        try await waitUntil("asked again at the next polls") {
            await placed.pass(waiting)
            return connections.checks >= 3
        }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        #expect(!rig.host.isSuspended(rig.builderVM))

        connections.count.set(0)
        try await waitUntil("the suspend") {
            await placed.pass(waiting)
            return await placed.slots.holders().isEmpty
        }
        #expect(rig.host.isSuspended(rig.builderVM))
        #expect(rig.lines.count("while sand suspends the build") == 1)
        #expect(rig.lines.count("cannot suspend now (\(held))") == 1)

        await placed.builds.cancelAll(reason: "the stop")
        gate.set(true)
    }

    @Test func noQuietMomentWithin60SecondsStopsTheBuildPartWayWithNoFailure() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        _ = Connections(rig, count: 2)
        let (reached, gate) = holdScript(rig)
        let placed = try ToolCacheSuspendBuildTests.Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the script runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }
        await placed.pass(waiting)
        try await waitUntil("the refusal") { rig.lines.count("cannot suspend now (\(held))") == 1 }
        build.ahead.set(.seconds(59))
        try await waitUntil("a refusal 59s after the first") {
            await placed.pass(waiting)
            return rig.host.execCommands.filter { $0.contains("lsof -nP") }.count >= 3
        }
        #expect(await placed.slots.holders() == [.builder(rig.builderVM)])
        // No new host work starts after the stop, so the attempt stays as the stop left it.
        await placed.builds.hold()

        build.ahead.set(.seconds(60))
        try await waitUntil("the build stops part way") {
            await placed.pass(waiting)
            return await placed.slots.holders().isEmpty
        }

        #expect(rig.lines.count("[warning] host.slot tool cache build of github: the script step still held a network connection 1m after sand first had to refuse to suspend it, and a download does not survive a pause, so sand stops the build part way to free its place; the next build starts again from an empty image (to build it with no job in the way, run sand prepare while sand is stopped)") == 1)
        #expect(rig.lines.count("stopped part way at") == 0)
        #expect(rig.lines.count("tool cache build failed") == 0)
        let attempt = try #require(ToolCacheAttempt.read(ToolCacheGuard.directory(root: rig.root, image: rig.image)))
        #expect(attempt.state == .cancelled)
        #expect(attempt.retryAt == nil)
        #expect(attempt.reason == "the script step still held a network connection 1m after sand first had to refuse to suspend it")
        #expect(attempt.hint == ToolCacheBuildCycle.prepareHint)
        #expect(build.record?.stepRunning == "script")
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(!rig.host.isSuspended(rig.builderVM))
        await placed.builds.cancelAll(reason: "the stop")
        gate.set(true)
    }

    @Test func aDrainToStopAsksAgainUntilTheBuildStopsItselfPartWay() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        let connections = Connections(rig, count: 1)
        let (reached, gate) = holdScript(rig)
        let placed = try ToolCacheSuspendBuildTests.Placed(build)
        await placed.builds.start()
        try await waitUntil("the host work") { await placed.builds.readyImages.count == 1 }
        await placed.pass()
        try await waitUntil("the script runs and may be suspended") {
            guard reached.get, let control = await placed.builds.control(rig.image) else {
                return false
            }
            return control.blocker == nil
        }

        await placed.builds.cancelAll(reason: "the stop", suspend: true)
        try await waitUntil("asked again") { connections.checks >= 3 }
        #expect(await placed.builds.suspending == 1)
        build.ahead.set(.seconds(60))
        try await waitUntil("the drain's wait to end") { await placed.builds.suspending == 0 }

        #expect(rig.lines.count("drain to stop: suspending the tool cache build of github") == 1)
        #expect(rig.lines.count("tool cache build of github: the script step still held a network connection 1m after") == 1)
        let attempt = try #require(ToolCacheAttempt.read(ToolCacheGuard.directory(root: rig.root, image: rig.image)))
        #expect(attempt.state == .cancelled && attempt.retryAt == nil)
        #expect(!rig.host.isSuspended(rig.builderVM))
        gate.set(true)
    }

    @Test func aGroupThatCannotBeContinuedAfterTheCheckStopsTheBuildPartWay() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        _ = Connections(rig, count: 1)
        rig.host.onExecCommand("sudo -n kill -CONT") { _, _ in throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "ssh: connect to host: Operation timed out", command: ["ssh"]) }
        let (reached, gate) = holdScript(rig)
        defer { gate.set(true) }
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the script runs and may be suspended") { reached.get && control.blocker == nil }

        #expect(await control.requestSuspend() == .stopped(held))

        let stopped = await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        #expect(stopped?.reason == "the script step's process group could not be continued")
        #expect(rig.host.execCommands.filter { $0.contains("sudo -n kill -CONT") }.count == ToolCacheBuildCycle.continueTries)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github: the script step's process group could not be continued after sand read its network connections (ssh: connect to host: Operation timed out), so sand stops the build part way rather than leave the step stopped; the next build starts again from an empty image") == 1)
        #expect(!rig.host.isListed(rig.builderVM))
        #expect(build.record?.stepRunning == "script")
    }

    // A check that cannot run fails at every request, so its reason reaches the log at once and each refusal.
    @Test func aCheckThatCannotRunIsWarnedOfOnceAndNamedInEachRefusal() async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        rig.host.onExecCommand("lsof -nP -a -g") { _, _ in throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "sudo: a password is required", command: ["ssh"]) }
        let (reached, gate) = holdScript(rig)
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the script runs and may be suspended") { reached.get && control.blocker == nil }
        let unread = "the script step's network connections could not be read (sudo: a password is required)"

        #expect(await control.requestSuspend() == .notNow(unread))
        #expect(await control.requestSuspend() == .notNow(unread))
        build.ahead.set(.seconds(60))
        #expect(await control.requestSuspend() == .stopped(unread))

        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        gate.set(true)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github: the network connections of the script step could not be read (sudo: a password is required), so it counts as holding one and is not suspended for a job") == 1)
        #expect(rig.lines.count("[warning] host.slot tool cache build of github: the script step's network connections still could not be read (sudo: a password is required) 1m after sand first had to refuse to suspend it") == 1)
    }

    // A job that stops waiting takes its 60 seconds with it.
    @Test func aRequestAfterNoJobWaitedHasItsOwn60Seconds() async throws {
        let control = ToolCacheSuspendControl()
        let start = ContinuousClock.now

        #expect(control.refusedForNow(at: start) == .zero)
        #expect(control.refusedForNow(at: start + .seconds(50)) == .seconds(50))
        control.noRequestWaits()
        #expect(control.refusedForNow(at: start + .seconds(70)) == .zero)
        #expect(control.refusedForNow(at: start + .seconds(100)) == .seconds(30))
        control.answer(.suspended(running: 0))
        #expect(control.refusedForNow(at: start + .seconds(200)) == .zero)
    }

    // MARK: A step that fails after a pause

    @Test(arguments: [true, false])
    func aScriptThatFailsAfterAPauseStopsTheBuildPartWayAndOneThatWasNotPausedFails(paused: Bool) async throws {
        let rig = try CycleRig(toolCache: .init(script: script))
        let build = SuspendBuild(rig)
        _ = Connections(rig, count: 0)
        let (reached, gate) = holdScript(rig) {
            ProcessResult(stdout: "", stderr: "curl: (56) Recv failure: Connection reset by peer\n", exitCode: 56)
        }
        let control = ToolCacheSuspendControl()
        let task = build.build(control)
        try await waitUntil("the script runs and may be suspended") { reached.get && control.blocker == nil }
        if paused {
            #expect(isSuspended(await control.requestSuspend()))
            control.grantResume()
            try await waitUntil("the resume") { build.record?.suspended == false && !control.isSuspended }
        }

        gate.set(true)

        if paused {
            await #expect(throws: ToolCacheBuildStopped.self) {
                try await task.value
            }
            #expect(rig.lines.count("[warning] host.slot tool cache build of github: the script step exited with 56 (curl: (56) Recv failure: Connection reset by peer) after the builder was suspended and resumed during it, so the step did not survive its pause; sand stops the build part way rather than count a failure, and the next build starts again from an empty image") == 1)
            #expect(build.record != nil)
        } else {
            let failure = await #expect(throws: ToolCacheBuildFailure.self) {
                try await task.value
            }
            #expect(failure?.step == "script")
            #expect(rig.lines.count("did not survive its pause") == 0)
            #expect(build.record == nil)
        }
    }

    @Test func aStepsRunThatFailsAfterAPauseStopsTheBuildPartWay() async throws {
        let widget = try await WidgetBuild(token: "ghp_firstTok3n")
        _ = Connections(widget.rig, count: 0)
        let (reached, gate) = hold(widget.rig, "SAND_TCB_STEP=steps") {
            ProcessResult(stdout: "", stderr: "step 1 widget-org/setup-widget@v2 failed: fetch failed\n", exitCode: ToolCacheBuilderGuest.Exit.steps.rawValue)
        }
        let control = ToolCacheSuspendControl()
        let task = widget.start(control)
        try await waitUntil("the steps run and may be suspended") { reached.get && control.blocker == nil }
        #expect(isSuspended(await control.requestSuspend()))
        control.grantResume()
        try await waitUntil("the resume") { widget.build.record?.suspended == false && !control.isSuspended }

        gate.set(true)

        await #expect(throws: ToolCacheBuildStopped.self) {
            try await task.value
        }
        #expect(widget.rig.lines.count("tool cache build of widget: the steps step exited with \(ToolCacheBuilderGuest.Exit.steps.rawValue) (step 1 widget-org/setup-widget@v2 failed: fetch failed) after the builder was suspended and resumed during it, so the step did not survive its pause") == 1)
    }

    // MARK: The token after a restart

    enum Token: String, CaseIterable, Sendable {
        case same
        case another
        case none
        // The record is from a sand that kept no digest, and the file holds no token now.
        case unrecorded
    }

    enum Left: String, CaseIterable, Sendable {
        // Suspended during its steps, and resumed by the next sand.
        case suspendedInSteps
        // Stopped for a job while its sealing builder lays the archive folder out, and sealed by the next build.
        case stoppedInSealing
    }

    @Test(arguments: Left.allCases, Token.allCases)
    func theNextBuildScansForTheTokenItsStepsWereGivenOrStartsAgain(left: Left, token: Token) async throws {
        let first = "ghp_firstTok3n"
        let widget = try await WidgetBuild(token: first)
        let rig = widget.rig
        _ = Connections(rig, count: 0)
        let step = left == .suspendedInSteps ? "steps" : "actions"
        let (reached, gate) = hold(rig, "SAND_TCB_STEP=\(step)") {
            succeeded(step == "steps" ? stepsReport() : "SAND_TCB actions repositories=2 archives=2\n")
        }
        let control = ToolCacheSuspendControl()
        let task = widget.start(control)
        try await waitUntil("the \(step) step runs and may be asked to give its place") { reached.get && control.blocker == nil }
        switch left {
        case .suspendedInSteps:
            #expect(isSuspended(await control.requestSuspend()))
            task.cancel()
            _ = try? await task.value
        case .stoppedInSealing:
            #expect(await control.requestSuspend() == .stopped(ToolCacheBuildCycle.sealingStop))
            gate.set(true)
            await #expect(throws: ToolCacheBuildStopped.self) {
                try await task.value
            }
        }
        gate.set(true)
        let record = try #require(widget.build.record)
        #expect(record.stepRunning == step)
        #expect(record.suspended == (left == .suspendedInSteps))
        #expect(record.sealerVM == (left == .stoppedInSealing ? rig.sealerVM : nil))
        #expect(record.stepsTokenSHA256 == ToolCacheBuildSpec.sha256Hex(Data(first.utf8)))
        #expect(try !String(contentsOfFile: rig.files.buildRecord, encoding: .utf8).contains(first))
        let share = try #require(record.share)
        let clones = rig.host.callCount("tart clone")

        switch token {
        case .same:
            break
        case .another:
            try widget.write("ghp_secondTok3n")
        case .none:
            try widget.write(nil)
        case .unrecorded:
            var unrecorded = record
            unrecorded.stepsTokenSHA256 = nil
            try unrecorded.write(to: rig.files.buildRecord)
            try widget.write(nil)
        }
        _ = try await widget.start(ToolCacheSuspendControl()).value

        let steps = rig.guest.steps.filter { $0.id == "steps" }.count
        switch token {
        case .same:
            #expect(rig.lines.count("tool cache build of widget resumed after ") == (left == .suspendedInSteps ? 1 : 0))
            #expect(rig.lines.count("starts again from an empty image") == 0)
            #expect(widget.deliveries == 1)
            #expect(widget.scans == [ToolCacheBuildCycle.tokenPatterns(first)])
            // Only the sealing builder is cloned again.
            #expect(rig.host.callCount("tart clone") == clones + 1)
            // A finished steps step is not run again; one the builder was suspended in is attached to again.
            #expect(steps == (left == .suspendedInSteps ? 2 : 1))
        case .another, .none, .unrecorded:
            let held = switch token {
            case .another: "host.caches.dotComTokenPath has held another token since its steps ran"
            case .unrecorded: "the build record does not say which token from host.caches.dotComTokenPath its steps were given"
            default: "host.caches.dotComTokenPath no longer holds the token its steps were given"
            }
            #expect(rig.lines.count("[warning] host.slot tool cache build of widget: \(held), so the token scan could not look for the right one; the build starts again from an empty image") == 1)
            #expect(rig.host.callCount("tart clone") == clones + 2)
            #expect(!FileManager.default.fileExists(atPath: share))
            #expect(widget.scans == (token == .another ? [ToolCacheBuildCycle.tokenPatterns("ghp_secondTok3n")] : []))
        }
        #expect(widget.build.record == nil)
    }
}
