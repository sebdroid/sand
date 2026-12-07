import Foundation
import Security
import Synchronization
import Testing
@testable import sand

private final class Snapshots: Sendable {
    private let all = Mutex<[ConfigSnapshot]>([])

    func append(_ snapshot: ConfigSnapshot) {
        all.withLock { $0.append(snapshot) }
    }

    var list: [ConfigSnapshot] {
        all.withLock { $0 }
    }
}

/// What the launch path holds, as the test sets it; nil reads as a file sand cannot read.
private final class ProgramFile: Sendable {
    private let content = Mutex<String?>("1111")

    func set(_ sha256: String?) {
        content.withLock { $0 = sha256 }
    }

    var read: @Sendable (String) -> String? {
        { [self] _ in content.withLock { $0 } }
    }
}

/// Reads that play in order, and the last one repeats.
private final class PlayedReads: Sendable {
    private let reads = Mutex<[String]>([])

    func play(_ yamls: String...) {
        reads.withLock { $0 = yamls }
    }

    var read: @Sendable (String) -> ConfigRead {
        { [self] _ in
            reads.withLock { all in .present(ReloadSamples.snapshot(all.count > 1 ? all.removeFirst() : all[0])) }
        }
    }
}

/// Valid, but each check waits until the test lets it go.
private final class HeldChecker: ReloadChecking, Sendable {
    let entered = Latch()
    let release = Latch()

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
        entered.open()
        await release.wait()
        return .valid(ReloadSamples.config(String(decoding: snapshot.data, as: UTF8.self)))
    }
}

private final class InPlaceFixture: Sendable {
    static let program = "/usr/local/bin/sand -> /opt/sand/1.2.0/sand"

    let file: FakeConfigFile
    let checker = FakeChecker()
    let programFile = ProgramFile()
    let drain = FakeDrain()
    let lines: LogLines
    let adopted = Snapshots()
    let controller: ReloadController

    init(
        running: String = ReloadSamples.first,
        read: (@Sendable (String) -> ConfigRead)? = nil,
        checker: ReloadChecking? = nil,
        programAtStart: String? = "1111",
        keys: GitHubAppKeys = GitHubAppKeys(),
        secrets: ScriptInputs = ScriptInputs(),
        parks: TypeParks? = nil
    ) async throws {
        file = FakeConfigFile(running)
        lines = try LogLines()
        programFile.set(programAtStart)
        let adopted = adopted
        let logged = Run.runningLines(Logger(label: "sand", minimumLevel: .debug, sink: lines.sink), program: Self.program)
        controller = ReloadController(
            running: ReloadSamples.snapshot(running),
            watch: true,
            read: read ?? file.read,
            checker: checker ?? self.checker,
            launchPath: "/usr/local/bin/sand",
            program: RunningProgram(path: "/usr/local/bin/sand", read: programFile.read),
            adopted: { snapshot in
                adopted.append(snapshot)
                logged.adopted(snapshot)
            },
            clock: ManualDemandClock().clock,
            sleep: { _ in },
            logger: Logger(label: "sand.reload", minimumLevel: .debug, sink: lines.sink)
        )
        programFile.set("1111")
        await controller.attach(drain: drain, holdsStateLock: false, keys: keys, secrets: secrets, parks: parks)
    }

    func tick() async -> ReloadController.Outcome? {
        await controller.handle(.tick)
    }
}

private func restartTarget(_ outcome: ReloadController.Outcome?) -> ConfigSnapshot? {
    if case .restart(let target) = outcome {
        return target.snapshot
    }
    return nil
}

private func realCheck(_ root: URL) -> FullReloadCheck {
    FullReloadCheck(
        base: ReloadCheck(
            only: [],
            guestDetector: GuestOSDetector(tartHome: root.appendingPathComponent("tart")),
            stateDirectory: root.appendingPathComponent("state/sand"),
            logger: Logger(label: "test", minimumLevel: .critical),
            missingCommands: { _ in [] }
        ),
        child: nil
    )
}

private func publicKey(_ key: SecKey?) -> Data? {
    key.flatMap(SecKeyCopyPublicKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ReloadInPlaceTests {
    static let commented = "# the slot runner\nx-note: { owner: ci }\n" + ReloadSamples.first + "  # one VM\n"

    @Test func aChangeThatLeavesWhatSandServesAloneRunsWithoutAReload() async throws {
        let f = try await InPlaceFixture()
        f.file.set(Self.commented)
        #expect(await f.tick() == nil)

        let snapshot = ReloadSamples.snapshot(Self.commented)
        #expect(await f.drain.events.isEmpty)
        #expect(await f.controller.running == snapshot)
        #expect(await !f.controller.isDraining)
        #expect(f.adopted.list == [snapshot])
        #expect(f.checker.checks == [snapshot.sha256])
        #expect(f.lines.count("config change in \(ReloadSamples.path) (sha256 \(snapshot.shortSHA)): no change to what sand serves; running it without a reload") == 1)
        #expect(f.lines.count("draining for reload") == 0)

        // The next change is compared with the file that runs now.
        f.file.set(ReloadSamples.first)
        _ = await f.tick()
        #expect(f.adopted.list == [snapshot, ReloadSamples.snapshot(ReloadSamples.first)])
        #expect(await f.drain.events.isEmpty)
    }

    @Test func aChangeToWhatSandServesDrainsAndRestartsOnlyOnceTheJobsAreDone() async throws {
        let f = try await InPlaceFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        #expect(await f.controller.running == ReloadSamples.snapshot(ReloadSamples.first))
        #expect(f.lines.count("runner types changed box.") == 1)
        #expect(f.lines.count("running it without a reload") == 0)
        #expect(await f.tick() == nil)

        await f.drain.set(DrainStatus())
        #expect(restartTarget(await f.tick()) == ReloadSamples.snapshot(ReloadSamples.second))
    }

    // The budgets and the live reading belong to the setup, so a new host section takes a restart like any change.
    @Test func aChangedHostSectionDrainsAndRestartsEvenForTheSameAmountWrittenAnotherWay() async throws {
        let running = ReloadSamples.first + "\nhost: { memory: { reserve: 2GB } }\n"
        let respelled = running.replacingOccurrences(of: "2GB", with: "2048MB")
        let f = try await InPlaceFixture(running: running)
        f.file.set(running.replacingOccurrences(of: "2GB", with: "\"2GB\""))
        #expect(await f.tick() == nil)
        #expect(f.adopted.list.count == 1)
        #expect(await f.drain.events.isEmpty)

        f.file.set(respelled)
        let outcome = await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.count == 1)
        #expect(f.lines.count("(sha256 \(ReloadSamples.snapshot(respelled).shortSHA)): host changed.") == 1)
        #expect(restartTarget(outcome) == ReloadSamples.snapshot(respelled))
    }

    // sand-host-bootstrap.sh reads what runs and when the keys were loaded from the last such line, by these fields
    // and this pattern, and counts as a start, which replaces every VM, only a line whose fourth field is "running".
    @Test func theLineTheSetupScriptReadsComesWithTheNewChecksumAndIsNoStart() async throws {
        let script = try HostSetupFilesTests.Script("sand-host-bootstrap.sh")
        let pattern = " running config .* sha256 [0-9a-f]+; program "
        let regex = try Regex(pattern)
        let reader = script.body(of: "running_sand").joined(separator: "\n")
        #expect(reader.contains("$2 == \"[info]\" && $3 == \"sand\" && /\(pattern)/"))
        #expect(script.body(of: "loaded_since").joined().contains("$3 == \"sand\" && (/ === sand run start ===$/ || /\(pattern)/)"))
        for start in ["served_since", "started_without_drain"] {
            #expect(script.body(of: start).joined().contains("$4 == \"running\" && /\(pattern)/"), "\(start)")
        }
        let starts = try LogLines()
        Run.runningLines(Logger(label: "sand", minimumLevel: .debug, sink: starts.sink), program: InPlaceFixture.program).started(ReloadSamples.snapshot(ReloadSamples.first))
        let start = starts.lines.first { $0.contains(regex) }?.split(separator: " ") ?? []
        #expect(start.count > 3 && start[1] == "[info]" && start[2] == "sand" && start[3] == "running", "\(starts.lines)")

        let f = try await InPlaceFixture()
        f.file.set(Self.commented)
        _ = await f.tick()

        let found = f.lines.lines.filter { $0.contains(regex) }
        #expect(found.count == 1)
        let fields = found.last?.split(separator: " ").map(String.init) ?? []
        #expect(fields.count > 3 && fields[1] == "[info]" && fields[2] == "sand" && fields[3] != "running")
        #expect(found.last?.contains(" sand without a reload: running config ") == true)
        let sha = found.last?.replacing(#/.* sha256 /#, with: "").replacing(#/;.*/#, with: "")
        #expect(sha == ReloadSamples.snapshot(Self.commented).sha256)
        #expect(found.last?.hasSuffix("; program \(InPlaceFixture.program)") == true)
    }

    @Test func aSIGHUPStillDrainsAndRestartsWhenNothingChanged() async throws {
        let f = try await InPlaceFixture()
        f.file.set(Self.commented)
        _ = await f.controller.handle(.hangup)

        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        #expect(f.lines.count("no change to what sand serves") == 1)
        #expect(f.lines.count("running it without a reload") == 0)
        #expect(restartTarget(await f.tick()) == ReloadSamples.snapshot(Self.commented))
    }

    @Test func aChangeBackToWhatRunsCallsTheDrainOffAndRunsTheNewFile() async throws {
        let f = try await InPlaceFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.tick()
        f.file.set(Self.commented)
        _ = await f.tick()

        #expect(await f.drain.events == ["begin", "callOff"])
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) no longer changes what sand serves") == 1)
        #expect(f.adopted.list == [ReloadSamples.snapshot(Self.commented)])
        #expect(await f.controller.running == ReloadSamples.snapshot(Self.commented))
        #expect(await !f.controller.isDraining)
        // The drain removed idle runners before the call-off, so sand-host-bootstrap.sh waits for an "SSH ready" line
        // newer than the call-off, which it finds by these fields.
        #expect(f.lines.lines.contains { $0.contains(" [info] sand.reload reload called off: ") })
        let served = try HostSetupFilesTests.Script("sand-host-bootstrap.sh").body(of: "served_since").joined()
        #expect(served.contains("$3 == \"sand.reload\" && / reload called off: /"))
    }

    @Test func aChangeBackToWhatRunsFoundByTheLastCheckCallsTheRestartOff() async throws {
        let reads = PlayedReads()
        reads.play(ReloadSamples.second)
        let f = try await InPlaceFixture(read: reads.read)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.tick()
        await f.drain.set(DrainStatus())
        // The watch reads the target again; the last check before the restart reads the file once more.
        reads.play(ReloadSamples.second, Self.commented)

        #expect(await f.tick() == nil)
        #expect(await f.drain.events == ["begin", "callOff"])
        #expect(f.lines.count("reload called off: \(ReloadSamples.path) no longer changes what sand serves") == 1)
        #expect(f.adopted.list == [ReloadSamples.snapshot(Self.commented)])
        #expect(await f.controller.running == ReloadSamples.snapshot(Self.commented))
    }

    @Test func aSIGHUPDrainWhoseLastCheckFindsAChangeThatServesTheSameStillRestarts() async throws {
        let reads = PlayedReads()
        reads.play(ReloadSamples.second)
        let f = try await InPlaceFixture(read: reads.read)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.controller.handle(.hangup)
        await f.drain.set(DrainStatus())
        reads.play(ReloadSamples.second, Self.commented)

        #expect(restartTarget(await f.tick()) == ReloadSamples.snapshot(Self.commented))
        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        #expect(f.lines.count("reload called off") == 0)
    }

    @Test func anotherProgramFoundByTheLastCheckStillRestarts() async throws {
        let reads = PlayedReads()
        reads.play(ReloadSamples.second)
        let f = try await InPlaceFixture(read: reads.read)
        await f.drain.set(DrainStatus(warmJobs: 1))
        _ = await f.tick()
        await f.drain.set(DrainStatus())
        f.programFile.set("2222")
        reads.play(ReloadSamples.second, Self.commented)

        #expect(restartTarget(await f.tick()) == ReloadSamples.snapshot(Self.commented))
        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        #expect(f.lines.count("reload: /usr/local/bin/sand holds another program than the one that runs, so sand reloads all the same") == 1)
    }

    @Test func aDrainASIGHUPStartedIsNotCalledOffByAChangeThatServesTheSame() async throws {
        let f = try await InPlaceFixture()
        await f.drain.set(DrainStatus(warmJobs: 1))
        f.file.set(ReloadSamples.second)
        _ = await f.controller.handle(.hangup)
        f.file.set(Self.commented)
        _ = await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        await f.drain.set(DrainStatus())
        #expect(restartTarget(await f.tick()) == ReloadSamples.snapshot(Self.commented))
    }

    @Test func aSecondChangeWhileTheFirstIsCheckedIsTakenAtTheNextTick() async throws {
        let checker = HeldChecker()
        let f = try await InPlaceFixture(checker: checker)
        f.file.set(Self.commented)
        let first = Task { await f.tick() }
        await checker.entered.wait()
        f.file.set(ReloadSamples.second)
        checker.release.open()
        _ = await first.value

        #expect(f.adopted.list == [ReloadSamples.snapshot(Self.commented)])
        #expect(await f.drain.events.isEmpty)
        // No job runs, so the drain this change starts is quiet at once and the same tick restarts.
        let outcome = await f.tick()
        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.count == 1)
        #expect(restartTarget(outcome) == ReloadSamples.snapshot(ReloadSamples.second))
    }

    @Test func anUnknownKeyOrAnInvalidConfigIsRefusedAsBefore() async throws {
        let root = TemporaryFolders.path("reload-in-place")
        let f = try await InPlaceFixture(checker: realCheck(root))
        f.file.set(Self.commented + "pollIntervall: 30s\n")
        _ = await f.tick()
        f.file.set(Self.commented.replacingOccurrences(of: "name: box,", with: "name: box, preRun: \" \","))
        _ = await f.tick()

        #expect(f.adopted.list.isEmpty)
        #expect(await f.drain.events.isEmpty)
        #expect(await f.controller.running == ReloadSamples.snapshot(ReloadSamples.first))
        #expect(f.lines.count("not applied: [warning] unknown key 'pollIntervall'") == 1)
        #expect(f.lines.count("not applied: [error] ") >= 1)
        #expect(f.lines.count("running it without a reload") == 0)

        f.file.set(Self.commented)
        _ = await f.tick()
        #expect(f.adopted.list == [ReloadSamples.snapshot(Self.commented)])
    }

    enum Program: String, CaseIterable {
        case replaced
        case unreadableNow
        case unreadableAtStart
    }

    @Test(arguments: Program.allCases)
    func anotherProgramAtTheLaunchPathStillTakesTheFullReload(_ program: Program) async throws {
        let f = try await InPlaceFixture(programAtStart: program == .unreadableAtStart ? nil : "1111")
        switch program {
        case .replaced:
            f.programFile.set("2222")
        case .unreadableNow:
            f.programFile.set(nil)
        case .unreadableAtStart:
            break
        }
        f.file.set(Self.commented)
        let outcome = await f.tick()

        #expect(await f.drain.events == ["begin"])
        #expect(f.adopted.list.isEmpty)
        #expect(restartTarget(outcome) == ReloadSamples.snapshot(Self.commented))
        let reason = switch program {
        case .replaced: "/usr/local/bin/sand holds another program than the one that runs"
        case .unreadableNow: "sand cannot read /usr/local/bin/sand"
        case .unreadableAtStart: "sand could not read /usr/local/bin/sand when it started"
        }
        #expect(f.lines.count("reload: \(reason)") == 1)
        #expect(f.lines.count("so sand reloads all the same") == 1)
    }

    @Test(arguments: [true, false])
    func aKeyRotatedAtTheSamePathIsTakenWithoutARestart(rotated: Bool) async throws {
        let root = try TemporaryFolders.make("reload-key")
        let names = ["slot", "burst"]
        let paths = names.map { root.appendingPathComponent("\($0).pem") }
        let first = try names.map { _ in try generateRSAKey() }
        for (path, key) in zip(paths, first) {
            try Data(key.pem.utf8).writeUnsynced(to: path)
            chmod(path.path, 0o600)
        }
        let yaml = """
            runnerTypes:
              - { name: box, vm: \(ConfigYAML.golden), maxRunners: 2 }
            github:

            """ + zip(names, paths).enumerated().map { index, entry in
            "  - { name: \(entry.0), appId: \(index + 1), privateKeyPath: \(entry.1.path), organizations: [\(entry.0)] }\n"
        }.joined()
        let config = ReloadSamples.config(yaml)
        let keys = try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: [], guest: { _ in nil }))
        let holders = try paths.map { try #require(keys.holder(for: .file($0.path))) }
        let generations = holders.map(\.currentGeneration)
        let f = try await InPlaceFixture(running: yaml, checker: realCheck(root), keys: keys)

        let second = try names.map { _ in try generateRSAKey() }
        let expected = rotated ? second : first
        for (path, key) in zip(paths, expected) {
            try Data(key.pem.utf8).writeUnsynced(to: path)
        }
        f.file.set(yaml + "\n# rotated\n")
        _ = await f.tick()

        #expect(f.adopted.list.count == 1)
        #expect(await f.drain.events.isEmpty)
        #expect(holders.map { publicKey($0.current) } == expected.map { SecKeyCopyExternalRepresentation($0.publicKey, nil) as Data? })
        #expect(holders.map(\.currentGeneration) == generations.map { $0 + (rotated ? 1 : 0) })
        for name in names {
            #expect(f.lines.count("loaded a new key from privateKeyPath of github \(name); sand signs App tokens with it from now on") == (rotated ? 1 : 0))
        }
    }

    // Entries that name the same key file share one key, so one line names them all.
    @Test func aKeySharedByEntriesIsNamedOnceWithEveryEntry() async throws {
        let path = try TemporaryFolders.make("reload-shared-key").appendingPathComponent("app.pem")
        let uses = [GitHubAppKeys.Use(source: .file(path.path), owners: [.server("github work"), .server("github other"), .server("github ghe")])]
        try Data(try generateRSAKey().pem.utf8).writeUnsynced(to: path)
        chmod(path.path, 0o600)
        let running = try await GitHubAppKeys.load(uses)
        try Data(try generateRSAKey().pem.utf8).writeUnsynced(to: path)
        let loaded = try await GitHubAppKeys.load(uses)

        #expect(running.adopt(loaded) == ["privateKeyPath of github work (also used by github other, github ghe)"])
        #expect(running.adopt(loaded).isEmpty)
    }

    // A script entry with a secret read from a file and one printed by a command that reads a file, so the test can
    // rotate or remove both without a change to the config.
    private static func scriptSecrets(_ root: URL) throws -> (yaml: String, token: URL, cache: URL) {
        let token = root.appendingPathComponent("token")
        let cache = root.appendingPathComponent("cache")
        try Data("token-1\n".utf8).writeUnsynced(to: token)
        try Data("cache-1\n".utf8).writeUnsynced(to: cache)
        let yaml = """
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 5 }
            script:
              - name: pool
                runnerType: agent
                run: exec agent start
                secrets:
                  TOKEN: { path: \(token.path) }
                  CACHE: { command: [/bin/cat, \(cache.path)] }
              - { name: plain, runnerType: agent, run: exec agent start }

            """
        return (yaml, token, cache)
    }

    // The next VM of the entry reads the holder as its command starts; a command already running keeps its values.
    @Test(arguments: [true, false])
    func aSecretRotatedAtTheSamePathIsTakenWithoutARestart(rotated: Bool) async throws {
        let root = try TemporaryFolders.make("reload-secret")
        let (yaml, token, cache) = try Self.scriptSecrets(root)
        let running = try await ScriptInputs.load(config: ReloadSamples.config(yaml), only: [])
        let holder = try #require(running.holder(for: "pool"))
        let f = try await InPlaceFixture(running: yaml, checker: realCheck(root), secrets: running)

        if rotated {
            try Data("token-2\n".utf8).writeUnsynced(to: token)
            try Data("cache-2\n".utf8).writeUnsynced(to: cache)
        }
        f.file.set(yaml + "# rotated\n")
        _ = await f.tick()

        #expect(f.adopted.list.count == 1)
        #expect(await f.drain.events.isEmpty)
        let expected = rotated ? ["cache-2", "token-2"] : ["cache-1", "token-1"]
        #expect(holder.current.secrets == zip(["CACHE", "TOKEN"], expected).map { ScriptInput.Secret(name: $0, value: $1) })
        #expect(running.holder(for: "plain")?.current.secrets == [])
        #expect(f.lines.count("loaded a new value from secrets.TOKEN.path of script pool; the VMs that entry starts from now on get it") == (rotated ? 1 : 0))
        #expect(f.lines.count("loaded a new value from secrets.CACHE.command of script pool; the VMs that entry starts from now on get it") == (rotated ? 1 : 0))
        #expect(f.lines.count("loaded a new value") == (rotated ? 2 : 0))
        #expect(!f.lines.lines.contains { $0.contains("token-") || $0.contains("cache-") })
    }

    enum Rotation: String, CaseIterable {
        case none
        case token
        case both
    }

    // A parked script entry waits for a new token, which a change applied in place loads; a type it shares never
    // counted the entry's failures, and nothing but its own VMs lifts its park.
    @Test(arguments: Rotation.allCases)
    func aSecretLoadedInPlaceLiftsTheScriptEntrysPark(_ rotation: Rotation) async throws {
        let root = try TemporaryFolders.make("reload-secret-park")
        let (yaml, token, cache) = try Self.scriptSecrets(root)
        let running = try await ScriptInputs.load(config: ReloadSamples.config(yaml), only: [])
        let parkLines = try LogLines()
        let units: [ParkUnit] = [.script("pool"), .script("plain"), .runnerType("agent")]
        let parks = TypeParks(
            rules: Dictionary(uniqueKeysWithValues: units.map { ($0, ParkRule(after: 1, duration: nil)) }),
            file: nil,
            logger: Logger(label: "sand.park", minimumLevel: .debug, sink: parkLines.sink)
        )
        for unit in units {
            #expect(await parks.failed(unit, vm: "vm", error: "script: exit 1: token rejected") != nil)
        }
        let f = try await InPlaceFixture(running: yaml, checker: realCheck(root), secrets: running, parks: parks)

        if rotation != .none {
            try Data("token-2\n".utf8).writeUnsynced(to: token)
        }
        if rotation == .both {
            try Data("cache-2\n".utf8).writeUnsynced(to: cache)
        }
        f.file.set(yaml + "# rotated\n")
        _ = await f.tick()

        #expect(f.adopted.list.count == 1)
        #expect(await f.drain.events.isEmpty)
        #expect(await (parks.park(of: .script("pool")) == nil) == (rotation != .none))
        #expect(await parks.park(of: .script("plain")) != nil)
        #expect(await parks.park(of: .runnerType("agent")) != nil)
        let line = switch rotation {
        case .none: "is no longer parked"
        case .token: "script entry pool is no longer parked: a new value of secrets.TOKEN was loaded without a reload"
        case .both: "script entry pool is no longer parked: new values of secrets.CACHE and secrets.TOKEN were loaded without a reload"
        }
        #expect(parkLines.count(line) == (rotation == .none ? 0 : 1), "\(parkLines.lines)")
        #expect(parkLines.count("is no longer parked") == (rotation == .none ? 0 : 1))
    }

    enum Unreadable: String, CaseIterable {
        case file
        case command
    }

    // As a reload's check refuses it: the running config, its secrets and its VMs stay as they are.
    @Test(arguments: Unreadable.allCases)
    func aSecretThatCanNoLongerBeReadRefusesTheChange(_ unreadable: Unreadable) async throws {
        let root = try TemporaryFolders.make("reload-secret-gone")
        let (yaml, token, cache) = try Self.scriptSecrets(root)
        let running = try await ScriptInputs.load(config: ReloadSamples.config(yaml), only: [])
        let before = try #require(running.holder(for: "pool")).current.secrets
        let f = try await InPlaceFixture(running: yaml, checker: realCheck(root), secrets: running)

        try FileManager.default.removeItem(at: unreadable == .file ? token : cache)
        f.file.set(yaml + "# rotated\n")
        _ = await f.tick()

        #expect(f.adopted.list.isEmpty)
        #expect(await f.drain.events.isEmpty)
        #expect(await f.controller.running == ReloadSamples.snapshot(yaml))
        #expect(running.holder(for: "pool")?.current.secrets == before)
        #expect(f.lines.count("running it without a reload") == 0)
        let reason = switch unreadable {
        case .file: "not applied: [error] script pool: Secret TOKEN not found at \(token.path)."
        case .command: "not applied: script pool: secrets.CACHE.command: /bin/cat exited with status 1"
        }
        #expect(f.lines.count(reason) == 1, "\(f.lines.lines)")
    }

    // GitHubService and the demand client sign each request with the holder's key, and on a 401 they ask the holder
    // to load the key again for the generation they signed with, then send the request again if the key changed.
    @Test func aRequestSignedWithTheOldKeyIsSentAgainWithTheNewOne() async throws {
        let first = try generateRSAKey()
        let second = try generateRSAKey()
        let holder = GitHubAppKeyHolder(
            source: .file("/keys/app.pem"),
            key: try GitHubAppKeyLoader.secKey(fromPEM: Data(first.pem.utf8), subject: "first"),
            loader: { _ async throws(GitHubAppKeyError) in throw .notAKey(subject: "the loader", reason: "a test that must not load") }
        )
        let signed = holder.currentGeneration
        #expect(holder.adopt(try GitHubAppKeyLoader.secKey(fromPEM: Data(second.pem.utf8), subject: "second")))
        #expect(!holder.adopt(try GitHubAppKeyLoader.secKey(fromPEM: Data(second.pem.utf8), subject: "again")))
        #expect(holder.currentGeneration == signed + 1)
        #expect(await holder.reload(rejectedGeneration: signed).outcome == .replaced)
        #expect(try jwtVerifies(try GitHubAuth(app: .appId(1), key: holder).token(), with: second.publicKey))
    }
}
