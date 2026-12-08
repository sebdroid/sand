import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private static let designExample = """
        runnerTypes:
          - name: macos-27
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
        github:
          - appId: 111111
            privateKeyPath: DOTCOM_KEY
            organizations: [my-org]
          - serverUrl: https://example.ghe.com
            appId: 42
            privateKeyPath: WORK_KEY
            organizations: [ios, platform]
        """

    private static let warmOnly = ConfigYAML.githubWarm("plain", key: "privateKeyPath: KEY", lineKeys: ["maxRunners: 1"])

    private static let mixed = """
        runnerTypes:
          - { name: plain, vm: { source: { type: local, name: golden } } }
          - { name: burst, vm: { source: { type: oci, image: ghcr.io/acme/burst:latest } }, maxRunners: 1 }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme], overrides: [{ runnerType: plain, warm: 1, maxRunners: 1 }] }
        """

    // A temporary state folder, Tart home and log for one sand run, with Tart answered by a fake host.
    private final class Setup: Sendable {
        let root = TemporaryFolders.path("run")
        let log = EventLog()
        let lines: LogLines
        let host: FakeVMHost

        init() throws {
            lines = try LogLines()
            host = FakeVMHost(vmName: "unused", tracksClones: true, log: log)
        }

        var stateDirectory: URL {
            root.appendingPathComponent("state/sand", isDirectory: true)
        }

        var detector: GuestOSDetector {
            GuestOSDetector(tartHome: root.appendingPathComponent("tart"))
        }

        var logger: Logger {
            Logger(label: "sand", minimumLevel: .debug, sink: lines.sink)
        }

        func key(_ name: String) throws -> String {
            let url = root.appendingPathComponent("keys/\(name).pem")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(testKeyPEM.utf8).writeUnsynced(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url.path
        }

        // KEY stands for a key file that exists, since the warm entries and demand clients read it.
        func config(_ yaml: String) throws -> Config {
            try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: try key("app"))).path)
        }

        func make(_ config: Config, only: [String] = [], carriedRuns: [String: Int] = [:], hostFacts: HostFacts = HostFacts(physicalMb: 24576 + 2048)) async throws -> RunSetup {
            let detector = detector
            return try await RunSetup.make(
                config: config,
                only: only,
                level: .critical,
                logSink: nil,
                processRunner: host,
                guestDetector: detector,
                stateDirectory: stateDirectory,
                keys: try await RunSetup.loadKeys(RunSetup.keyUses(config: config, only: only, guest: { detector.guest(for: $0) })),
                demandSession: FakeGitHubSession(),
                carriedRuns: carriedRuns,
                hostFacts: hostFacts,
                hostReading: FakeHostReading(outsideMb: 0),
                diskReading: FakeDiskReading(freeBytes: 200_000_000_000),
                logger: logger
            )
        }

        // The config.json Tart keeps beside a local VM, giving it `mb` of memory.
        func writeMemorySize(vm: String, mb: Int) throws {
            let url = root.appendingPathComponent("tart/vms/\(vm)/config.json")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"os":"linux","memorySize":\#(UInt64(mb) * 1_048_576)}"#.utf8).writeUnsynced(to: url)
        }

        func writeState(_ state: OnDemandState) throws {
            try OnDemandStateStore.open(directory: stateDirectory).write(state)
        }

        deinit {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    @Test func theDesignExampleWithOnlyRunnerTypesAndGithubPassesRunsChecks() async throws {
        let s = try Setup()
        let yaml = Self.designExample
            .replacingOccurrences(of: "DOTCOM_KEY", with: try s.key("dotcom"))
            .replacingOccurrences(of: "WORK_KEY", with: try s.key("work"))
        let config = try load(yaml)

        let warnings = try Run.check(config, path: "sand.yml", only: [], validator: ConfigValidator(detector: s.detector))
        let setup = try await s.make(config)

        #expect(warnings.allSatisfy { $0.severity == .warning })
        #expect(setup.runners.isEmpty)
        #expect(setup.scheduler != nil && setup.servesOnDemand)
    }

    @Test func aConfigThatServesNothingIsStillRefused() throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: box, vm: { source: { type: local, name: golden } } }
            github:
              - { appId: 1, privateKeyPath: \(try s.key("k")), organizations: [acme], offers: [] }
            """)

        let failure = #expect(throws: CommandFailure.self) { try Run.check(config, path: "/x/sand.yml", only: [], validator: ConfigValidator(detector: s.detector)) }

        #expect(failure?.exitCode == EX_CONFIG)
        #expect(failure?.problems == ["/x/sand.yml: \(Run.nothingToServe(config) ?? "")"])
    }

    @Test func anOnlyNameTheConfigDoesNotKnowIsABadCommandLine() throws {
        let s = try Setup()
        let config = try s.config(Self.warmOnly)

        let error = #expect(throws: ValidationError.self) { try Run.check(config, path: "sand.yml", only: ["plain", "nope"], validator: ConfigValidator(detector: s.detector)) }

        #expect(error?.message == "--only: unknown runner type or script entry 'nope'; known: plain.")
    }

    @Test func configErrorsComeBeforeAnUnknownOnlyName() throws {
        let s = try Setup()
        let config = try load(Self.warmOnly.replacingOccurrences(of: "KEY", with: "/nonexistent/key.pem"))

        let failure = #expect(throws: CommandFailure.self) { try Run.check(config, path: "/x/sand.yml", only: ["nope"], validator: ConfigValidator(detector: s.detector)) }

        #expect(failure?.problems == ["/x/sand.yml: github github.com: Private key not found at /nonexistent/key.pem."])
    }

    @Test func aWarmZeroEntryBuildsNoRunnerAndAddsTheScheduler() async throws {
        let s = try Setup()

        let setup = try await s.make(try s.config(Self.mixed))

        #expect(setup.runners.map(\.vmName) == ["plain-warm1"])
        #expect(setup.scheduler != nil && setup.servesOnDemand)
        #expect(setup.runners.allSatisfy { $0.observer != nil })
        #expect(FileManager.default.fileExists(atPath: OnDemandStateStore.lockURL(directory: s.stateDirectory).path))
    }

    @Test func aWarmEntryWhoseImageIsNotPulledYetReservesNoSlotAheadOfTheMacOSEntries() async throws {
        let s = try Setup()
        let golden = s.root.appendingPathComponent("tart/vms/golden")
        try FileManager.default.createDirectory(at: golden, withIntermediateDirectories: true)
        try Data(#"{"os":"darwin"}"#.utf8).writeUnsynced(to: golden.appendingPathComponent("config.json"))
        let setup = try await s.make(try s.config("""
            runnerTypes:
              - { name: lin, vm: { source: { type: oci, image: ghcr.io/acme/ubuntu:latest } } }
              - { name: mac, vm: { source: { type: local, name: golden } } }
            github:
              - appId: 1
                privateKeyPath: KEY
                organizations: [acme]
                overrides:
                  - { runnerType: lin, warm: 1, maxRunners: 1 }
                  - { runnerType: mac, warm: 2, maxRunners: 2 }
            """))
        let slots = try #require(setup.runners.first?.macOSSlots)
        let quiet = Logger(label: "test", minimumLevel: .critical)

        // If lin-warm1 held a reservation, mac-warm2 would wait for it and the suite's time limit would end the test.
        let first = Task { try await slots.acquireWarm("mac-warm1", guest: .macos, logger: quiet) }
        let second = Task { try await slots.acquireWarm("mac-warm2", guest: .macos, logger: quiet) }
        #expect(try await first.value)
        #expect(try await second.value)

        #expect(Set(await slots.holders()) == [.warm("mac-warm1"), .warm("mac-warm2")])
        #expect(try await slots.acquireWarm("lin-warm1", guest: .linux, logger: quiet) == false)
    }

    @Test func aWarmOnlyConfigWithNoStateFileCreatesNoSchedulerAndNoFile() async throws {
        let s = try Setup()

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(setup.runners.map(\.vmName) == ["plain-warm1"])
        #expect(setup.scheduler == nil && !setup.servesOnDemand)
        #expect(setup.runners.allSatisfy { $0.observer == nil })
        #expect(!FileManager.default.fileExists(atPath: s.stateDirectory.deletingLastPathComponent().path))
        #expect(s.log.entries.isEmpty)
    }

    @Test func aWarmOnlyConfigLeavesRecordsToTheSandRunThatHoldsTheLock() async throws {
        let s = try Setup()
        let holder = try OnDemandStateStore.open(directory: s.stateDirectory)
        try holder.write(OnDemandState(pid: getpid(), runners: [SchedulerFixture.record("macos-27-od1")]))

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(setup.runners.map(\.vmName) == ["plain-warm1"])
        #expect(setup.scheduler == nil)
        #expect(s.lines.count("on-demand runners on this Mac belong to sand run (pid \(getpid())); leaving them to it") == 1)
        #expect(try OnDemandStateStore.readWithoutLock(directory: s.stateDirectory)?.runners.count == 1)
        _ = holder
    }

    @Test func aWarmOnlyConfigCleansUpRecordsWhenItGetsTheLock() async throws {
        let s = try Setup()
        let tart = Tart(processRunner: s.host, logger: s.logger)
        try await tart.clone(source: "golden", name: "macos-27-od1")
        _ = try tart.run(name: "macos-27-od1")
        try s.writeState(OnDemandState(pid: 1, runners: [SchedulerFixture.record("macos-27-od1")]))

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(setup.runners.map(\.vmName) == ["plain-warm1"])
        #expect(setup.scheduler != nil && !setup.servesOnDemand)
        #expect(s.log.count("tart list") == 1)
    }

    private func record(_ vm: String, scope: RunnerScope = .organization("acme")) -> OnDemandRecord {
        warmRecord(vm: vm, name: "plain-0a1b2", scope: scope)
    }

    @Test func aRunningMacOSLeftoverWithARecordHoldsItsSlotBeforeAnyRunnerStarts() async throws {
        let s = try Setup()
        s.host.place("plain-warm1", running: true)
        try writeWarmRecord(record("plain-warm1"), in: WarmRecords.directory(stateDirectory: s.stateDirectory))

        let setup = try await s.make(try s.config(Self.warmOnly))

        let slots = try #require(setup.runners.first?.macOSSlots)
        #expect(await slots.holders() == [.warm("plain-warm1")])
        #expect(setup.recordRegistrations == nil && setup.scheduler == nil)
        #expect(setup.orphans.isEmpty)
        #expect(s.log.count("tart list") == 1)
        #expect(setup.warmLocks.contains { $0.vm == "plain-warm1" && $0.isHeld })
        setup.close()
        #expect(setup.warmLocks.allSatisfy { !$0.isHeld })
    }

    @Test func aRunningLinuxLeftoverWithARecordHoldsNoMacOSSlot() async throws {
        let s = try Setup()
        s.host.place("plain-warm1", running: true)
        try writeWarmRecord(warmRecord(vm: "plain-warm1", name: "plain-0a1b2", scope: .organization("acme"), guest: "linux"), in: WarmRecords.directory(stateDirectory: s.stateDirectory))

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(await setup.runners.first?.macOSSlots?.holders() == [])
        setup.close()
    }

    @Test func aConfigWithoutAHostSectionGetsALedgerOfTheMacsMemoryLessTheReserveAndMemoryUnlimitedGetsNone() async throws {
        let s = try Setup()
        try s.writeMemorySize(vm: "golden", mb: 8192)

        let plain = try await s.make(try s.config(Self.mixed))
        let memory = try #require(plain.runners.first?.memory)
        #expect(memory.budgetMb == 24576)
        #expect(await memory.view().holders == [.init(name: "plain-warm1", mb: 8602, kind: .reserved)])
        plain.close()

        let reserved = try await s.make(try s.config(Self.mixed + "\nhost: { memory: { reserve: 6GB } }\n"))
        #expect(reserved.runners.first?.memory?.budgetMb == 20480)
        reserved.close()

        let off = try await s.make(try s.config(Self.mixed + "\nhost: { memory: unlimited }\n"))
        #expect(off.runners.allSatisfy { $0.memory == nil })
        #expect(s.lines.count("memory for guests") == 2)
        #expect(s.lines.count("host.memory is unlimited, so sand does not add up the memory of its VMs") == 1)
        off.close()
    }

    @Test func aRunningLinuxLeftoverTakesItsEntrysMemoryAtItsOwnSize() async throws {
        let s = try Setup()
        s.host.place("plain-warm1", running: true)
        try s.writeMemorySize(vm: "plain-warm1", mb: 4096)
        try writeWarmRecord(warmRecord(vm: "plain-warm1", name: "plain-0a1b2", scope: .organization("acme"), guest: "linux"), in: WarmRecords.directory(stateDirectory: s.stateDirectory))

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(await setup.runners.first?.memory?.view().holders == [.init(name: "plain-warm1", mb: 4301, kind: .warm)])
        setup.close()
    }

    @Test func aRunningLinuxRecordFromBeforeTheRestartIsKeptAtItsOwnSize() async throws {
        let s = try Setup()
        let tart = Tart(processRunner: s.host, logger: s.logger)
        try await tart.clone(source: "golden", name: "ubuntu-od1")
        _ = try tart.run(name: "ubuntu-od1")
        try s.writeMemorySize(vm: "ubuntu-od1", mb: 2048)
        var record = SchedulerFixture.record("ubuntu-od1")
        record = OnDemandRecord(
            vm: record.vm, route: record.route, type: record.type, guest: "linux", apiURL: record.apiURL, app: record.app,
            scope: record.scope, runnerName: record.runnerName, runnerId: record.runnerId, phase: record.phase,
            registrationGone: record.registrationGone, createdAt: record.createdAt, phaseSince: record.phaseSince
        )
        try s.writeState(OnDemandState(pid: 1, runners: [record]))

        let setup = try await s.make(try s.config(Self.warmOnly))

        let holders = await setup.runners.first?.memory?.view().holders ?? []
        #expect(holders.contains(.init(name: "ubuntu-od1", mb: 2151, kind: .kept)))
        #expect(await setup.runners.first?.macOSSlots?.holders() == [])
        setup.close()
    }

    @Test func aRecordOfAnotherScopeIsRemovedThroughTheRegistrationsOfEveryApp() async throws {
        let s = try Setup()
        try writeWarmRecord(record("plain-warm1", scope: .repository("acme/tool")), in: WarmRecords.directory(stateDirectory: s.stateDirectory))

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(setup.recordRegistrations != nil)
        #expect(await setup.runners.first?.macOSSlots?.holders() == [])
    }

    // Taking out a target renumbers the warm VMs after it. Each name's records keep the scope its runner registered
    // in: a slot that now serves another organization removes its old runner through every App's registrations, and
    // the name no slot uses any more is settled as an earlier name's.
    @Test func renumberedWarmVMsSettleTheirRecordsThroughTheScopeTheyRegisteredIn() async throws {
        let s = try Setup()
        let directory = WarmRecords.directory(stateDirectory: s.stateDirectory)
        try writeWarmRecord(record("plain-warm1", scope: .organization("acme")), in: directory)
        try writeWarmRecord(record("plain-warm2", scope: .organization("middle")), in: directory)
        try writeWarmRecord(record("plain-warm3", scope: .organization("last")), in: directory)
        let config = try s.config(ConfigYAML.githubWarm("plain", key: "privateKeyPath: KEY").replacingOccurrences(of: "[acme]", with: "[acme, last]"))

        let setup = try await s.make(config)

        #expect(setup.runners.map(\.vmName) == ["plain-warm1", "plain-warm2"])
        #expect(config.warmRouteRunners().map { $0.config.provisioner.github?.organization } == ["acme", "last"])
        #expect(setup.recordRegistrations != nil)
        #expect(setup.orphans.map(\.vm) == ["plain-warm3"])
        setup.close()

        for (second, shared) in [("middle", true), ("last", false)] {
            let s = try Setup()
            let directory = WarmRecords.directory(stateDirectory: s.stateDirectory)
            try writeWarmRecord(record("plain-warm1", scope: .organization("acme")), in: directory)
            try writeWarmRecord(record("plain-warm2", scope: .organization(second)), in: directory)

            let setup = try await s.make(try s.config(ConfigYAML.githubWarm("plain", key: "privateKeyPath: KEY").replacingOccurrences(of: "[acme]", with: "[acme, last]")))

            #expect((setup.recordRegistrations != nil) == shared, "plain-warm2 registered in \(second)")
            #expect(setup.orphans.isEmpty)
            setup.close()
        }
    }

    @Test func recordsOfAVMNoSlotHereUsesAreSettledUnlessAnotherProcessHoldsThem() async throws {
        let s = try Setup()
        let directory = WarmRecords.directory(stateDirectory: s.stateDirectory)
        s.host.place("renamed", running: true)
        try writeWarmRecord(record("renamed"), in: directory)
        try writeWarmRecord(record("theirs"), in: directory)
        let other = WarmVMLock(directory: directory, vm: "theirs")
        #expect(other.acquire() == .acquired)

        let setup = try await s.make(try s.config(Self.warmOnly))

        #expect(setup.orphans.map(\.vm) == ["renamed"])
        #expect(await setup.runners.first?.macOSSlots?.holders() == [.kept("renamed")])
        #expect(await setup.runners.first?.memory?.view().holders.filter { $0.kind == .kept } == [.init(name: "renamed", mb: 0, kind: .kept)])
        #expect(s.lines.count("settling the warm runner records of VM renamed, which this config does not keep warm") == 1)
        #expect(s.lines.count("the warm runner records of VM theirs belong to another sand process (pid \(getpid())); leaving them and the VM alone") == 1)
        setup.close()
        other.release()
    }

    @Test func aScriptSlotSettlesRecordsOfItsVMToo() async throws {
        let s = try Setup()

        let setup = try await s.make(try s.config(ConfigYAML.script("lint")))

        #expect(setup.runners.map { $0.leftovers?.vm } == ["lint-1"])
    }

    @Test func everyWarmSlotsRegistrationsShareOneViewOfGitHubsLimits() async throws {
        let s = try Setup()
        let setup = try await s.make(try s.config(ConfigYAML.githubWarm("plain", warm: 2, key: "privateKeyPath: KEY", lineKeys: ["maxRunners: 2"])))

        let holds = setup.runners.compactMap { $0.stopRegistrations?.service.holds }
        #expect(holds.count == 2)
        #expect(holds.count == 2 && holds[0] === holds[1])
    }

    @Test func aSecondSandRunWithOnDemandRoutesRefuses() async throws {
        let s = try Setup()
        let holder = try OnDemandStateStore.open(directory: s.stateDirectory)

        let failure = await #expect(throws: CommandFailure.self) { try await s.make(try s.config(Self.mixed)) }

        #expect(failure == CommandFailure(problems: [RunStateError.locked(holder: "pid \(getpid())").description]))
        #expect(failure?.problems == ["another sand run (pid \(getpid())) runs on-demand runners on this Mac; one of them per Mac keeps one count of macOS slots"])
        #expect(failure?.exitCode == EX_CONFIG)
        _ = holder
    }

    @Test func aReloadCheckRefusedByAnotherRunsStateLockExitsAsAHostProblem() async throws {
        let s = try Setup()
        let holder = try OnDemandStateStore.open(directory: s.stateDirectory)
        let config = try s.config(Self.mixed)
        let detector = s.detector

        let failure = await #expect(throws: CommandFailure.self) {
            try await RunSetup.preflight(config: config, only: [], guest: { detector.guest(for: $0) }, stateDirectory: s.stateDirectory, holdsStateLock: false, logger: s.logger)
        }

        #expect(failure?.problems == [RunStateError.locked(holder: "pid \(getpid())").description])
        #expect(failure?.exitCode == EX_CONFIG)
        _ = holder
    }

    @Test func anUnreadableStateFileRefusesOnDemandAndIsOnlyLoggedForWarmEntries() async throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.stateDirectory, withIntermediateDirectories: true)
        let path = OnDemandStateStore.fileURL(directory: s.stateDirectory).path
        try Data("not json".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
        let recovery = "move \(path) aside, delete leftover <name>-od<n> VMs with tart delete, and remove their runners in GitHub's runner settings"

        let failure = await #expect(throws: CommandFailure.self) { try await s.make(try s.config(Self.mixed)) }
        let warm = try await s.make(try s.config(Self.warmOnly))

        #expect(failure?.exitCode == EX_CONFIG)
        #expect(failure?.problems.count == 1)
        #expect(failure?.problems.first?.hasPrefix("sand run cannot tell which on-demand VMs and runners are its own: ") == true)
        #expect(failure?.problems.first?.hasSuffix(recovery) == true)
        #expect(warm.runners.map(\.vmName) == ["plain-warm1"] && warm.scheduler == nil)
        #expect(s.lines.count(recovery) == 1)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "not json")
    }

    @Test func preparePullsEachServedTypesImageOnce() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: mac, vm: { source: { type: oci, image: ghcr.io/acme/mac:latest } } }
              - { name: mac-big, vm: { source: { type: oci, image: ghcr.io/acme/mac:latest } } }
              - { name: tool, vm: { source: { type: oci, image: ghcr.io/acme/tool:latest } } }
              - { name: box, vm: { source: { type: local, name: golden } } }
            github:
              - { name: one, appId: 1, privateKeyPath: /dev/null, organizations: [acme] }
              - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /dev/null, organizations: [ios] }
              - { name: linter, vm: { source: { type: oci, image: ghcr.io/acme/tool:latest } } }
            script:
              - { name: lint, runnerType: linter, run: "true" }
            """)

        #expect(try await Prepare.pull(config: config, only: [], processRunner: s.host, level: .critical, logSink: nil, logger: s.logger) == .init())

        #expect(s.log.count("tart pull ghcr.io/acme/mac:latest") == 1)
        #expect(s.log.count("tart pull ghcr.io/acme/tool:latest") == 1)
        #expect(s.log.count("tart pull") == 2)
        #expect(s.lines.count("prepare: local source golden for box; skipping registry pull") == 1)
        #expect(s.lines.count("prepare: image ghcr.io/acme/tool:latest for tool") == 1)
    }

    @Test func prepareLeavesOutAPullPastTheReserveSaysWhichAndWhyAndPullsTheRest() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: agent, vm: { source: { type: oci, image: ghcr.io/acme/agent:latest }, guest: linux } }
            script:
              - { name: pool, runnerType: agent, run: x }
            """)
        let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes)
        let gate = HostDisk(limit: DiskLimit(), reading: reading, tartHome: s.root.appendingPathComponent("tart"))

        #expect(try await Prepare.pull(config: config, only: [], processRunner: s.host, level: .critical, logSink: nil, logger: s.logger, pullGate: gate) == .init(left: 1))
        #expect(s.log.count("tart pull") == 0)
        #expect(s.lines.count("prepare: image ghcr.io/acme/agent:latest for agent left out: not pulling ghcr.io/acme/agent:latest yet: ") == 1)

        reading.set(freeBytes: 50_000_000_000)
        #expect(try await Prepare.pull(config: config, only: ["pool"], processRunner: s.host, level: .critical, logSink: nil, logger: s.logger, pullGate: gate) == .init())
        #expect(s.log.count("tart pull ghcr.io/acme/agent:latest") == 1)
        #expect(s.lines.count("prepare: image ghcr.io/acme/agent:latest for agent") == 3)
    }

    // A failed pull is counted for exit 1, and the other pulls still run, as the builds do after them.
    @Test func aPullThatFailsIsCountedAndTheOthersStillRun() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: mac, vm: { source: { type: oci, image: ghcr.io/acme/mac:latest } } }
              - { name: tool, vm: { source: { type: oci, image: ghcr.io/acme/tool:latest } } }
            github:
              - { name: one, appId: 1, privateKeyPath: /dev/null, organizations: [acme] }
            """)
        s.host.failTart("pull", times: 1, stderr: "registry unavailable")

        let code = try await Prepare.run(config: config, only: [], processRunner: s.host, level: .critical, logSink: nil, logger: s.logger, pullGate: nil, build: nil)

        #expect(code == 1)
        #expect(s.lines.count("prepare: image ghcr.io/acme/mac:latest for mac failed: ") == 1)
        #expect(s.log.count("tart pull ghcr.io/acme/tool:latest") == 1)
        #expect(s.lines.count("prepare complete, 1 failed") == 1)
    }

    @Test func theImageCoordinatorCoversTheSourcesOfServedTypes() throws {
        let config = try load("""
            runnerTypes:
              - { name: mac, vm: { source: { type: oci, image: ghcr.io/acme/mac:latest } } }
              - { name: other, vm: { source: { type: oci, image: ghcr.io/acme/other:latest } } }
            github:
              - { appId: 1, privateKeyPath: /dev/null, organizations: [acme] }
            """)
        let types = config.resolvedRunnerTypes

        let plan = RunPlan(config: config, only: ["mac"], guest: { $0.guestOverride })
        let coordinator = try #require(ImageRefreshCoordinator(sources: plan.sources))

        #expect(coordinator.refreshes(try #require(types[0].vm?.source)))
        #expect(!coordinator.refreshes(try #require(types[1].vm?.source)))
    }

    @Test func theWarmLoopsOfATypeWithStopAfterShareOneBudgetThatAReloadCarries() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden }, guest: linux }, stopAfter: 5 }
              - { name: plain, vm: { source: { type: local, name: golden }, guest: linux } }
            script:
              - { name: pool, runnerType: agent, run: x, warm: 2 }
              - { name: more, runnerType: agent, run: x }
              - { name: free, runnerType: plain, run: x }
            """)

        let setup = try await s.make(config, carriedRuns: ["runnerType agent": 3])

        let budgets = setup.runners.map(\.budget)
        #expect(setup.runners.map(\.vmName) == ["pool-1", "pool-2", "more-1", "free-1"])
        #expect(budgets[0] != nil && budgets[0] === budgets[1] && budgets[1] === budgets[2])
        #expect(budgets[3] == nil)
        #expect(setup.runners.map(\.config.stopAfter) == [5, 5, 5, nil])
        #expect(await budgets[0]?.finished == 3)
        #expect(await setup.drain.completedRuns()["runnerType agent"] == 3)
    }

    @Test func aParkEndsAWarmLoopOnlyWhenEveryLoopHasStopAfterAndNothingBootsOnDemand() async throws {
        let s = try Setup()
        let key = try s.key("app")
        let bounded = """
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden }, guest: linux }, stopAfter: 3 }
              - { name: other, vm: { source: { type: local, name: golden }, guest: linux }, stopAfter: 1 }
              - { name: free, vm: { source: { type: local, name: golden }, guest: linux }, maxRunners: 1 }
            script:
              - { name: pool, runnerType: agent, run: x, warm: 2 }
              - { name: more, runnerType: other, run: x }

            """
        func ends(_ yaml: String, only: [String] = []) async throws -> [Bool] {
            let setup = try await s.make(try load(yaml), only: only)
            defer { setup.close() }
            return setup.runners.map(\.parkEndsRun)
        }

        #expect(try await ends(bounded) == [true, true, true])
        #expect(try await ends(bounded + "  - { name: open, runnerType: free, run: x }\n") == [false, false, false, false])
        #expect(try await ends(bounded + "  - { name: open, runnerType: free, run: x }\n", only: ["pool", "more"]) == [true, true, true])
        #expect(try await ends(bounded + """
            github:
              - { appId: 1, privateKeyPath: \(key), organizations: [acme], offers: [free] }
            """) == [false, false, false])
    }

    @Test func aWarmRouteOfTheTypeCountsTowardTheSameBudgetAsItsScriptEntries() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden }, guest: linux }, stopAfter: 4 }
            github:
              - { appId: 1, privateKeyPath: \(try s.key("app")), organizations: [acme], offers: [agent], overrides: [{ runnerType: agent, warm: 1, maxRunners: 1 }] }
            script:
              - { name: pool, runnerType: agent, run: x }
            """)
        _ = try Run.check(config, path: "sand.yml", only: [], validator: ConfigValidator(detector: s.detector))

        let setup = try await s.make(config)

        #expect(setup.runners.map(\.vmName) == ["agent-warm1", "pool-1"])
        #expect(setup.runners[0].budget != nil && setup.runners[0].budget === setup.runners[1].budget)
        #expect(!setup.servesOnDemand)
    }

    @Test func aScriptEntrysVMsReserveMemoryCoresAndDiskAsTheWarmVMsOfItsTypeDo() async throws {
        let s = try Setup()
        let config = try load("""
            host: { cores: { use: 6 } }
            runnerTypes:
              - { name: agent, vm: { source: { type: local, name: golden }, guest: linux, hardware: { ramGb: 4, cpuCores: 2 } } }
            github:
              - { appId: 1, privateKeyPath: \(try s.key("app")), organizations: [acme], offers: [agent], overrides: [{ runnerType: agent, warm: 1, maxRunners: 1 }] }
            script:
              - { name: pool, runnerType: agent, run: x, warm: 2 }
            """)

        let setup = try await s.make(config)

        #expect(setup.runners.map(\.vmName) == ["agent-warm1", "pool-1", "pool-2"])
        let memory = try #require(setup.runners.first?.memory)
        #expect(setup.runners.allSatisfy { $0.memory === memory && $0.hostDisk != nil && $0.hostDisk === setup.runners[0].hostDisk && $0.hostLive != nil })
        #expect(await memory.view().holders == ["agent-warm1", "pool-1", "pool-2"].map { .init(name: $0, mb: 4301, kind: .reserved, cores: 2) })
        #expect(await memory.view().freeCores == 0)
        #expect(s.lines.count("warm VMs hold 12.6 GB, 11.4 GB left for on-demand VMs") == 1)
        setup.close()

        let only = try await s.make(config, only: ["pool"])
        #expect(await only.runners.first?.memory?.view().holders.map(\.name) == ["pool-1", "pool-2"])
        #expect(s.lines.count("warm VMs hold 8.4 GB, 15.6 GB left for on-demand VMs") == 1)
        only.close()
    }

    @Test func theFullRunnerTypesFixtureStarts() async throws {
        let s = try Setup()
        let yaml = try String(contentsOf: Self.fixtures.appendingPathComponent("sample_runner_types_full_config.yml"), encoding: .utf8)
            .replacingOccurrences(of: "~/.config/sand/dotcom.pem", with: try s.key("dotcom"))
            .replacing(#/privateKeyCommand: \[.*\]/#, with: "privateKeyCommand: [/bin/cat, \(try s.key("work"))]")
            .replacingOccurrences(of: "~/.config/sand/buildkite-token", with: try writeTempFile(contents: "agent-token\n").path)
            .replacing(#/command: \[/usr/local/bin/aws.*\]/#, with: "command: [/bin/echo, cache-token]")
        let config = try load(yaml)

        _ = try Run.check(config, path: "sand.yml", only: [], validator: ConfigValidator(detector: s.detector))
        let setup = try await s.make(config)

        #expect(setup.runners.map(\.vmName) == ["macos-26-warm1", "buildkite-1"])
        #expect(setup.runners.last?.scriptInput.current.secrets.map(\.name) == ["BUILDKITE_AGENT_TOKEN", "CACHE_TOKEN"])
        #expect(setup.runners.last?.scriptInput.current.secrets.last?.value == "cache-token")
        #expect(setup.runners.last?.scriptInput === setup.scriptInputs.holder(for: "buildkite"))
        #expect(setup.runners.first?.scriptInput.current.secrets.isEmpty == true)
        #expect(setup.scheduler != nil && setup.servesOnDemand)
        #expect(setup.runners.allSatisfy { $0.observer != nil })
    }

    @Test func aFailedStopAfterEntryEndsTheGroupAndTheSchedulerStopsItsRunnersByTheRule() async throws {
        let f = try await SchedulerFixture()
        f.demand.setJobs([f.job(7001)])
        let warmHost = FakeVMHost(vmName: "slot")
        let release = Flag()
        warmHost.failTart("clone", times: 1)
        warmHost.onTart("clone") { _ in
            while !release.isSet {
                await pauseIgnoringCancellation(for: .milliseconds(10))
            }
        }
        let setup = RunSetup(
            runners: [makeRunner(host: warmHost, provisionerRun: "true")],
            warmSlots: [],
            scheduler: f.scheduler,
            servesOnDemand: true,
            keys: GitHubAppKeys()
        )

        let work = Task { try await setup.run() }
        try await f.listen(session: 1, vm: "macos-27-od1")
        release.set()
        let result = await work.result

        #expect(throws: (any Error).self) { try result.get() }
        #expect(try f.index("DELETE 42") < f.index("tart stop macos-27-od1"))
        #expect(!f.host.isListed("macos-27-od1"))
        #expect(try f.recorded("macos-27-od1") == nil)
    }

    @Test func aNewSetupNeverReadsParksBack() async throws {
        let s = try Setup()
        let park = Park(failures: 3, lastVM: "macos-27-od1", lastError: "boot: the VM got no IP address", since: Date(), until: nil, untilDate: nil)
        let own = ParkFile(stateDirectory: s.stateDirectory)
        let dead = ParkFile(stateDirectory: s.stateDirectory, pid: Int32.max)
        let other = ParkFile(stateDirectory: s.stateDirectory, pid: 1)
        for file in [own, dead, other] {
            try file.write([.runnerType(named: "macos-27"): park])
        }
        try s.writeState(OnDemandState(pid: 1, backoffs: [
            RecordedBackoff(key: "type macos-27", failures: 5, until: Date().addingTimeInterval(3_600), lastError: "boot: the VM got no IP address"),
        ]))
        let config = try s.config("""
            runnerTypes:
              - { name: macos-27, vm: { source: { type: local, name: golden } } }
            github:
              - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
            """)

        let setup = try await s.make(config)
        let parks = try #require(setup.parks)

        #expect(await parks.all().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: own.url.path))
        #expect(!FileManager.default.fileExists(atPath: dead.url.path))
        #expect(FileManager.default.fileExists(atPath: other.url.path))
        let unit = ParkUnit.runnerType(named: "macos-27")
        #expect(await parks.failed(unit, vm: "macos-27-od2", error: "boot: the VM got no IP address") == nil)
        #expect(await parks.failed(unit, vm: "macos-27-od3", error: "boot: the VM got no IP address") == nil)
        #expect(await parks.failed(unit, vm: "macos-27-od4", error: "boot: the VM got no IP address") != nil)
        #expect(FileManager.default.fileExists(atPath: own.url.path))

        setup.close()

        #expect(!FileManager.default.fileExists(atPath: own.url.path))
    }

    @Test func everyWarmLoopReportsToTheSetupsBookWithItsOwnUnit() async throws {
        let s = try Setup()
        let config = try load("""
            runnerTypes:
              - { name: Mac, vm: { source: { type: local, name: golden }, guest: linux } }
              - { name: agent, vm: { source: { type: local, name: golden }, guest: linux } }
            github:
              - { name: work, appId: 1, privateKeyPath: \(try s.key("app")), organizations: [acme], offers: [Mac], overrides: [{ runnerType: Mac, warm: 1, maxRunners: 1 }] }
            script:
              - { name: buildkite, runnerType: agent, run: agent start }
            """)

        let setup = try await s.make(config)
        let parks = try #require(setup.parks)

        #expect(setup.runners.map(\.vmName) == ["Mac-warm1", "buildkite-1"])
        #expect(setup.runners.map(\.parking?.unit) == [.runnerType("mac"), .script("buildkite")])
        #expect(setup.runners.map(\.parking?.listenUnit) == [.route(type: "mac", server: "work"), nil])
        #expect(setup.runners.allSatisfy { $0.parking?.parks === parks })
        #expect(Set(config.parkRules(only: []).keys).isSuperset(of: setup.runners.flatMap { $0.parking?.units ?? [] }))
    }

    @Test func onlyServedUnitsGetARule() throws {
        let config = try load("""
            defaults:
              parkAfter: 4
            runnerTypes:
              - { name: macos-27, vm: { source: { type: local, name: golden } }, parkFor: 1h }
              - { name: Ubuntu, vm: { source: { type: local, name: golden } } }
              - { name: agent, vm: { source: { type: local, name: golden } }, parkAfter: never }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme], offers: [macos-27, Ubuntu] }
            script:
              - { name: buildkite, runnerType: agent, run: agent start }
            """)

        #expect(config.parkRules(only: []) == [
            .runnerType("macos-27"): ParkRule(after: 4, duration: .seconds(3_600)),
            .route(type: "macos-27", server: "github.com"): ParkRule(after: 4, duration: .seconds(3_600)),
            .runnerType("ubuntu"): ParkRule(after: 4, duration: nil),
            .route(type: "ubuntu", server: "github.com"): ParkRule(after: 4, duration: nil),
            .script("buildkite"): ParkRule(after: nil, duration: nil),
        ])
        #expect(config.parkRules(only: ["ubuntu", "buildkite"]) == [
            .runnerType("ubuntu"): ParkRule(after: 4, duration: nil),
            .route(type: "ubuntu", server: "github.com"): ParkRule(after: 4, duration: nil),
            .script("buildkite"): ParkRule(after: nil, duration: nil),
        ])
    }
}

private final class Flag: Sendable {
    private let value = Mutex(false)

    var isSet: Bool {
        value.withLock { $0 }
    }

    func set() {
        value.withLock { $0 = true }
    }
}
