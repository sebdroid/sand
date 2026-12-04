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

private final class SeenLines: Sendable {
    private let seen = Mutex<[Bool]>([])

    var all: [Bool] {
        seen.withLock { $0 }
    }

    func add(_ hadLines: Bool) {
        seen.withLock { $0.append(hadLines) }
    }
}

@Suite(.timeLimit(.minutes(1)))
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
        logSink: LogFileSink? = nil
    ) throws -> Runner {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("observer-\(UUID().uuidString)")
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
                cache: Config.Cache(hostPath: cache.path, name: nil),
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
        return Runner(
            tart: tart,
            github: github ? GitHubService(auth: MockAuth(), session: githubSession(), organization: "org", repository: nil, host: .dotCom) : nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .debug,
            logSink: logSink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            macOSSlots: slots,
            observer: observer
        )
    }

    private func runShPrintsBothMarkers(_ host: FakeVMHost, exitCode: Int32 = 0) {
        host.onStart("--jitconfig", withLines: { _, lines in
            ProcessHandle(
                waitAsync: {
                    lines?.onLine("2026-12-04 10:00:00Z: Listening for Jobs")
                    lines?.onLine("2026-12-04 10:00:04Z: Running job: build")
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
        host.onStart("--jitconfig") { _ in ProcessHandle(waitAsync: { throw sshFailure(exitCode: 3) }, terminate: {}) }
        let observer = PhaseLog()

        await #expect(throws: (any Error).self) {
            try await runner(host: host, observer: observer, stopAfter: 1).run()
        }

        #expect(observer.all.first == .booting)
        #expect(observer.all.last == .finished(jobSeen: false, exitCode: 3))
        #expect(!observer.all.contains(.listening) && !observer.all.contains(.busy))
    }

    @Test func anEndlessRunnerReportsBootingAgainAfterItsRestart() async throws {
        let host = FakeVMHost(vmName: "slot")
        runShPrintsBothMarkers(host)
        let observer = PhaseLog()
        let runner = try runner(host: host, observer: observer, stopAfter: nil)

        let task = Task { try await runner.run() }
        for _ in 0..<2_000 where observer.all.filter({ $0 == .booting }).count < 2 {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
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
        let logPath = FileManager.default.temporaryDirectory.appendingPathComponent("observer-\(UUID().uuidString).log").path
        let sink = try LogFileSink(path: logPath)
        let runner = try runner(host: host, observer: observer, stopAfter: 1, github: false, slots: slots, logSink: sink)

        let task = Task { try await runner.run() }
        for _ in 0..<2_000 where !((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").contains("waiting for a macOS slot") {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        #expect(observer.all.isEmpty)
        log.append("release first")
        await slots.release(.warm("first"))
        try await task.value

        #expect(try #require(log.first("release first")) < #require(log.first("observer booting")))
        #expect(try #require(log.first("observer booting")) < #require(log.first("tart clone")))
        #expect(observer.all == [.booting, .finished(jobSeen: false, exitCode: nil)])
    }

    @Test func withoutAnObserverRunShGetsNoLineCallback() async throws {
        let host = FakeVMHost(vmName: "slot")
        let seen = SeenLines()
        host.onStart("--jitconfig", withLines: { _, lines in
            seen.add(lines != nil)
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        })

        try await runner(host: host, observer: nil, stopAfter: 1).run()

        #expect(seen.all == [false])
    }
}
