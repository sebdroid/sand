import Foundation
import Synchronization
import Testing
@testable import sand

// One script entry's warm loop over fakes: a Tart host, script sessions the test ends, a drain command whose answers
// the test picks, and a drain handle whose waits are short.
final class ScriptLoop: Sendable {
    let log = EventLog()
    let lines: LogLines
    let host: FakeVMHost
    let sessions: Sessions
    let handle: WarmDrainHandle
    let runner: Runner
    let control = RunnerControl()
    let drainCommand = DrainCommandFake()
    let secrets: ScriptInputHolder

    init(
        drain: String? = "stop-agent",
        postRun: String? = nil,
        healthCheck: Config.HealthCheck = Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600),
        drainSleep: @escaping WarmDrainHandle.Sleep = { _ in try await Task.sleep(for: .milliseconds(5)) },
        secrets: [ScriptInput.Secret] = [],
        stopAfter: Int? = nil,
        ends: ProcessResult? = nil,
        budget: RunBudget? = nil,
        slots: MacOSSlots? = nil,
        vmName: String = "pool-1",
        hardware: Config.Hardware? = nil,
        memory: MemoryBudget? = nil,
        hostDisk: HostDisk? = nil,
        command: (@Sendable (_ number: Int) async throws -> ProcessResult)? = nil
    ) throws {
        lines = try LogLines()
        self.secrets = ScriptInputHolder(ScriptInput(secrets: secrets))
        host = FakeVMHost(vmName: vmName, log: log)
        sessions = Sessions(log: log)
        if let command {
            let started = Mutex(0)
            host.onStart("agent start") { _ in
                let number = started.withLock { count in
                    count += 1
                    return count
                }
                return ProcessHandle(waitAsync: { try await command(number) }, terminate: {})
            }
        }
        if let ends {
            host.onStart("agent start") { _ in
                ProcessHandle(
                    waitAsync: {
                        guard ends.exitCode == 0 else {
                            throw ProcessRunnerError.failed(exitCode: ends.exitCode, stdout: ends.stdout, stderr: ends.stderr, command: ["ssh", "agent start"])
                        }
                        return ends
                    },
                    terminate: {}
                )
            }
        }
        host.onStart("agent start", withLines: { [sessions] _, lines in sessions.handle(lines) })
        host.onExec("stop-agent") { [drainCommand, lines] _ in
            if let text = drainCommand.heldUntil {
                try await waitUntil("'\(text)' before the drain command answers") { lines.count(text) >= 1 }
            }
            if drainCommand.hangs {
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    drainCommand.wasCancelled()
                    throw error
                }
            }
            if drainCommand.answer() {
                return succeeded()
            }
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "", command: ["ssh"])
        }
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: quiet, pullGate: hostDisk)
        let config = Config.RunnerConfig(
            name: vmName,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"), hardware: hardware, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                guest: slots == nil ? "linux" : "macos"
            ),
            provisioner: .init(
                type: .script,
                script: .init(run: "agent start", secretNames: secrets.map(\.name), drain: drain),
                github: nil
            ),
            preRun: nil,
            postRun: postRun,
            stopAfter: stopAfter,
            healthCheck: healthCheck
        )
        handle = WarmDrainHandle(
            label: "pool-1",
            control: control,
            registrations: nil,
            registrationScope: nil,
            sleep: drainSleep,
            logger: Logger(label: "host.pool-1", minimumLevel: .debug, sink: lines.sink)
        )
        let ending = firstFailureParking(vmName, stopAfter: stopAfter)
        runner = Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: RunnerCache(),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: control,
            vmName: vmName,
            logLabel: vmName,
            logLevel: .debug,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            memory: memory,
            hostDisk: hostDisk,
            drain: handle,
            restartBackoff: RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.001, multiplier: 1),
            scriptInput: self.secrets,
            budget: budget ?? stopAfter.map { RunBudget(limit: $0) },
            parking: ending.parking,
            parkEndsRun: ending.parkEndsRun
        )
    }

    func start() -> Task<Void, Error> {
        let runner = runner
        return Task { try await runner.run() }
    }

    func session(_ number: Int) async throws -> FakeListener {
        try await waitUntil("script session \(number)") { self.sessions.count >= number }
        return sessions.session(number)
    }

    func phase(_ phase: WarmDrainHandle.Phase) async throws {
        try await waitUntil("phase \(phase)") { await self.handle.phase == phase }
    }

    var failureLines: [String] {
        lines.lines.filter { line in ["[error]", "restart scheduled", "reason: provisioner failed"].contains { line.contains($0) } }
    }

    var drainCount: Int {
        drainCommand.calls
    }

    func warnings(_ text: String) -> Int {
        lines.lines.filter { $0.contains("[warning]") && $0.contains(text) }.count
    }
}

// The drain command's answers in order, each true when it found the agent; it fails once they run out.
final class DrainCommandFake: Sendable {
    private let state = Mutex<(answers: [Bool], calls: Int, hangs: Bool, cancelled: Bool, heldUntil: String?)>(([], 0, false, false, nil))

    var calls: Int {
        state.withLock { $0.calls }
    }

    var hangs: Bool {
        state.withLock { $0.hangs }
    }

    var cancelled: Bool {
        state.withLock { $0.cancelled }
    }

    // The drain command answers only once this text is in the log.
    var heldUntil: String? {
        state.withLock { $0.heldUntil }
    }

    func holdUntil(_ text: String) {
        state.withLock { $0.heldUntil = text }
    }

    func hang() {
        state.withLock { $0.hangs = true }
    }

    func wasCancelled() {
        state.withLock { $0.cancelled = true }
    }

    func stops(_ answers: [Bool]) {
        state.withLock { $0.answers = answers }
    }

    func answer() -> Bool {
        state.withLock {
            $0.calls += 1
            return $0.answers.isEmpty ? false : $0.answers.removeFirst()
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ScriptEntryRunTests {
    // MARK: The command

    @Test func theCommandGetsItsVMNameAndAnEmptyPipeWhenItHasNoSecrets() async throws {
        let loop = try ScriptLoop()
        let task = loop.start()
        let script = try await loop.session(1)

        let remote = try #require(loop.host.remoteCommands.first { $0.contains("agent start") })
        #expect(remote.contains("export SAND_VM_NAME="))
        #expect(remote.contains("pool-1"))
        #expect(loop.host.standardInputs.map(\.data) == [Data()])
        #expect(loop.lines.count("[executing]") >= 1 && loop.lines.count("SAND_VM_NAME") == 0)

        script.end(exitCode: 0)
        try await waitUntil("a second VM") { loop.sessions.count >= 2 }
        task.cancel()
        _ = await task.result
    }

    @Test func aCommandThatExitsZeroIsReplacedAtOnceAndOneThatFailsAfterTheBackoff() async throws {
        let loop = try ScriptLoop()
        let task = loop.start()
        try await loop.session(1).end(exitCode: 0)
        try await loop.session(2).end(exitCode: 3)
        _ = try await loop.session(3)

        #expect(loop.lines.count("provisioner failed, restarting VM") == 1)
        #expect(loop.lines.count("restart scheduled") == 1)
        task.cancel()
        _ = await task.result
    }

    // MARK: Host limits

    // Counted as a warm runner of its type is: memory at 1.05 times and cores in the ledger, a disk allowance from the
    // boot until the command starts, and all of it given back when the loop ends under stopAfter.
    @Test func aScriptEntrysVMHoldsItsMemoryCoresAndDiskAsAWarmRunnerDoesAndALoopThatEndsUnderStopAfterGivesThemBack() async throws {
        let gib = DiskLimit.bootAllowanceBytes
        let free = 50 * gib
        let memory = MemoryBudget(budgetMb: 16384, coreBudget: 6, warmReservations: [("pool-1", MemoryLimit.counted(4096))], warmCores: ["pool-1": 2])
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: free), tartHome: TemporaryFolders.path("tart"))
        let loop = try ScriptLoop(
            budget: RunBudget(limit: 2),
            hardware: Config.Hardware(ramGb: 4, cpuCores: 2, display: nil, audio: nil),
            memory: memory,
            hostDisk: disk
        )
        let pending = EventLog()
        loop.host.onTart("clone") { _ in pending.append("free \(await disk.view().freeBytes)") }
        let task = loop.start()

        let first = try await loop.session(1)
        #expect(await memory.view().holders == [.init(name: "pool-1", mb: 4301, kind: .warm, cores: 2)])
        #expect(await memory.view().freeCores == 4)
        #expect(await disk.view().freeBytes == free)
        first.end(exitCode: 0)
        try await loop.session(2).end(exitCode: 0)
        try await task.value

        #expect(pending.entries == ["free \(free - gib)", "free \(free - gib)"])
        #expect(await memory.view().holders.isEmpty)
        #expect(await memory.view().freeCores == 6)
        #expect(await memory.view().freeMb == 16384)
        #expect(await disk.view().freeBytes == free)
    }

    @Test func aLoopParkedForMemoryGivesItsClaimBackSoTheTypesOtherLoopRunsEveryRun() async throws {
        let budget = RunBudget(limit: 2)
        let parked = try ScriptLoop(
            budget: budget,
            hardware: Config.Hardware(ramGb: 32, cpuCores: nil, display: nil, audio: nil),
            memory: MemoryBudget(budgetMb: 16384, warmReservations: [("pool-1", MemoryLimit.counted(32 * 1024))])
        )
        let other = try ScriptLoop(budget: budget, vmName: "pool-2")
        let waiting = parked.start()
        try await waitUntil("the parking line") { parked.lines.count("pool-1 needs 33.6 GB, more than the 16 GB for guests on this Mac") == 1 }

        let running = other.start()
        try await other.session(1).end(exitCode: 0)
        try await other.session(2).end(exitCode: 0)
        try await running.value

        #expect(await budget.finished == 2)
        #expect(parked.log.count("tart clone") == 0)
        waiting.cancel()
        _ = await waiting.result
    }

    // MARK: Secrets

    @Test func secretsArriveOnStandardInputInOrderAndNeverInAnArgument() async throws {
        let loop = try ScriptLoop(secrets: [.init(name: "A_TOKEN", value: "alpha-secret"), .init(name: "B_TOKEN", value: "beta secret")])
        let task = loop.start()
        let script = try await loop.session(1)

        #expect(loop.host.standardInputs.map(\.data) == [Data("alpha-secret\nbeta secret\n".utf8)])
        let arguments = try #require(loop.host.startedSSHArguments.first { $0.last?.contains("agent start") == true })
        #expect(!arguments.contains { $0.contains("alpha-secret") || $0.contains("beta secret") })
        let remote = try #require(arguments.last)
        let first = try #require(remote.range(of: "read -r A_TOKEN"))
        let second = try #require(remote.range(of: "read -r B_TOKEN"))
        #expect(first.lowerBound < second.lowerBound)
        #expect(remote.contains("export A_TOKEN") && remote.contains("export B_TOKEN"))
        #expect(!loop.lines.lines.contains { $0.contains("alpha-secret") })

        script.end(exitCode: 0)
        task.cancel()
        _ = await task.result
    }

    @Test func aSecretTheCommandPrintsIsRedactedInTheLog() async throws {
        let loop = try ScriptLoop(secrets: [.init(name: "TOKEN", value: "alpha-secret")], ends: ProcessResult(stdout: "token alpha-secret\n", stderr: "also alpha-secret\n", exitCode: 0))
        let task = loop.start()
        try await waitUntil("the command's output") { loop.lines.count("[REDACTED]") >= 2 }

        #expect(!loop.lines.lines.contains { $0.contains("alpha-secret") })
        task.cancel()
        _ = await task.result
    }

    // A config change that needs no reload puts new values in the holder: a command already running keeps the ones it
    // started with, down to what its log hides, and the next VM gets the new ones.
    @Test func newValuesReachTheNextVMWhileTheRunningCommandKeepsItsOwn() async throws {
        let swapped = Latch()
        let loop = try ScriptLoop(secrets: [.init(name: "TOKEN", value: "old-secret")], command: { number in
            if number == 1 {
                await swapped.wait()
            }
            let value = number == 1 ? "old-secret" : "new-secret"
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "rejected \(value)\n", command: ["ssh", "agent start"])
        })
        let task = loop.start()
        try await waitUntil("the first command") { loop.host.standardInputs.count == 1 }
        #expect(loop.secrets.adopt(ScriptInput(secrets: [.init(name: "TOKEN", value: "new-secret")])) == ["TOKEN"])
        swapped.open()
        // The third command starts once the second one's failure is logged.
        try await waitUntil("a third command") { loop.host.standardInputs.count >= 3 }
        task.cancel()
        _ = await task.result

        #expect(loop.host.standardInputs.prefix(2).map(\.data) == [Data("old-secret\n".utf8), Data("new-secret\n".utf8)])
        #expect(!loop.lines.lines.contains { $0.contains("old-secret") || $0.contains("new-secret") })
    }

    // The failure's error, which holds the command's standard error, is logged and kept as the park's reason.
    @Test func aSecretInTheErrorOfAFailedCommandIsRedactedWhereverTheErrorGoes() async throws {
        let loop = try ScriptLoop(secrets: [.init(name: "TOKEN", value: "alpha-secret")], stopAfter: 1, ends: ProcessResult(stdout: "", stderr: "rejected alpha-secret\n", exitCode: 1))

        #expect(await firstFailure(loop.runner) == "script: exit 1: rejected [REDACTED]")
        #expect(loop.lines.count("rejected [REDACTED]") >= 1)
        #expect(!loop.lines.lines.contains { $0.contains("alpha-secret") })
    }

    // MARK: Drains

    // A script entry without stopAfter runs the loop that keeps no count, and one with it the loop that draws on its budget.
    static let budgets: [Int?] = [nil, 100]

    @Test(arguments: [DrainPurpose.reload, .stop], Self.budgets)
    func aDrainRunsTheDrainCommandOnceAndWaitsForTheScriptWhoseExitIsNoRun(_ purpose: DrainPurpose, _ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(budget: budget)
        loop.drainCommand.stops([true])
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain(purpose: purpose)
        try await waitUntil("the drain command") { await loop.handle.scriptDrained }
        #expect(await loop.handle.advance() == .busy)

        script.end(exitCode: 0)
        try await loop.phase(.parked)
        #expect(loop.drainCount == 1)
        if let budget {
            #expect(await budget.finished == 0)
        }
        #expect(loop.sessions.count == 1)
        #expect(loop.failureLines.isEmpty, "\(loop.failureLines)")
        task.cancel()
        _ = await task.result
    }

    // The command can still be starting, so a drain command that finds no agent runs again until one exits 0.
    @Test func aDrainThatBeginsBeforeTheAgentIsReadyRunsTheCommandAgainUntilItExitsZero() async throws {
        let loop = try ScriptLoop()
        loop.drainCommand.stops([false, false, true])
        let task = loop.start()
        try await loop.phase(.busy)

        await loop.handle.drain()
        let script = try await loop.session(1)
        try await waitUntil("three drain commands") { loop.drainCount >= 3 }
        try await waitUntil("the drain command to stop the agent") { await loop.handle.scriptDrained }

        script.end(exitCode: 0)
        try await loop.phase(.parked)
        #expect(loop.drainCount == 3)
        #expect(loop.warnings("drain command failed") == 1)
        task.cancel()
        _ = await task.result
    }

    @Test(arguments: Self.budgets)
    func aDrainCommandThatKeepsFailingLeavesTheDrainWaitingForTheScript(_ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(budget: budget)
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("three drain commands") { loop.drainCount >= 3 }
        #expect(await loop.handle.advance() == .busy)
        #expect(await !loop.handle.scriptDrained)
        #expect(loop.warnings("drain command failed") == 1)

        script.end(exitCode: 0)
        try await loop.phase(.parked)
        if let budget {
            #expect(await budget.finished == 1)
        }
        task.cancel()
        _ = await task.result
    }

    @Test(arguments: Self.budgets)
    func withoutADrainCommandADrainWaitsForTheScriptAsBefore(_ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(drain: nil, budget: budget)
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        #expect(await loop.handle.advance() == .busy)

        script.end(exitCode: 0)
        try await loop.phase(.parked)
        #expect(loop.drainCount == 0)
        if let budget {
            #expect(await budget.finished == 1)
        }
        task.cancel()
        _ = await task.result
    }

    @Test(arguments: Self.budgets)
    func aNonZeroExitAfterTheDrainCommandIsNoFailure(_ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(budget: budget)
        loop.drainCommand.stops([true])
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("the drain command") { await loop.handle.scriptDrained }
        script.end(exitCode: 255)
        try await loop.phase(.parked)
        #expect(loop.failureLines.isEmpty, "\(loop.failureLines)")
        if let budget {
            #expect(await budget.finished == 0)
        }
        task.cancel()
        _ = await task.result
    }

    // A reload that is called off must not tell the agent to stop after all, so a drain command still running goes.
    @Test func aCalledOffDrainCutsShortADrainCommandThatStillRuns() async throws {
        let loop = try ScriptLoop()
        loop.drainCommand.hang()
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("a drain command") { loop.host.execCommands.contains { $0.contains("stop-agent") } }
        await loop.handle.callOff()
        try await waitUntil("the drain command to be cut short") { loop.warnings("drain command failed") == 1 }
        #expect(loop.drainCommand.cancelled)
        // The drain command's own 30-second limit would also cut it, and its warning would say so.
        #expect(loop.lines.count("timed out after") == 0)

        script.end(exitCode: 0)
        try await waitUntil("a second VM") { loop.sessions.count >= 2 }
        task.cancel()
        _ = await task.result
    }

    // A drain command that exited 0 has told the agent to finish, which a call-off, such as one for a change that needs
    // no reload, cannot take back: the script's exit ends the VM uncounted, and the next VM boots.
    @Test(arguments: Self.budgets)
    func aCalledOffDrainWhoseCommandAlreadyExitedZeroStillEndsThatVMAsDrained(_ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(budget: budget)
        loop.drainCommand.stops([true])
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("the drain command to exit 0") { await loop.handle.scriptDrained }
        await loop.handle.callOff()
        script.end(exitCode: 0)
        try await waitUntil("a second VM") { loop.sessions.count >= 2 }

        if let budget {
            #expect(await budget.finished == 0)
        }
        #expect(loop.drainCount == 1)
        #expect(loop.failureLines.isEmpty, "\(loop.failureLines)")
        task.cancel()
        _ = await task.result
    }

    // The wait between two drain commands lasts until it is cancelled, so the count cannot move unless the loop goes on.
    @Test func aCalledOffDrainStopsRunningTheDrainCommand() async throws {
        let waits = Mutex((started: 0, cancelled: 0))
        let loop = try ScriptLoop(drainSleep: { _ in
            waits.withLock { $0.started += 1 }
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch {
                waits.withLock { $0.cancelled += 1 }
                throw error
            }
        })
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("the wait after the first drain command") { waits.withLock { $0.started } == 1 }
        await loop.handle.callOff()
        try await waitUntil("the wait to be cut short") { waits.withLock { $0.cancelled } == 1 }
        #expect(loop.drainCount == 1)
        #expect(waits.withLock { $0.started } == 1)
        #expect(await !loop.handle.scriptDrained)

        script.end(exitCode: 0)
        try await waitUntil("a second VM") { loop.sessions.count >= 2 }
        task.cancel()
        _ = await task.result
    }

    // An idle agent exits as soon as the drain command signals it, often before that command's own ssh returns.
    @Test(arguments: [Int32(0), 143], Self.budgets)
    func aScriptThatExitsBeforeItsDrainCommandAnswersWaitsForTheAnswer(_ exitCode: Int32, _ limit: Int?) async throws {
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(budget: budget)
        loop.drainCommand.stops([true])
        loop.drainCommand.holdUntil("waiting for the drain command")
        let task = loop.start()
        let script = try await loop.session(1)
        try await loop.phase(.busy)

        await loop.handle.drain()
        try await waitUntil("a drain command") { loop.host.execCommands.contains { $0.contains("stop-agent") } }
        script.end(exitCode: exitCode)
        try await loop.phase(.parked)

        if let budget {
            #expect(await budget.finished == 0)
        }
        #expect(loop.failureLines.isEmpty, "\(loop.failureLines)")
        task.cancel()
        _ = await task.result
    }

    @Test func aDrainCommandThatHangsIsCutShortAtItsLimit() async throws {
        let host = FakeVMHost(vmName: "lifecycle")
        let cancelled = Mutex(false)
        host.onExec("stop-agent") { _ in
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch {
                cancelled.withLock { $0 = true }
                throw error
            }
            return succeeded()
        }
        let lifecycle = makeLifecycle(host: host, control: RunnerControl())
        let client = SSHClient(processRunner: host, host: "10.0.0.2", config: .standard, askpassPath: "/usr/bin/true")

        let stopped = await lifecycle.runDrainCommand("stop-agent", ssh: client, attempt: 1, limit: 0.05)

        #expect(!stopped)
        #expect(cancelled.withLock { $0 })
    }

    // The command's exit ends the VM, so a probe after it, which finds the agent gone, does not turn a clean run into a
    // failure.
    @Test(arguments: Self.budgets)
    func aHealthCheckThatFailsAfterTheCommandExitedLeavesTheRunClean(_ limit: Int?) async throws {
        let probe = Mutex((agentGone: false, failed: false))
        let budget = limit.map { RunBudget(limit: $0) }
        let loop = try ScriptLoop(postRun: "post-cleanup", healthCheck: Config.HealthCheck(command: "probe-health", interval: 0.01, delay: 0), budget: budget)
        loop.host.onExec("probe-health") { _ in
            let gone = probe.withLock { state in
                state.failed = state.failed || state.agentGone
                return state.agentGone
            }
            return succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:\(gone ? 1 : 0)\n")
        }
        // The cleanup takes until the health check has stopped or a probe has found the agent gone.
        loop.host.onExec("post-cleanup") { [lines = loop.lines] _ in
            probe.withLock { $0.agentGone = true }
            try await waitUntil("the health check to stop or fail") {
                lines.count("healthCheck task cancel requested") >= 1 || probe.withLock { $0.failed }
            }
            return succeeded()
        }
        let task = loop.start()
        let script = try await loop.session(1)
        try await waitUntil("a passing probe") { loop.host.execCommands.filter { $0.contains("probe-health") }.count >= 2 }

        script.end(exitCode: 0)
        _ = try await loop.session(2)

        if let budget {
            #expect(await budget.finished == 1)
        }
        #expect(loop.lines.count("health check failed") == 0 && loop.lines.count("restart scheduled") == 0)
        task.cancel()
        _ = await task.result
    }
}

@Suite(.removesTemporaryFolders)
struct ScriptEntryPlanTests {
    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    private let mixed = """
    runnerTypes:
      - { name: mac, vm: { source: { type: oci, image: example/mac:1 }, guest: macos } }
      - { name: agent, vm: { source: { type: oci, image: example/agent:1 }, guest: linux } }
    github:
      - { appId: 1, privateKeyPath: /dev/null, organizations: [acme], offers: [mac], overrides: [{ runnerType: mac, warm: 1, maxRunners: 1 }] }
    script:
      - { name: pool, runnerType: agent, run: x, warm: 2 }
      - { name: other, runnerType: agent, run: y }
      - { name: idle, runnerType: mac, run: z, warm: 0 }
    """

    @Test func scriptVMsComeAfterWarmRoutes() throws {
        let config = try load(mixed)
        let plan = RunPlan(config: config, only: [], guest: { $0.guestOverride })

        #expect(plan.warm.map(\.config.name) == ["mac-warm1", "pool-1", "pool-2", "other-1"])
        #expect(plan.warm.map(\.routeIndex).suffix(3) == [nil, nil, nil])
        #expect(plan.warm.map(\.scriptEntry) == [nil, 0, 0, 1])
        let script = try #require(plan.warm.last?.config.provisioner.script)
        #expect(script.run == "y")
        #expect(!plan.servesOnDemand)
    }

    @Test func onlyServesAScriptEntryByItsName() throws {
        let config = try load(mixed)
        let plan = RunPlan(config: config, only: ["POOL"], guest: { $0.guestOverride })

        #expect(plan.warm.map(\.config.name) == ["pool-1", "pool-2"])
        #expect(RunPlan(config: config, only: ["agent"], guest: { $0.guestOverride }).warm.isEmpty)
        #expect(ConfigValidator().validateOnly(["pool", "agent"], config: config).isEmpty)
        #expect(ConfigValidator().validateOnly(["nope"], config: config).map(\.message) == [
            "--only: unknown runner type or script entry 'nope'; known: mac, agent, pool, other, idle."
        ])
    }

    @Test func theTypeImageIsPreparedOnce() throws {
        let config = try load(mixed)

        #expect(RunPlan.preparedSources(config: config, only: []).map(\.source.resolvedSource) == ["example/mac:1", "example/agent:1"])
        #expect(RunPlan.preparedSources(config: config, only: ["pool", "other"]).map(\.label) == ["agent"])
        #expect(RunPlan.preparedSources(config: config, only: ["idle"]).isEmpty)
    }

    @Test func aConfigWithOnlyTypesAndScriptEntriesHasSomethingToServeUnlessNoEntryKeepsAVM() throws {
        let serving = try load("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - { name: pool, runnerType: agent, run: x }
        """)
        #expect(Run.nothingToServe(serving) == nil)
        #expect(Run.nothingToServe(serving, only: ["agent"]) == "Nothing to serve: no github entry offers agent, and --only names no script entry that keeps a VM running. Script entries are served by their own names: pool. sand validate shows how the config resolves.")

        let idle = try load("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - { name: pool, runnerType: agent, run: x, warm: 0 }
        """)
        #expect(Run.nothingToServe(idle) == "Nothing to serve: no github entry offers agent, and no script entry keeps a VM running. Script entries are served by their own names: pool. sand validate shows how the config resolves.")
    }

    @Test func aReloadNamesTheScriptEntriesThatChanged() {
        let old = Data("script:\n  - { name: pool, run: x }\n  - { name: gone, run: x }\n".utf8)
        let new = Data("script:\n  - { name: pool, run: y }\n  - { name: fresh, run: x }\n".utf8)
        let change = ConfigChange.between(old: old, new: new)
        #expect(change.script == .init(added: ["fresh"], removed: ["gone"], changed: ["pool"]))
        #expect(change.summary == "script entries added fresh; removed gone; changed pool.")
        #expect(ConfigChange.between(old: old, new: old).isEmpty)
    }
}
