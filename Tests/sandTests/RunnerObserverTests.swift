import Foundation
import Synchronization
import Testing
@testable import sand

private final class PhaseLog: RunnerObserver {
    private let phases = Mutex<[WarmPhase]>([])
    private let log: EventLog?

    init(log: EventLog? = nil) {
        self.log = log
    }

    var all: [WarmPhase] {
        phases.withLock { $0 }
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        log?.append("observer \(phase)")
        phases.withLock { $0.append(phase) }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunnerObserverTests {
    private func githubSession() -> FakeGitHubSession {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        return session
    }

    private func runner(
        host: FakeVMHost,
        observer: RunnerObserver?,
        stopAfter: Int?,
        github: Bool = true,
        slots: MacOSSlots? = nil,
        logSink: LogFileSink? = nil,
        control: RunnerControl = RunnerControl()
    ) throws -> Runner {
        let directory = TemporaryFolders.path("observer")
        let cache = try verifiedRunnerCache(in: directory)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: logger)
        let provisioner: Config.Provisioner = github
            ? .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil))
            : .init(type: .script, script: .init(run: "run-job"), github: nil)
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [],
                runnerCache: .copy, runnerCacheFolder: cache.path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard
            ),
            provisioner: provisioner,
            preRun: nil,
            postRun: nil,
            stopAfter: stopAfter,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        let ending = firstFailureParking(host.vmName, stopAfter: stopAfter)
        return Runner(
            tart: tart,
            github: github ? GitHubService(auth: MockAuth(), session: githubSession(), organization: "org", repository: nil, host: .dotCom) : nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: control,
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .debug,
            logSink: logSink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            observer: observer,
            budget: config.stopAfter.map { RunBudget(limit: $0) },
            parking: ending.parking,
            parkEndsRun: ending.parkEndsRun
        )
    }

    private func runShPrintsBothMarkers(_ host: FakeVMHost, exitCode: Int32 = 0) {
        host.onStart(GitHubProvisioner.jitConfigVariable, withLines: { _, lines in
            ProcessHandle(
                waitAsync: {
                    lines?.onLine("2026-01-01 10:00:00Z: Listening for Jobs")
                    lines?.onLine("2026-01-01 10:00:04Z: Running job: build")
                    if exitCode != 0 {
                        throw sshFailure(exitCode: exitCode)
                    }
                    return succeeded()
                },
                terminate: {}
            )
        })
    }

    @Test func aWarmRunnerReportsBootingStartedBothMarkersAndFinishedWithTheExitCode() async throws {
        let host = FakeVMHost(vmName: "slot")
        runShPrintsBothMarkers(host)
        let observer = PhaseLog()

        try await runner(host: host, observer: observer, stopAfter: 1).run()

        let phases = observer.all
        #expect(phases.count == 5)
        guard phases.count == 5, case let .started(name) = phases[1] else {
            Issue.record("expected booting, started, listening, busy and finished; got \(phases)")
            return
        }
        #expect(name.hasPrefix("slot-"))
        #expect(phases == [.booting, .started(runnerName: name), .listening, .busy, .finished(jobSeen: true, exitCode: 0)])
    }

    @Test func aRunShThatEndsWithoutAJobFinishesWithItsExitCode() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in ProcessHandle(waitAsync: { throw sshFailure(exitCode: 3) }, terminate: {}) }
        let observer = PhaseLog()

        #expect(await firstFailure(try runner(host: host, observer: observer, stopAfter: 1)) == "run.sh: exit 3 before Listening for Jobs")

        #expect(observer.all.first == .booting)
        // The park reports the loop finished once more, as it gives back what the slot held.
        let finishes = observer.all.filter { if case .finished = $0 { true } else { false } }
        #expect(finishes.first == .finished(jobSeen: false, exitCode: 3))
        #expect(!observer.all.contains(.listening) && !observer.all.contains(.busy))
    }

    @Test func anEndlessRunnerReportsBootingAgainAfterItsRestart() async throws {
        let host = FakeVMHost(vmName: "slot")
        runShPrintsBothMarkers(host)
        let observer = PhaseLog()
        let runner = try runner(host: host, observer: observer, stopAfter: nil)

        let task = Task { try await runner.run() }
        try await waitUntil("the second boot") { observer.all.filter { $0 == .booting }.count >= 2 }
        task.cancel()
        _ = await task.result

        let phases = observer.all
        try #require(phases.count >= 6)
        #expect(phases[4] == .finished(jobSeen: true, exitCode: 0))
        #expect(phases[5] == .booting)
    }

    @Test func bootingComesAfterTheSlotWaitAndBeforeTheClone() async throws {
        let log = EventLog()
        let host = FakeVMHost(vmName: "slot", log: log)
        host.onStart("run-job") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let observer = PhaseLog(log: log)
        let slots = MacOSSlots(capacity: 1, warmReservations: ["first", "slot"])
        let logger = Logger(label: "test", minimumLevel: .critical)
        _ = try await slots.acquireWarm("first", guest: nil, logger: logger)
        let logPath = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        let sink = try LogFileSink(path: logPath)
        let runner = try runner(host: host, observer: observer, stopAfter: 1, github: false, slots: slots, logSink: sink)

        let task = Task { try await runner.run() }
        try await waitUntil("the slot wait", every: .milliseconds(10)) {
            ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").contains("waiting for a macOS slot")
        }
        #expect(observer.all.isEmpty)
        log.append("release first")
        await slots.release(.warm("first"))
        try await task.value

        #expect(try #require(log.first("release first")) < #require(log.first("observer booting")))
        #expect(try #require(log.first("observer booting")) < #require(log.first("tart clone")))
        #expect(observer.all == [.booting, .finished(jobSeen: false, exitCode: nil)])
    }

    // A stop reads run.sh's output for a job even without an observer or a drain.
    @Test func withoutAnObserverAStopStillSeesTheJob() async throws {
        let host = FakeVMHost(vmName: "slot")
        let control = RunnerControl()
        let listener = FakeListener(log: EventLog())
        host.onStart(GitHubProvisioner.jitConfigVariable, withLines: { _, lines in listener.handle(lines) })
        let work = Task { try await runner(host: host, observer: nil, stopAfter: 1, control: control).run() }
        try await waitUntil("run.sh") { host.callCount(GitHubProvisioner.jitConfigVariable) == 1 }

        listener.print("Running job: build")
        try await waitUntil("the job seen") { await control.holdForStop() }
        listener.end(exitCode: 0)
        try await work.value
    }
}
