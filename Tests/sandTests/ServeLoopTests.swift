import ArgumentParser
import Foundation
import Security
import Synchronization
import Testing
@testable import sand

private final class LoopFixture: Sendable {
    let log = EventLog()
    let lines: LogLines
    let file = FakeConfigFile(ReloadSamples.first)
    let checker = FakeChecker()
    let ticks = TickGate()
    let replacer: FakeReplacer
    let setups = Mutex<[FakeSetup]>([])
    let starts = Mutex<[ConfigSnapshot]>([])
    let shutdownWaits = Mutex(0)
    let drainsFinished = Mutex(0)
    let directory = TemporaryFolders.path("loop").appendingPathComponent("state/sand")
    let current = CurrentRun()
    let manual = ManualDemandClock()
    let controller: ReloadController

    init(watch: Bool = false) throws {
        lines = try LogLines()
        replacer = FakeReplacer(log: log)
        let ticks = ticks
        controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            watch: watch,
            read: file.read,
            checker: checker,
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: manual.clock,
            sleep: { duration in
                if duration == ReloadController.tickInterval {
                    try await ticks.wait()
                }
            },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
    }

    func loop(
        replacement: SignalHandler.ReplaceOutcome? = nil,
        stopHangs: Bool = false,
        stopHeld: Bool = false,
        launchPath: String? = "/usr/local/bin/sand",
        makeFails: Bool = false,
        exits: Bool = true,
        keys: GitHubAppKeys = GitHubAppKeys(),
        secrets: ScriptInputs = ScriptInputs(),
        parks: TypeParks? = nil,
        parkFile: ParkFile? = nil,
        serveLock: Int32? = nil
    ) -> ServeLoop {
        ServeLoop(
            controller: controller,
            makeSetup: { [self] config, runs in
                if makeFails {
                    log.append("make failed")
                    throw CommandFailure(problems: ["github github.com: privateKeyCommand: /bin/sh was stopped because sand is shutting down"])
                }
                let setup = setups.withLock { all -> FakeSetup in
                    let setup = FakeSetup(number: all.count + 1, config: config, carriedRuns: runs, log: log, stopHangs: stopHangs && all.isEmpty, stopHeld: stopHeld && all.isEmpty, keys: keys, secrets: secrets, parks: parks,
                        parkFile: all.isEmpty ? parkFile : nil
                    )
                    all.append(setup)
                    return setup
                }
                log.append("make \(setup.number)")
                return setup
            },
            current: current,
            replacer: replacer,
            guardReplacement: { body in replacement ?? .failed(body()) },
            waitForShutdown: { [self] in shutdownWaits.withLock { $0 += 1 } },
            launchPath: launchPath,
            arguments: ["/usr/local/bin/sand", "run", "--config", ReloadSamples.path],
            environment: ["PATH": "/usr/bin:/bin"],
            stateDirectory: directory,
            serveLock: serveLock,
            sleep: { _ in
                if !stopHangs {
                    try await Task.sleep(for: .seconds(3_600))
                }
            },
            started: { [self] snapshot in starts.withLock { $0.append(snapshot) } },
            exitsAfterStop: { exits },
            drainFinished: { [self] in drainsFinished.withLock { $0 += 1 } },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
    }

    // The file a run writes once a unit is parked until a reload.
    func parkedFile() throws -> ParkFile {
        let file = ParkFile(stateDirectory: directory, pid: 4242)
        try file.write([.script("slot"): Park(failures: 1, lastVM: "slot-1", lastError: "provisioner failed", since: Date(), until: nil, untilDate: nil)])
        #expect(FileManager.default.fileExists(atPath: file.url.path))
        return file
    }

    func setup(_ number: Int) -> FakeSetup? {
        setups.withLock { $0.count >= number ? $0[number - 1] : nil }
    }

    func waitFor(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @Sendable () async -> Bool) async throws {
        if try await eventually(condition) {
            return
        }
        Issue.record("timed out waiting for \(what); events: \(log.entries)", sourceLocation: sourceLocation)
        throw CancellationError()
    }

    // A SIGUSR1, then a tick once the drain has begun, which finds it quiet and stops.
    func drainToStop(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("the first setup", sourceLocation: sourceLocation) { self.setup(1) != nil && self.ticks.waiting > 0 }
        controller.drainToStop()
        try await waitFor("the drain to stop", sourceLocation: sourceLocation) { await self.setup(1)?.fakeDrain.events == ["begin stop"] }
        ticks.fire()
    }

    // A SIGHUP, then a tick once the drain has begun, which finds it quiet and restarts.
    func reload(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor("the first setup", sourceLocation: sourceLocation) { self.setup(1) != nil && self.ticks.waiting > 0 }
        controller.hangup()
        try await waitFor("the drain", sourceLocation: sourceLocation) { await self.setup(1)?.fakeDrain.events == ["begin"] }
        ticks.fire()
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ServeLoopTests {
    // The new image takes serve.lock over by its number, so no sand prepare can start between the two images.
    @Test func aRestartPassesServeLockOnByItsDescriptor() async throws {
        let f = try LoopFixture()
        f.file.set(ReloadSamples.second)
        let loop = f.loop(serveLock: 7)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        try await f.reload()
        try await f.waitFor("the second setup") { f.setup(2) != nil }

        let call = try #require(f.replacer.all.first)
        #expect(call.inheriting == [7])
        let carry = try #require(call.environment[ReloadCarry.variable].flatMap { try? JSONDecoder().decode(ReloadCarry.self, from: Data($0.utf8)) })
        #expect(carry.serveLock == 7)
        f.setup(2)?.finished.open()
        try await running.value
    }

    @Test func aRestartStopsThenClosesThenReplacesAndAFailedReplaceStartsAgainHere() async throws {
        let f = try LoopFixture()
        f.file.set(ReloadSamples.second)
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        await f.setup(1)?.fakeDrain.setRuns([RunBudget.key(runnerType: "box"): 1])
        try await f.reload()

        try await f.waitFor("the second setup") { f.setup(2) != nil }
        let order = ["make 1", "restart stop 1", "close 1", "replace", "make 2"].map { f.log.first($0) ?? -1 }
        #expect(order == order.sorted() && !order.contains(-1), "\(f.log.entries)")
        #expect(f.log.count("close 1") == 1)

        let call = try #require(f.replacer.all.first)
        #expect(call.path == "/usr/local/bin/sand")
        #expect(call.arguments == ["/usr/local/bin/sand", "run", "--config", ReloadSamples.path])
        #expect(call.environment["PATH"] == "/usr/bin:/bin")
        let carry = try #require(call.environment[ReloadCarry.variable].flatMap { try? JSONDecoder().decode(ReloadCarry.self, from: Data($0.utf8)) })
        #expect(carry.runs == [RunBudget.key(runnerType: "box"): 1])
        #expect(carry.sha256 == ReloadSamples.snapshot(ReloadSamples.second).sha256)
        #expect(!FileManager.default.fileExists(atPath: carry.file))

        #expect(f.setup(2)?.carriedRuns == [RunBudget.key(runnerType: "box"): 1])
        #expect(f.setup(2)?.config.runnerTypes.first?.stopAfter == 3)
        #expect(f.starts.withLock { $0 } == [ReloadSamples.snapshot(ReloadSamples.second)])
        #expect(f.lines.count("cannot restart with /usr/local/bin/sand: no such file or directory") == 1)
        #expect(f.lines.count("reload: started again in this process; /usr/local/bin/sand was not run") == 1)
        #expect(await f.controller.running == ReloadSamples.snapshot(ReloadSamples.second))

        f.setup(2)?.finished.open()
        try await running.value
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    @Test func aChangeThatNeedsNoReloadKeepsTheSetupItsCountsAndTakesItsKeysAndSecretsAndLiftsTheirParks() async throws {
        let directory = try TemporaryFolders.make("loop-key")
        let path = directory.appendingPathComponent("app.pem").path
        let use = GitHubAppKeys.Use(source: .file(path), owners: [.server("github work")])
        func load(_ key: GeneratedRSAKey) async throws -> GitHubAppKeys {
            try Data(key.pem.utf8).writeUnsynced(to: URL(fileURLWithPath: path))
            return try await GitHubAppKeys.load([use])
        }
        let token = directory.appendingPathComponent("token")
        let scripted = ReloadSamples.config("""
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 9 }
            script:
              - { name: pool, runnerType: agent, run: x, secrets: { TOKEN: { path: \(token.path) } } }
            """)
        func secrets(_ value: String) async throws -> ScriptInputs {
            try Data(value.utf8).writeUnsynced(to: token)
            return try await ScriptInputs.load(config: scripted, only: [])
        }
        let first = sharedRSAKey
        let second = otherSharedRSAKey
        let keys = try await load(first)
        let values = try await secrets("token-1")
        let commented = "# the slot runner\n" + ReloadSamples.first
        let parks = TypeParks(rules: [.script("pool"): ParkRule(after: 1, duration: nil)], file: nil, logger: Logger(label: "sand.park", minimumLevel: .critical))
        #expect(await parks.failed(.script("pool"), vm: "pool-1", error: "script: exit 1: token rejected") != nil)
        let f = try LoopFixture(watch: true)
        f.checker.answer(commented, .valid(ReloadSamples.config(commented), keys: try await load(second), secrets: try await secrets("token-2")))
        let loop = f.loop(keys: keys, secrets: values, parks: parks)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        await f.setup(1)?.fakeDrain.setRuns([RunBudget.key(runnerType: "box"): 2, RunBudget.key(runnerType: "agent"): 4])
        f.file.set(commented)
        f.ticks.fire()
        try await f.waitFor("the change") { await f.controller.running == ReloadSamples.snapshot(commented) }

        #expect(f.log.entries.filter { !$0.hasPrefix("run ") } == ["make 1"])
        #expect(await f.setup(1)?.fakeDrain.events == [])
        #expect(f.lines.count("running it without a reload") == 1)
        let current = keys.holder(for: .file(path)).flatMap { SecKeyCopyPublicKey($0.current) }.flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
        #expect(current == SecKeyCopyExternalRepresentation(second.publicKey, nil) as Data?)
        #expect(values.holder(for: "pool")?.current.values == ["token-2"])
        #expect(f.lines.count("loaded a new value from secrets.TOKEN.path of script pool") == 1)
        #expect(await parks.park(of: .script("pool")) == nil)

        // The runs counted before it, of each runner type, still reach the next restart.
        f.file.set(ReloadSamples.second)
        try await f.waitFor("the tick to be taken") { f.ticks.waiting > 0 }
        f.ticks.fire()
        try await f.waitFor("the second setup") { f.setup(2) != nil }
        #expect(f.setup(2)?.carriedRuns == [RunBudget.key(runnerType: "box"): 2, RunBudget.key(runnerType: "agent"): 4])
        f.setup(2)?.finished.open()
        try await running.value
    }

    // A signal stops a key command that the setup is waiting for, so the failure must not exit before the shutdown does.
    @Test func aSetupThatFailsWaitsForAShutdownUnderWay() async throws {
        let f = try LoopFixture()
        let loop = f.loop(makeFails: true)

        await #expect(throws: CommandFailure.self) { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }

        #expect(f.log.entries == ["make failed"])
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    @Test func aSignalShutdownUnderWayIsLeftToEndTheProcess() async throws {
        let f = try LoopFixture()
        let loop = f.loop(replacement: .shutdownUnderway)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()

        try await running.value
        #expect(f.setup(2) == nil)
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    @Test func aCleanupPastItsLimitFollowedByAFailedReplaceExitsOne() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHangs: true)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()

        await #expect(throws: ExitCode(EXIT_FAILURE)) { try await running.value }
        #expect(f.log.count("replace") == 1)
        #expect(f.setup(2) == nil)
        #expect(f.lines.count("the runners did not stop within 45s") == 1)
    }

    @Test func withoutALaunchPathTheRestartHappensInThisProcess() async throws {
        let f = try LoopFixture()
        let loop = f.loop(launchPath: nil)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()

        try await f.waitFor("the second setup") { f.setup(2) != nil }
        #expect(f.log.count("replace") == 0)
        f.setup(2)?.finished.open()
        try await running.value
    }

    // MARK: Draining to stop

    @Test func aDrainToStopStopsTheVMsClosesTheSetupAndReturnsInTheForeground() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.drainToStop()

        try await running.value
        let order = ["make 1", "stop 1", "close 1"].map { f.log.first($0) ?? -1 }
        #expect(order == order.sorted() && !order.contains(-1), "\(f.log.entries)")
        #expect(f.log.count("replace") == 0)
        #expect(f.setup(2) == nil)
        #expect(f.lines.count("drain to stop: done; the VMs are stopped; exiting") == 1)
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    @Test func aDrainToStopThatLeavesVMsOrRecordsNamesThemInItsDoneLine() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        f.setup(1)?.left.withLock { $0 = LeftBehind(runningVMs: ["slot"], records: ["macos-27-od1"]) }
        try await f.drainToStop()

        try await running.value
        #expect(f.lines.count("drain to stop: done; VMs still run: slot, and may hold a job; the state file still records macos-27-od1 for the next start; exiting") == 1)
    }

    // A stopped sand serves nothing, so it gives serve.lock back and sand prepare may build while it waits.
    @Test func aSandThatWaitsToBeStoppedGivesServeLockBack() async throws {
        let f = try LoopFixture()
        let released = Box(false)
        var loop = f.loop(exits: false)
        loop.releaseServeLock = { released.set(true) }
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        #expect(!released.get)
        try await f.drainToStop()
        try await f.waitFor("serve.lock to go back") { released.get }
        running.cancel()
        try await running.value
    }

    @Test func underASupervisorTheStoppedSandWaitsAndASignalFindsNothingLeftToStop() async throws {
        let f = try LoopFixture()
        let loop = f.loop(exits: false)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.drainToStop()
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; the VMs are stopped; waiting to be stopped, since a supervisor would start sand again") == 1 }

        f.controller.hangup()
        try await f.waitFor("the answer of the waiting sand") { f.lines.count("drain to stop: SIGHUP ignored") == 1 }
        f.controller.drainToStop()
        try await f.waitFor("the answer to a second SIGUSR1") { f.lines.count("drain to stop: SIGUSR1 again; sand is already stopped") == 1 }
        await f.current.stop()
        #expect(await !f.current.cutOffJobs)
        #expect(f.log.count("stop 1") == 1)
        #expect(f.log.count("close 1") == 1)

        running.cancel()
        try await running.value
    }

    @Test func aCleanupPastItsLimitDuringADrainToStopExitsOneWithoutTheDoneLine() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHangs: true)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.drainToStop()

        await #expect(throws: ExitCode(EXIT_FAILURE)) { try await running.value }
        #expect(f.log.count("replace") == 0)
        #expect(f.lines.count("drain to stop: incomplete; the runners did not stop within 45s; sand exits without them, and the next start cleans up what is left") == 1)
        #expect(f.lines.count("drain to stop: done") == 0)
        #expect(f.drainsFinished.withLock { $0 } == 0)
    }

    @Test func aSIGUSR1DuringTheReloadsRestartStopsInsteadOfReplacing() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHeld: true)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()
        try await f.waitFor("the restart's stop") { f.log.count("restart stop 1") == 1 }

        f.controller.drainToStop()
        f.setup(1)?.stopGate.open()
        try await f.waitFor("the end of the loop") { f.lines.count("drain to stop: done") == 1 || f.setup(2) != nil }
        f.setup(2)?.finished.open()
        _ = try? await running.value
        #expect(f.log.count("replace") == 0)
        #expect(f.setup(2) == nil)
        #expect(f.lines.count("drain to stop: SIGUSR1 during the reload's restart; sand stops once its VMs have stopped, without restarting") == 1)
        #expect(f.lines.count("drain to stop: done; the VMs are stopped; exiting") == 1)
    }

    @Test(arguments: [true, false])
    func aSIGTERMDuringADrainToStopStopsAtOnceWithoutWaitingForTheJob(cutsOff: Bool) async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        f.setup(1)?.cutsOff.withLock { $0 = cutsOff }
        await f.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        f.controller.drainToStop()
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }

        await f.current.stop()
        #expect(await f.current.cutOffJobs == cutsOff)
        #expect(f.log.count("stop 1") >= 1)
        #expect(f.lines.count("drain to stop: no job is running") == 0)
        // The signal shutdown ends the process; here the loop goes on to wait for it.
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    // The signal shares the stop that ends the drain instead of starting a second one.
    @Test func aSIGTERMDuringTheLastStopWaitsForThatStop() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHeld: true)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.drainToStop()
        try await f.waitFor("the last stop") { f.log.count("stop 1") == 1 }

        f.setup(1)?.cutsOff.withLock { $0 = true }
        let signal = Task { await f.current.stop() }
        f.setup(1)?.stopGate.open()
        await signal.value
        try await running.value
        #expect(f.log.count("stop 1") == 1)
        #expect(await f.current.cutOffJobs)
    }

    // With no job running, the drain ends once the setup is served, without waiting for a tick.
    @Test func aSIGUSR1BeforeTheSetupIsServedKeepsItsRunnersFromBooting() async throws {
        let f = try LoopFixture()
        f.controller.drainToStop()
        let loop = f.loop()
        try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:])

        #expect(f.log.count("run 1 while draining") == 1, "\(f.log.entries)")
        #expect(f.lines.count("drain to stop: done; the VMs are stopped; exiting") == 1)
        #expect(f.lines.count("drain to stop: started by SIGUSR1 while no runner serves; no runner starts") == 1)
        #expect(f.lines.count("drain to stop: started by") == 1)
    }

    // MARK: The request kept for the next start

    @Test func aSIGUSR1IsKeptInTheStateDirectoryUntilTheForegroundExits() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let request = StopRequest(directory: f.directory)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        loop.requestStop()

        #expect(request.exists)
        #expect(f.controller.stopRequested)
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }
        f.ticks.fire()
        try await running.value
        #expect(f.lines.count("drain to stop: done; the VMs are stopped; exiting") == 1)
        #expect(!request.exists)
    }

    @Test func underASupervisorTheRequestStaysAfterTheDrain() async throws {
        let f = try LoopFixture()
        let loop = f.loop(exits: false)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        loop.requestStop()
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }
        f.ticks.fire()
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; ") == 1 }

        #expect(StopRequest(directory: f.directory).exists)
        running.cancel()
        try await running.value
    }

    // A crash, a kill, a restart of the job or a reboot starts sand again without a terminal; a reload's restart starts
    // it in the same process, whatever runs it.
    @Test(arguments: [(false, false), (true, true)])
    func aRequestAnEarlierSandLeftKeepsASupervisedOrReloadedStartFromServing(exits: Bool, startedByReload: Bool) async throws {
        let f = try LoopFixture()
        let request = StopRequest(directory: f.directory)
        try request.record()
        let loop = f.loop(exits: exits)
        loop.takeLeftRequest(startedByReload: startedByReload)

        #expect(f.controller.stopRequested)
        #expect(f.lines.count("drain to stop: started by the request an earlier sand left in \(request.url.path); no new jobs, and sand serves again only once that file is deleted") == 1)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; ") == 1 }
        #expect(f.log.count("run 1 while draining") == 1, "\(f.log.entries)")
        #expect(f.lines.count("drain to stop: started by SIGUSR1") == 0)
        #expect(request.exists == !exits)
        running.cancel()
        try await running.value
    }

    @Test func aStartFromATerminalRemovesTheRequestAnEarlierSandLeftAndServes() async throws {
        let f = try LoopFixture()
        let request = StopRequest(directory: f.directory)
        try request.record()
        let loop = f.loop()
        loop.takeLeftRequest(startedByReload: false)

        #expect(!request.exists)
        #expect(!f.controller.stopRequested)
        #expect(f.lines.count("drain to stop: removed the request an earlier sand left in \(request.url.path), since this sand was started from a terminal") == 1)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the work") { f.log.count("run 1") == 1 }
        #expect(f.log.count("run 1 while draining") == 0)
        f.setup(1)?.finished.open()
        try await running.value
    }

    // sand-host-bootstrap.sh waits for these lines, so each pattern it looks for has to match a line sand writes.
    @Test func theLinesTheHostScriptWaitsForAreTheLinesSandWrites() async throws {
        let script = try HostSetupFilesTests.Script("sand-host-bootstrap.sh")
        func waitedFor(in lines: [String]) -> Set<String> {
            Set(lines.filter { !HostSetupFilesTests.Script.isComment($0) }.flatMap { line in
                line.matches(of: #/ drain to stop[^\/"]*/#).map { match in
                    String(match.output).hasSuffix("$") ? String(match.output.dropLast()) : String(match.output)
                }
            })
        }
        let patterns = waitedFor(in: script.lines)
        // The states the stop waits for: each one has to stay in drain_state, not only somewhere in the script.
        #expect(waitedFor(in: script.body(of: "drain_state")) == [
            " drain to stop: done; ",
            " drain to stop: SIGUSR1 again; sand is already stopped",
            " drain to stop: incomplete; ",
            " drain to stop: started by ",
        ])

        let waiting = try LoopFixture()
        let loop = waiting.loop(exits: false)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await waiting.waitFor("the first setup") { waiting.setup(1) != nil && waiting.ticks.waiting > 0 }
        await waiting.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        waiting.controller.drainToStop()
        // The start line, not the drain's begin, which the signal does at once: the minute counts from that line.
        try await waiting.waitFor("the drain to stop") { waiting.lines.count("drain to stop: started by SIGUSR1") == 1 }
        waiting.manual.advance(by: .seconds(60))
        waiting.ticks.fire()
        try await waiting.waitFor("the waiting line") { waiting.lines.count("drain to stop waiting for 1 running jobs") == 1 }
        await waiting.setup(1)?.fakeDrain.set(DrainStatus())
        waiting.ticks.fire()
        try await waiting.waitFor("the done line") { waiting.lines.count("drain to stop: done; ") == 1 }
        waiting.controller.hangup()
        waiting.controller.drainToStop()
        try await waiting.waitFor("the answers") { waiting.lines.count("SIGHUP ignored") == 1 && waiting.lines.count("already stopped") == 1 }
        running.cancel()
        try await running.value

        let stuck = try LoopFixture()
        let stuckLoop = stuck.loop(stopHangs: true)
        let stuckRun = Task { try await stuckLoop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await stuck.drainToStop()
        _ = try? await stuckRun.value

        // A sand that launchd starts again during the drain logs its start from the request the first one kept.
        let left = try LoopFixture()
        try StopRequest(directory: left.directory).record()
        left.loop(exits: false).takeLeftRequest(startedByReload: false)

        let written = waiting.lines.lines + stuck.lines.lines
        #expect(left.lines.lines.contains { $0.contains(" drain to stop: started by ") })
        #expect(patterns.count >= 6, "\(patterns)")
        for pattern in patterns {
            #expect(written.contains { $0.contains(pattern) }, "no line sand writes contains '\(pattern)'")
        }
    }

    // MARK: SIGINT

    @Test func aDrainStartedBySIGINTExits0FromATerminalAndRemovesTheRequest() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let request = StopRequest(directory: f.directory)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        await f.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        #expect(loop.interrupt())

        #expect(request.signal == .sigint)
        try await f.waitFor("the start line") { f.lines.count("drain to stop: started by SIGINT; no new jobs, 1 running jobs finish first; a second Ctrl-C stops now and fails them") == 1 }
        #expect(f.log.count("stop 1") == 0)
        await f.setup(1)?.fakeDrain.set(DrainStatus())
        f.ticks.fire()
        try await running.value
        #expect(f.lines.count("drain to stop: done; the VMs are stopped; exiting") == 1)
        #expect(f.drainsFinished.withLock { $0 } == 1)
        #expect(!request.exists)
        #expect(!loop.interrupt())
    }

    // The handler stops now on a second SIGINT, which shares no state with the drain, so the drain goes on until then.
    @Test func aSecondSIGINTDuringTheDrainIsLeftToTheHandlerToStopNow() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        await f.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        #expect(loop.interrupt())
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }
        try await f.waitFor("the drain's line") { f.lines.count("drain to stop: started by") == 1 }

        #expect(!loop.interrupt())
        #expect(f.lines.count("drain to stop: started by") == 1)
        await f.current.stop()
        #expect(f.log.count("stop 1") >= 1)
        await #expect(throws: CancellationError.self) { try await running.value }
    }

    @Test func underASupervisorASIGINTDrainWaitsKeepsTheRequestAndTheNextSIGINTStopsNow() async throws {
        let f = try LoopFixture()
        let loop = f.loop(exits: false)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        #expect(loop.interrupt())
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; the VMs are stopped; waiting to be stopped, since a supervisor would start sand again") == 1 }

        #expect(StopRequest(directory: f.directory).signal == .sigint)
        #expect(!loop.interrupt())
        running.cancel()
        try await running.value
    }

    @Test func aSIGINTDuringTheReloadsRestartStopsInsteadOfReplacingAndExits0() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHeld: true)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()
        try await f.waitFor("the restart's stop") { f.log.count("restart stop 1") == 1 }

        #expect(loop.interrupt())
        #expect(f.lines.count("drain to stop: started by SIGINT while no runner serves; no runner starts; a second Ctrl-C stops now") == 1)
        f.setup(1)?.stopGate.open()
        try await running.value
        #expect(f.log.count("replace") == 0)
        #expect(f.setup(2) == nil)
        #expect(f.lines.count("drain to stop: SIGINT during the reload's restart; sand stops once its VMs have stopped, without restarting") == 1)
    }

    // From a terminal the request is this run's own, so the signal handler takes it away before any exit it makes.
    @Test(arguments: [true, false])
    func theHandlersExitTakesAwayTheRequestOfASandStartedFromATerminal(exits: Bool) throws {
        let f = try LoopFixture()
        let loop = f.loop(exits: exits)
        let request = StopRequest(directory: f.directory)
        #expect(loop.interrupt())
        #expect(request.exists)

        loop.removeRequestFromTerminal()
        #expect(request.exists == !exits)
    }

    // A start that fails after the first SIGINT, such as a key that does not load, ends the run the same way.
    @Test(arguments: [true, false])
    func aRunThatEndsWithAnErrorTakesAwayTheRequestOfASandStartedFromATerminal(exits: Bool) async throws {
        let f = try LoopFixture()
        let loop = f.loop(makeFails: true, exits: exits)
        let request = StopRequest(directory: f.directory)
        #expect(loop.interrupt())

        await #expect(throws: CommandFailure.self) { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        #expect(request.exists == !exits)
    }

    // A drain to stop that the reload's restart ended has nothing left for a SIGINT, which then stops now.
    @Test func underASupervisorASIGINTAfterADrainThatEndedInTheRestartStopsNow() async throws {
        let f = try LoopFixture()
        let loop = f.loop(stopHeld: true, exits: false)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()
        try await f.waitFor("the restart's stop") { f.log.count("restart stop 1") == 1 }
        loop.requestStop()
        f.setup(1)?.stopGate.open()
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; the VMs are stopped; waiting to be stopped, since a supervisor would start sand again") == 1 }

        #expect(!loop.interrupt())
        running.cancel()
        try await running.value
    }

    @Test func aStopCancelsTheWorkItStartedAndKeepsLaterWorkFromStarting() async throws {
        let current = CurrentRun()
        let work = try #require(await current.start { try await Task.sleep(for: .seconds(3_600)) })
        await current.stop()
        #expect(work.isCancelled)
        #expect(await current.cutOffJobs)
        #expect(await current.start {} == nil)
    }

    @Test func aStopBeforeAnythingIsServedCutsOffTheStart() async {
        let current = CurrentRun()
        await current.stop()
        #expect(await current.cutOffJobs)
    }

    // With stopAfter, the last run can end the runners before the drain does, which cuts nothing off either.
    @Test func runnersThatEndOnTheirOwnDuringASIGINTDrainEndItWith0() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.second), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        await f.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        #expect(loop.interrupt())
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }

        f.setup(1)?.finished.open()
        try await running.value
        #expect(f.lines.count("drain to stop: the runners finished on their own") == 1)
        #expect(f.lines.count("drain to stop: done; ") == 1)
    }

    // A runner that failed under stopAfter keeps the run's exit status, and a later signal keeps its own too.
    @Test func runnersThatFailDuringADrainEndItWithTheirFailure() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.second), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }
        await f.setup(1)?.fakeDrain.set(DrainStatus(warmJobs: 1))
        #expect(loop.interrupt())
        try await f.waitFor("the drain to stop") { await f.setup(1)?.fakeDrain.events == ["begin stop"] }

        f.setup(1)?.fails.withLock { $0 = true }
        f.setup(1)?.finished.open()
        await #expect(throws: ExitCode(EXIT_FAILURE)) { try await running.value }
        #expect(f.drainsFinished.withLock { $0 } == 0)
    }

    // A SIGINT that came just before a reload replaced the process is kept in the request; only a sand that the same
    // process became takes it as its own SIGINT.
    @Test(arguments: [(true, true), (false, false)])
    func aSIGINTKeptInTheRequestStaysASIGINTOnlyAcrossAReloadsRestart(startedByReload: Bool, interrupted: Bool) async throws {
        let f = try LoopFixture()
        try StopRequest(directory: f.directory).record(.sigint)
        let loop = f.loop(exits: startedByReload)
        loop.takeLeftRequest(startedByReload: startedByReload)

        #expect(f.controller.interrupted == interrupted)
        #expect(loop.interrupt() == !interrupted)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; ") == 1 }
        if !startedByReload {
            running.cancel()
        }
        try await running.value
        #expect(f.lines.count("drain to stop: SIGINT; 0 running jobs left; a second Ctrl-C stops now") == 1)
    }

    // A signal that comes after the drain has finished, from a terminal or while sand waits, cuts nothing off.
    @Test(arguments: [true, false])
    func aFinishedDrainToAStopTellsTheSignalHandler(exits: Bool) async throws {
        let f = try LoopFixture()
        let loop = f.loop(exits: exits)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.drainToStop()
        try await f.waitFor("the done line") { f.lines.count("drain to stop: done; ") == 1 }
        #expect(f.drainsFinished.withLock { $0 } == 1)
        if !exits {
            running.cancel()
        }
        try await running.value
    }

    @Test func theWorkEndingByItselfEndsTheLoopWithItsResult() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        f.setup(1)?.finished.open()
        try await running.value
        #expect(f.setup(2) == nil)
    }

    // With stopAfter the work ends by itself: exit 1 when a unit is parked until a reload, 0 when every count is used.
    @Test(arguments: [true, false])
    func aBoundedRunThatEndsByItselfClosesTheSetupAndLeavesNoParkFile(parked: Bool) async throws {
        let f = try LoopFixture()
        let file = try f.parkedFile()
        let loop = f.loop(parkFile: file)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.second), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        f.setup(1)?.fails.withLock { $0 = parked }
        f.setup(1)?.finished.open()

        if parked {
            await #expect(throws: ExitCode(EXIT_FAILURE)) { try await running.value }
        } else {
            try await running.value
        }
        #expect(f.log.count("close 1") == 1)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(f.shutdownWaits.withLock { $0 } == 1)
    }

    // The signal handler exits once the stop action returns, so that action closes the setup after the runners stop.
    @Test func aSignalStopClosesTheSetupOnceAfterItsRunnersStop() async throws {
        let f = try LoopFixture()
        let file = try f.parkedFile()
        let loop = f.loop(parkFile: file)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil && f.ticks.waiting > 0 }

        await f.current.stop()
        let order = ["stop 1", "close 1"].map { f.log.first($0) ?? -1 }
        #expect(order == order.sorted() && !order.contains(-1), "\(f.log.entries)")
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(f.log.count("close 1") == 1)
    }

    @Test func aSignalAfterTheWorkEndedFindsTheSetupClosedOnce() async throws {
        let f = try LoopFixture()
        let loop = f.loop()
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.second), carriedRuns: [:]) }
        try await f.waitFor("the first setup") { f.setup(1) != nil }
        f.setup(1)?.finished.open()
        try await running.value

        await f.current.stop()
        #expect(await !f.current.cutOffJobs)
        #expect(f.log.count("stop 1") == 0)
        #expect(f.log.count("close 1") == 1)
    }

    @Test func aSignalDuringTheReloadsRestartClosesTheSetupOnceAndStartsNoSecond() async throws {
        let f = try LoopFixture()
        let file = try f.parkedFile()
        let loop = f.loop(replacement: .shutdownUnderway, stopHeld: true, parkFile: file)
        let running = Task { try await loop.run(config: ReloadSamples.config(ReloadSamples.first), carriedRuns: [:]) }
        try await f.reload()
        try await f.waitFor("the restart's stop") { f.log.count("restart stop 1") == 1 }

        let signal = Task { await f.current.stop() }
        f.setup(1)?.stopGate.open()
        await signal.value
        try await running.value
        #expect(f.log.count("close 1") == 1)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(f.setup(2) == nil)
    }
}

@Suite(.removesTemporaryFolders) struct StartConfigTests {
    private let validator = ConfigValidator(detector: GuestOSDetector(tartHome: TemporaryFolders.path("tart")))
    private let logger = Logger(label: "sand", minimumLevel: .critical)

    private func carry(_ yaml: String) throws -> ReloadCarry {
        let snapshot = ConfigSnapshot(path: "/x", data: Data(yaml.utf8))
        let directory = TemporaryFolders.path("start")
        let file = try ReloadCarry.write(snapshot, directory: directory)
        return ReloadCarry(file: file.path, sha256: snapshot.sha256, runs: [:])
    }

    @Test func aProcessStartedByAReloadServesTheCarriedConfigWhenTheFileFailsItsChecks() throws {
        let path = try writeTempFile(contents: "runnerTypes: [\n").path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: try carry(ReloadSamples.second), logger: logger)
        #expect(start.snapshot.path == path)
        #expect(start.snapshot.sha256 == ConfigFile.sha256(Data(ReloadSamples.second.utf8)))
        #expect(start.config.runnerTypes.first?.stopAfter == 3)
    }

    @Test func theFallbackLogsTheFileAsTheReloadDoesAndHandsItOn() throws {
        let lines = try LogLines()
        let bad = "runnerTypes: [\n"
        let path = try writeTempFile(contents: bad).path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: try carry(ReloadSamples.second), logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink))
        let sha = ConfigFile.sha256(Data(bad.utf8))
        #expect(start.rejected?.snapshot.sha256 == sha)
        #expect(start.rejected?.kind == .content)
        #expect(lines.count(" sand.reload config \(path) (sha256 \(sha)) not applied: ") == 1)
        #expect(lines.count("config \(path) stays unapplied until it changes again or sand gets SIGHUP") == 1)
    }

    @Test func aValidFileWinsOverTheCarriedConfig() throws {
        let path = try writeTempFile(contents: ReloadSamples.third).path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: try carry(ReloadSamples.second), logger: logger)
        #expect(start.snapshot.data == Data(ReloadSamples.third.utf8))
        #expect(start.rejected == nil)
    }

    // The file can gain an unknown key after the reload's last check, while sand stops its VMs before the restart.
    @Test func aProcessStartedByAReloadServesTheCarriedConfigWhenTheFileGainedAnUnknownKey() throws {
        let lines = try LogLines()
        let yaml = ReloadSamples.third + "pollIntervall: 30s\n"
        let path = try writeTempFile(contents: yaml).path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: try carry(ReloadSamples.second), logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink))
        #expect(start.snapshot.sha256 == ConfigFile.sha256(Data(ReloadSamples.second.utf8)))
        #expect(start.rejected?.snapshot.sha256 == ConfigFile.sha256(Data(yaml.utf8)))
        #expect(start.rejected?.kind == .content)
        #expect(start.rejected?.problems == ["[warning] unknown key 'pollIntervall'; did you mean 'pollInterval'? (a reload refuses a config with a key sand does not know)"])
        #expect(lines.count("not applied: [warning] unknown key 'pollIntervall'") == 1)
    }

    // A reload never carries a file with an unknown key, but a sand from before reloads refused one could.
    @Test func aProcessStartedByAReloadOfTheSameFileServesItDespiteAnUnknownKey() throws {
        let yaml = ReloadSamples.first + "pollIntervall: 30s\n"
        let path = try writeTempFile(contents: yaml).path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: try carry(yaml), logger: logger)
        #expect(start.snapshot.data == Data(yaml.utf8))
        #expect(start.rejected == nil)
        #expect(start.warnings.map(\.message) == ["unknown key 'pollIntervall'; did you mean 'pollInterval'?"])
    }

    @Test func aStartOnAFileWithAnUnknownKeyServesItWithAWarning() throws {
        let yaml = ReloadSamples.first + "pollIntervall: 30s\n"
        let path = try writeTempFile(contents: yaml).path
        let start = try Run.startConfig(path: path, only: [], validator: validator, carry: nil, logger: logger)
        #expect(start.snapshot.data == Data(yaml.utf8))
        #expect(start.rejected == nil)
        #expect(start.warnings == [ConfigValidationIssue(severity: .warning, message: "unknown key 'pollIntervall'; did you mean 'pollInterval'?")])
        #expect(StartCheck(start.config, only: [], validator: validator).problems.isEmpty)
    }

    @Test func withoutACarryAnInvalidFileStillFailsTheStart() throws {
        let path = try writeTempFile(contents: "runnerTypes: [\n").path
        #expect(throws: CommandFailure.self) { try Run.startConfig(path: path, only: [], validator: validator, carry: nil, logger: logger) }
    }
}

@Suite(.removesTemporaryFolders) struct ChildValidateTests {
    private final class FakeValidate: ProcessRunning, @unchecked Sendable {
        let answer: @Sendable (_ arguments: [String]) async throws -> ProcessResult
        private let lock = NSLock()
        private var seen: [[String]] = []

        init(_ answer: @escaping @Sendable (_ arguments: [String]) async throws -> ProcessResult) {
            self.answer = answer
        }

        var calls: [[String]] {
            lock.withLock { seen }
        }

        func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
            lock.withLock { seen.append([executable] + arguments) }
            return try await answer(arguments)
        }

        func start(executable: String, arguments: [String]) throws -> ProcessHandle {
            ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
    }

    private let directory = TemporaryFolders.path("child")

    private func child(_ runner: FakeValidate, only: [String] = [], limit: TimeInterval = ChildValidate.limit, restartArguments: [String] = []) -> ChildValidate {
        ChildValidate(launchPath: "/usr/local/bin/sand", only: only, directory: directory, processRunner: runner, limit: limit, restartArguments: restartArguments)
    }

    private struct ChildOnly: ReloadChecking {
        let child: ChildValidate

        func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
            await child.check(snapshot) ?? .valid(ReloadSamples.config(String(decoding: snapshot.data, as: UTF8.self)))
        }
    }

    private static let restartArguments = ["/usr/local/bin/sand", "run", "--watch-config", "--config", "/Users/sand/sand.yml", "--log-level=debug", "-v"]
    private static let olderHelp = """
        USAGE: sand run [--config <config>] [--log-level <level>] [--verbose ...] [--log-file <path>] [--dry-run] [--only <only> ...]

        OPTIONS:
          -c, --config <config>   (default: sand.yml)
          --log-level <level>     Log level.
          -v, --verbose           Increase verbosity (-v, -vv, -vvv, -vvvv).
          --log-file <path>       Write logs to a file.
          --dry-run               Validate configuration and prepare VM images without booting.
          --only <only>           Serve only this runner type or runners entry.
          -h, --help              Show help information.
        """
    private static let currentHelp = olderHelp.replacingOccurrences(of: "[--only <only> ...]", with: "[--only <only> ...] [--watch-config]")

    // A reload back to a sand from before --watch-config would exec it with an option it exits on, and launchd
    // would start it again only 30 seconds later.
    @Test func aReloadToAProgramThatDoesNotKnowARestartOptionIsCalledOffBeforeItDrains() async throws {
        let runner = FakeValidate { arguments in
            arguments == ["run", "--help"] ? succeeded(Self.olderHelp) : succeeded("Config is valid.\n")
        }
        let lines = try LogLines()
        defer { lines.remove() }
        let file = FakeConfigFile(ReloadSamples.first)
        let drain = FakeDrain()
        let controller = ReloadController(
            running: ReloadSamples.snapshot(ReloadSamples.first),
            watch: true,
            read: file.read,
            checker: ChildOnly(child: child(runner, restartArguments: Self.restartArguments)),
            launchPath: "/usr/local/bin/sand",
            program: nil,
            adopted: { _ in },
            clock: ManualDemandClock().clock,
            sleep: { _ in },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        await controller.attach(drain: drain, holdsStateLock: false)

        file.set(ReloadSamples.second)
        for _ in 0..<3 {
            #expect(await controller.handle(.tick) == nil)
        }

        #expect(await drain.events.isEmpty)
        #expect(await !controller.isDraining)
        #expect(runner.calls.map { Array($0.prefix(2)) } == [["/usr/local/bin/sand", "validate"], ["/usr/local/bin/sand", "run"]])
        #expect(runner.calls.last == ["/usr/local/bin/sand", "run", "--help"])
        #expect(lines.count("[error]") == 1)
        #expect(lines.count("[error] sand.reload config \(ReloadSamples.path) (sha256 \(ReloadSamples.snapshot(ReloadSamples.second).sha256)) not applied: /usr/local/bin/sand does not know --watch-config, which the restart passes (its run --help does not list it), so sand does not restart with it") == 1)
    }

    @Test func aProgramWhoseRunHelpListsEveryRestartOptionIsNoProblem() async {
        let runner = FakeValidate { arguments in
            arguments == ["run", "--help"] ? succeeded(Self.currentHelp) : succeeded("Config is valid.\n")
        }
        #expect(await child(runner, restartArguments: Self.restartArguments).check(ReloadSamples.snapshot(ReloadSamples.first)) == nil)
        #expect(ChildValidate.longOptions(in: Self.restartArguments) == ["--watch-config", "--config", "--log-level"])
        #expect(ChildValidate.longOptions(in: ["sand", "run", "--only", "a", "--", "--not-an-option"]) == ["--only"])
    }

    @Test func aRunHelpThatFailsIsAnEnvironmentProblem() async {
        let runner = FakeValidate { arguments in
            guard arguments == ["run", "--help"] else {
                return succeeded("Config is valid.\n")
            }
            throw ProcessRunnerError.failed(exitCode: 64, stdout: "", stderr: "Error: Unknown option '--help'\n", command: ["sand"])
        }
        let verdict = await child(runner, restartArguments: Self.restartArguments).check(ReloadSamples.snapshot(ReloadSamples.first))
        guard case .invalid(.environment, let problems) = verdict else {
            Issue.record("expected an environment problem, got \(String(describing: verdict))")
            return
        }
        #expect(problems == ["/usr/local/bin/sand run --help exited 64: Error: Unknown option '--help'"])
    }

    @Test func aPassingValidateIsNoProblemAndItsFileIsGone() async {
        let runner = FakeValidate { _ in succeeded("Config is valid.\n") }
        #expect(await child(runner, only: ["mac"]).check(ReloadSamples.snapshot(ReloadSamples.first)) == nil)
        let call = runner.calls.first ?? []
        #expect(call.prefix(3) == ["/usr/local/bin/sand", "validate", "--config"])
        #expect(call.suffix(2) == ["--only", "mac"])
        #expect(!FileManager.default.fileExists(atPath: call[3]))
    }

    @Test func aValidateThatExitsOneIsAContentProblemNamingTheConfig() async {
        let runner = FakeValidate { arguments in
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "sand validate found issues:\n- [warning] fine\n- [error] \(arguments[2]): runnerTypes: unknown key\n", stderr: "", command: ["sand"])
        }
        let verdict = await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first))
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(String(describing: verdict))")
            return
        }
        #expect(problems == ["[error] \(ReloadSamples.path): runnerTypes: unknown key"])
    }

    // The running sand can be older than the program behind the launch path, and know fewer or other keys.
    @Test func aPassingValidateThatWarnsOfAnUnknownKeyIsAContentProblem() async {
        let runner = FakeValidate { _ in
            succeeded("Config is valid, with 1 warning:\n- [warning] runner slot: unknown key 'stopafter'; did you mean 'stopAfter'?\n")
        }
        let verdict = await child(runner, restartArguments: Self.restartArguments).check(ReloadSamples.snapshot(ReloadSamples.first))
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(String(describing: verdict))")
            return
        }
        #expect(problems == ["[warning] runner slot: unknown key 'stopafter'; did you mean 'stopAfter'? (a reload refuses a config with a key /usr/local/bin/sand, the program sand restarts with, does not know)"])
        #expect(runner.calls.count == 1)
    }

    @Test func aPassingValidateWithAnotherWarningIsNoProblem() async {
        let runner = FakeValidate { _ in
            succeeded("Config is valid, with 1 warning:\n- [warning] runner slot: stopAfter is 0; sand will exit immediately.\n")
        }
        #expect(await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first)) == nil)
    }

    // overrides as a list warns from the validator, never as a key issue, so a reload takes the file.
    @Test func aPassingValidateThatWarnsOfTheOverridesListIsNoProblem() async {
        let notice = "github work: overrides as a list is deprecated and still read; write overrides: { box: { warm: 1 } } in its place."
        let runner = FakeValidate { _ in
            succeeded("Config is valid, with 1 warning:\n- [warning] \(notice)\n")
        }
        #expect(!ConfigKeys.namesAnUnknownKey(notice))
        #expect(await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first)) == nil)
    }

    @Test func aWarningWhoseRunnerNameHoldsTheUnknownKeyTextIsNoProblem() async {
        let runner = FakeValidate { _ in
            succeeded("Config is valid, with 1 warning:\n- [warning] runner unknown key 'a: stopAfter is 0; sand will exit immediately.\n")
        }
        #expect(await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first)) == nil)
    }

    @Test func aValidateThatExitsOneAlsoNamesItsUnknownKeys() async {
        let runner = FakeValidate { _ in
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "sand validate found issues:\n- [warning] unknown key 'pollIntervall'; did you mean 'pollInterval'?\n- [error] the config serves nothing: define runnerTypes, and the github or script entries that use them.\n", stderr: "", command: ["sand"])
        }
        let verdict = await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first))
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(String(describing: verdict))")
            return
        }
        #expect(problems == [
            "[error] the config serves nothing: define runnerTypes, and the github or script entries that use them.",
            "[warning] unknown key 'pollIntervall'; did you mean 'pollInterval'? (a reload refuses a config with a key /usr/local/bin/sand, the program sand restarts with, does not know)",
        ])
    }

    @Test func aConfigTheNewProgramCannotLoadIsAContentProblemFromStderr() async {
        let runner = FakeValidate { arguments in
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "Error: Failed to parse \(arguments[2]): unknown key 'runnerTypes'\n", command: ["sand"])
        }
        let verdict = await child(runner).check(ReloadSamples.snapshot(ReloadSamples.first))
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(String(describing: verdict))")
            return
        }
        #expect(problems == ["Failed to parse \(ReloadSamples.path): unknown key 'runnerTypes'"])
    }

    @Test func aValidateThatCannotRunOrExitsOtherwiseIsAnEnvironmentProblem() async {
        let answers: [(limit: TimeInterval, problem: String, answer: @Sendable ([String]) async throws -> ProcessResult)] = [
            (ChildValidate.limit, "/usr/local/bin/sand validate exited 127: env: sand: No such file or directory", { _ in
                throw ProcessRunnerError.failed(exitCode: 127, stdout: "", stderr: "env: sand: No such file or directory\n", command: ["sand"])
            }),
            (0.01, "/usr/local/bin/sand validate failed: timed out after 0.01s", { _ in try await Task.sleep(for: .seconds(3_600)); return succeeded() })
        ]
        for (limit, problem, answer) in answers {
            let verdict = await child(FakeValidate(answer), limit: limit).check(ReloadSamples.snapshot(ReloadSamples.first))
            guard case .invalid(.environment, let problems) = verdict else {
                Issue.record("expected an environment problem, got \(String(describing: verdict))")
                continue
            }
            #expect(problems == [problem])
        }
    }
}

@Suite(.removesTemporaryFolders) struct RunHelpTests {
    // The EC2 setup script sends SIGUSR1 only to a sand whose run --help names it.
    @Test func runHelpListsEveryWayAndSIGUSR1() {
        let help = Run.helpMessage()
        let texts = [
            "SIGUSR1", "drain to a stop:", "waits to be stopped", "~/.local/state/sand/drain-to-stop",
            "SIGINT (Ctrl-C)", "the first drains to a stop", "second stops now", "exits 130", "exits 0",
            "SIGTERM", "stop now:", "exits 143", "SIGQUIT (Ctrl-\\)", "quit:", "exits 131", "SIGKILL", "kill:", "SIGHUP", "reload:",
        ]
        for text in texts {
            #expect(help.contains(text), "\(text)")
        }
        let table = help.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.contains("  SIG") || $0.hasPrefix("                   ") }
        #expect(table.count >= 16, "\(table)")
        for line in table {
            #expect(line.count <= 80, "\(line)")
        }
    }

    // The help wraps at the terminal's width, so at 80 a wider table line would be wrapped out of the check above.
    @Test func runHelpsTableIsWrittenWithin80ColumnsForAWideTerminal() {
        let help = Run.helpMessage(columns: 400)
        let table = help.split(separator: "\n", omittingEmptySubsequences: false).filter { $0.contains("  SIG") || $0.hasPrefix("                   ") }
        #expect(table.count >= 16, "\(table)")
        for line in table {
            #expect(line.count <= 80, "\(line)")
        }
    }
}

@Suite(.removesTemporaryFolders) struct PendingSignalExitTests {
    @Test(arguments: [SIGHUP, SIGUSR1])
    func aSignalBeforeTheHandlerIsAttachedIsKeptForIt(_ signalValue: Int32) async {
        await #expect(processExitsWith: .success) { [signalValue = signalValue as Int32] in
            let pending = PendingSignal(signalValue)
            kill(getpid(), signalValue)
            try await Task.sleep(for: .milliseconds(200))
            pending.attach { exit(EXIT_SUCCESS) }
            try await Task.sleep(for: .seconds(10))
            exit(EXIT_FAILURE)
        }
    }

    // Guards the SIG_IGN disposition: tart and ssh children must not inherit an ignored SIGHUP or SIGUSR1.
    @Test(arguments: [SIGHUP, SIGUSR1])
    func childrenDoNotInheritTheIgnoredSignal(_ signalValue: Int32) async {
        await #expect(processExitsWith: .success) { [signalValue = signalValue as Int32] in
            let pending = PendingSignal(signalValue)
            let result = try? await SystemProcessRunner().run(executable: "sh", arguments: ["-c", "kill -\(signalValue) $$; exit 0"], wait: true)
            withExtendedLifetime(pending) {}
            exit(result == nil ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }
}
