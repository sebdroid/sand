import Darwin
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct BoundedRunParkTests {
    private let quiet = Logger(label: "test", minimumLevel: .critical)

    // A loop whose VM asks for more cores than the Mac gives guests, which parks it until a reload.
    private func tooLarge(_ host: FakeVMHost, stopAfter: Int, parkEndsRun: Bool) -> Runner {
        let tart = Tart(processRunner: host, logger: quiet)
        let vm = Config.VM(
            source: .init(type: .local, image: nil, name: "golden"), hardware: Config.Hardware(ramGb: 4, cpuCores: 8, display: nil, audio: nil),
            mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux"
        )
        let config = Config.RunnerConfig(
            name: host.vmName, vm: vm, provisioner: .init(type: .script, script: .init(run: "run"), github: nil), preRun: nil, postRun: nil, stopAfter: stopAfter, healthCheck: nil
        )
        return Runner(
            tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(), runnerCache: RunnerCache(), config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(), vmName: host.vmName, logLabel: host.vmName, logLevel: .critical, logSink: nil,
            sshRetryDelays: [], sshWaitInterval: 0.001,
            memory: MemoryBudget(budgetMb: nil, coreBudget: 6, warmReservations: [(host.vmName, 0)]),
            guestDetector: GuestOSDetector(tartHome: TemporaryFolders.path("tart")),
            budget: config.stopAfter.map { RunBudget(limit: $0) },
            parking: WarmParking(parks: TypeParks(rules: [:], file: nil, logger: quiet), unit: .script("big")),
            parkEndsRun: parkEndsRun
        )
    }

    private let parkLine = "big-1 needs 8 cores, more than the 6 cores for guests on this Mac; it boots nothing until the config is reloaded or sand restarts"

    @Test func aParkedLoopEndsTheRunWithOneLineOnceEveryOtherLoopHasFinished() async throws {
        let log = EventLog()
        let finishing = FakeVMHost(vmName: "small-1", log: log)
        let setup = RunSetup(
            runners: [tooLarge(FakeVMHost(vmName: "big-1"), stopAfter: 2, parkEndsRun: true), makeRunner(host: finishing, provisionerRun: "true", stopAfter: 2)],
            warmSlots: [],
            scheduler: nil,
            servesOnDemand: false,
            keys: GitHubAppKeys()
        )

        let result = await Task { try await setup.run() }.result

        #expect(throws: CommandFailure(
            problems: ["stopAfter: script entry big is parked until a reload, and every other run has ended, so sand exits 1: \(parkLine)"],
            exitCode: EXIT_FAILURE
        )) { try result.get() }
        #expect(log.count("tart clone") == 2)
    }

    @Test(arguments: [true, false])
    func aParkedLoopEndsItselfOnlyWhenTheSetupSaysNothingElseWouldEndItsWait(parkEndsRun: Bool) async throws {
        let runner = tooLarge(FakeVMHost(vmName: "big-1"), stopAfter: 1, parkEndsRun: parkEndsRun)
        let work = Task { try await runner.run() }

        try await waitUntil("its slot to give back its cores") { await runner.memory?.view().holders.isEmpty == true }
        work.cancel()

        let error = await #expect(throws: (any Error).self) { try await work.value }
        #expect((error is BoundedRunParked) == parkEndsRun)
        #expect((error is CancellationError) == !parkEndsRun)
    }

    @Test func aParkedUnitWhoseRunsItsOtherLoopsUsedUpEndsTheRunCleanly() async throws {
        let spent = RunBudget(limit: 2, finished: 2)
        let short = RunBudget(limit: 2, finished: 1)
        let parked = [
            BoundedRunParked(unit: "runner type agent", line: "agent-warm1 cannot fit", budget: spent),
            BoundedRunParked(unit: "script entry pool", line: "pool-1 cannot fit", budget: short),
            BoundedRunParked(unit: "script entry pool", line: "pool-2 cannot fit", budget: short),
            BoundedRunParked(unit: "script entry box", line: "box-1 cannot fit", budget: RunBudget(limit: 1)),
        ]

        #expect(await BoundedRunParked.exit(Array(parked.prefix(1))) == nil)
        #expect(await BoundedRunParked.exit(parked)?.problems == [
            "stopAfter: script entry pool and script entry box are parked until a reload, and every other run has ended, so sand exits 1: pool-1 cannot fit; box-1 cannot fit",
        ])
        #expect(await BoundedRunParked.exit(parked)?.exitCode == EXIT_FAILURE)
    }
}
