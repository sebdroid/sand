import Foundation
import Synchronization
import Testing
@testable import sand

/// The pieces the SSH verification tests share: a FakeGuest, a captured log, a per-VM file store in a temporary
/// folder, and warm and on-demand runners built over them.
struct VerifyHarness {
    let guest: FakeGuest
    let log: CapturedLog
    let store: SSHFileStore?
    let cache: URL

    init(vm: String = "verify-vm", withStore: Bool = true) throws {
        guest = FakeGuest(vm: vm)
        log = try CapturedLog()
        let folder = try TemporaryFolders.make("verify")
        store = withStore ? SSHFileStore(root: folder.appendingPathComponent("state/ssh"), owner: getpid()) : nil
        cache = try verifiedRunnerCache(in: folder)
    }

    var vm: String {
        guest.vm
    }

    var tart: Tart {
        Tart(processRunner: guest, logger: log.logger("tart"))
    }

    func ssh(_ verify: Config.SSH.Verify?, agentTimeout: String? = nil, password: String = "admin") -> Config.SSH {
        Config.SSH(user: "admin", password: password, port: 22, verify: verify, agentTimeout: agentTimeout)
    }

    func vmConfig(ssh: Config.SSH, guest os: GuestOS? = nil, softnet: Bool = false) -> Config.VM {
        Config.VM(
            source: .init(type: .local, image: nil, name: "golden-image"),
            hardware: nil,
            mounts: [],
            runnerCache: .copy, runnerCacheFolder: cache.path,
            run: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: softnet),
            diskSizeGb: nil,
            ssh: ssh,
            guest: os?.rawValue
        )
    }

    // The script's command as the VM runs it, after the prelude that exports SAND_VM_NAME.
    var scriptCommand: String {
        ScriptInput().commandInput(vm: vm, names: []).prelude + "run.sh"
    }

    // A command as ssh hands it to the guest's login shell, and as the fake guest's events show it.
    static func remote(_ command: String) -> String {
        "/bin/bash -lc '\(escaped(command))'"
    }

    static func escaped(_ command: String) -> String {
        command.replacingOccurrences(of: "'", with: "'\"'\"'")
    }

    func scriptConfig(vm: Config.VM, healthCheck: Config.HealthCheck? = nil, stopAfter: Int? = 1) -> Config.RunnerConfig {
        Config.RunnerConfig(
            name: self.vm,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "run.sh"), github: nil),
            preRun: "echo pre",
            postRun: "echo post",
            stopAfter: stopAfter,
            healthCheck: healthCheck
        )
    }

    func githubConfig(vm: Config.VM) -> Config.RunnerConfig {
        let github = GitHubProvisionerConfig(appId: 1, organization: "ios", repository: nil, privateKeyPath: "/dev/null", runnerName: self.vm, extraLabels: nil)
        return Config.RunnerConfig(
            name: self.vm,
            vm: vm,
            provisioner: .init(type: .github, script: nil, github: github),
            preRun: "echo pre",
            postRun: nil,
            stopAfter: nil,
            healthCheck: Config.HealthCheck(command: "echo healthy", interval: 0.01, delay: 0)
        )
    }

    func destroyer() -> VMDestroyer {
        VMDestroyer(tart: tart, logger: log.logger("shutdown"), sshFiles: store)
    }

    func runner(_ config: Config.RunnerConfig, restartBackoff: RestartBackoffPolicy = RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.001, multiplier: 1)) -> Runner {
        let ending = firstFailureParking(vm, stopAfter: config.stopAfter)
        return Runner(
            tart: tart,
            github: nil,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: destroyer(), logger: log.logger("shutdown")),
            control: RunnerControl(),
            vmName: vm,
            logLabel: vm,
            logLevel: .debug,
            logSink: log.sink,
            sshRetryDelays: [0.001, 0.001],
            sshWaitInterval: 0.001,
            restartBackoff: restartBackoff,
            sshFiles: store,
            budget: config.stopAfter.map { RunBudget(limit: $0) },
            parking: ending.parking,
            parkEndsRun: ending.parkEndsRun
        )
    }

    func lifecycle(_ config: Config.RunnerConfig) -> VMLifecycle {
        VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: nil,
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            guestDetector: GuestOSDetector(tartHome: TemporaryFolders.path("tart")),
            coordinator: VMShutdownCoordinator(destroyer: destroyer(), logger: log.logger("shutdown")),
            control: RunnerControl(),
            toolCache: ToolCacheDisk(detector: GuestOSDetector(tartHome: TemporaryFolders.path("tart"))),
            sshRetryDelays: [0.001, 0.001],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 5,
            logger: log.logger("host"),
            vmLogger: log.logger("vm"),
            sshFiles: store
        )
    }

    func onDemandRunner(_ config: Config.RunnerConfig, events: RecordedEvents) -> OnDemandRunner {
        let job = QueuedJob(
            id: 7001, runId: 501, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci",
            labels: ["self-hosted", vm], runnerGroupId: nil, runnerGroupName: nil, createdAt: Date(), htmlUrl: nil
        )
        return OnDemandRunner(
            vm: vm,
            job: job,
            demand: FakeDemandSource(),
            lifecycle: lifecycle(config),
            provisioner: GitHubProvisioner(),
            registrations: FakeRegistrations(log: EventLog()),
            registration: OnDemandRegistration(apiURL: "https://api.github.com", app: .appId(1), scope: .organization("ios"), runnerGroup: nil, nameBase: vm, extraLabels: []),
            events: events
        )
    }

    /// The SSH arguments of a call without its last four (port flag, port, destination and command or paths).
    static func optionsOf(_ call: FakeGuest.Call) -> [String] {
        Array(call.arguments.dropLast(4))
    }
}

/// The events of one on-demand runner: it takes every step it is offered and records how it ends.
final class RecordedEvents: OnDemandRunnerEvents, @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [String] = []
    private var ends: [Int32?] = []

    var failed: [String] {
        lock.withLock { failures }
    }

    var sessionEnds: [Int32?] {
        lock.withLock { ends }
    }

    func rechecked(_ answer: JobRecheck) async -> Bool { true }
    func booting() async {}
    func failed(stage: String, error: String) async {
        lock.withLock { failures.append("\(stage): \(error)") }
    }
    func refused(_ refusal: TartSizeRefusal) async {}
    func pullRefused(_ refusal: PullRefused) async {}
    func healthCheckFailed(_ message: String) async {}
    func registering(name: String) async -> Bool { true }
    func registered(_ answer: RegistrationAnswer) async -> RegistrationNext {
        if case .registered(let runner) = answer {
            return .run(runner)
        }
        return .end
    }
    func marker(_ marker: RunnerMarker) async {}
    func sessionEnded(exitCode: Int32?) async {
        lock.withLock { ends.append(exitCode) }
    }
}
