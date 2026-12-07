import Foundation
import Synchronization
import Testing
@testable import sand

private let toolCacheSummary = "SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 failed=0\n"

/// FakeGuest with a Tart home on disk: `tart clone` makes `<tartHome>/vms/<name>` and `tart delete` removes it with
/// everything in it, as Tart does, so a tool cache clone goes with its VM. It keeps one short label per step of the
/// boot in order, and the tool cache step's ssh call, which it answers with a summary once the guest let it in.
/// It also labels run.sh's start ("run.sh"), the stop's tell ("tell"), which the guest's sshd lets in or refuses as
/// any other SSH call, and `tart stop`, which it records with whether the VM's SSH folder was still there.
/// With `refuseDisk`, a `tart run` with a `--disk` ends at once and `tart ip` waits until it is cancelled, as Tart
/// does when it refuses an attached disk. `onStep` runs, and is waited for, as the refused tart run is seen to end
/// ("refused run"), at the address lookup of a tart run that was not refused ("tart ip") and at the guest's host key
/// step ("host key").
private final class GuestWithTartHome: ProcessRunning, @unchecked Sendable {
    let guest: FakeGuest
    let tartHome: URL
    let sshFolder: URL?
    private let lock = NSLock()
    private var labels: [String] = []
    private var stepCalls: [FakeGuest.Call] = []
    private var tells: [FakeGuest.Call] = []
    private var stopCalls: [(arguments: [String], sshFolderThere: Bool)] = []
    private var tellHook: (@Sendable () -> Void)?
    private var runs: [[String]] = []
    private var probeRefused = false
    private var diskRefused = false
    private var lastRunRefused = false
    private var stepHook: (@Sendable (String) async -> Void)?

    init(guest: FakeGuest, tartHome: URL, sshFolder: URL? = nil) {
        self.guest = guest
        self.tartHome = tartHome
        self.sshFolder = sshFolder
    }

    var tellCalls: [FakeGuest.Call] {
        lock.withLock { tells }
    }

    var stops: [(arguments: [String], sshFolderThere: Bool)] {
        lock.withLock { stopCalls }
    }

    /// Runs once the guest's sshd let a tell in.
    func onTell(_ hook: @escaping @Sendable () -> Void) {
        lock.withLock { tellHook = hook }
    }

    var steps: [String] {
        lock.withLock { labels }
    }

    var toolCacheCalls: [FakeGuest.Call] {
        lock.withLock { stepCalls }
    }

    var tartRunArguments: [[String]] {
        lock.withLock { runs }
    }

    /// From now on every SSH probe fails as a guest whose sshd is not up yet does.
    func refuseProbes() {
        lock.withLock { probeRefused = true }
    }

    func refuseDisk() {
        lock.withLock { diskRefused = true }
    }

    func onStep(_ hook: @escaping @Sendable (String) async -> Void) {
        lock.withLock { stepHook = hook }
    }

    private func step(_ label: String) async {
        let hook = lock.withLock { stepHook }
        await hook?(label)
    }

    func index(_ label: String) -> Int? {
        steps.firstIndex(of: label)
    }

    private func vmDirectory(_ name: String) -> URL {
        tartHome.appendingPathComponent("vms").appendingPathComponent(name)
    }

    private func record(_ label: String) {
        lock.withLock { labels.append(label) }
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: nil, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, wait: Bool) async throws -> ProcessResult? {
        try await run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, standardInput: nil, wait: wait)
    }

    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        let forward = { [guest] in
            try await guest.run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, standardInput: standardInput, wait: wait)
        }
        if executable == "tart" {
            switch arguments.first {
            case "ip" where lock.withLock({ lastRunRefused }):
                while true {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            case "ip":
                await step("tart ip")
            case "exec" where arguments.contains(GuestScripts.hostKey):
                record("host key")
                await step("host key")
            case "exec" where arguments.contains(GuestScripts.loginKey):
                record("login key")
            case "stop":
                let there = sshFolder.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                lock.withLock {
                    labels.append("tart stop")
                    stopCalls.append((arguments, there))
                }
            case "clone":
                let result = try await forward()
                if let name = arguments.dropFirst(2).first {
                    try FileManager.default.createDirectory(at: vmDirectory(name), withIntermediateDirectories: true)
                }
                return result
            case "delete":
                record("tart delete")
                let result = try await forward()
                if let name = arguments.dropFirst().first {
                    try? FileManager.default.removeItem(at: vmDirectory(name))
                }
                return result
            default:
                break
            }
            return try await forward()
        }
        let remote = arguments.last ?? ""
        if remote.contains("SAND_TC_ROOT") {
            record("tool cache")
            lock.withLock { stepCalls.append(FakeGuest.Call(executable: executable, arguments: arguments, environment: environment, standardInput: standardInput)) }
            _ = try await forward()
            return succeeded(toolCacheSummary)
        }
        if remote.contains(RunnerControl.tellCommand) {
            record("tell")
            lock.withLock { tells.append(FakeGuest.Call(executable: executable, arguments: arguments, environment: environment, standardInput: standardInput)) }
            let result = try await forward()
            lock.withLock { tellHook }?()
            return result
        }
        if remote == "/bin/bash -lc 'true'" {
            record("ssh probe")
            if lock.withLock({ probeRefused }) {
                throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "ssh: connect to host 10.0.0.2 port 22: Connection refused\r\n", command: [executable])
            }
        } else if remote.contains("echo pre") {
            record("preRun")
        }
        return try await forward()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        if executable == "tart" {
            record("tart run")
            let refused = lock.withLock { () -> Bool in
                runs.append(arguments)
                lastRunRefused = diskRefused && arguments.contains("--disk")
                return lastRunRefused
            }
            if refused {
                return ProcessHandle(
                    waitAsync: { [self] in
                        await step("refused run")
                        throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "Error: Operation not supported", command: ["tart"] + arguments)
                    },
                    terminate: {}
                )
            }
        } else if arguments.last?.contains("run.sh") == true {
            record("run.sh")
        }
        return try guest.start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines)
    }
}

/// A VerifyHarness guest with a pinned-identity store, a Tart home and a tool cache image, and the warm runner,
/// lifecycle and on-demand runner built over them.
private struct JoinedHarness {
    let harness: VerifyHarness
    let host: GuestWithTartHome
    let image: String

    init(vm: String = "verify-vm") throws {
        harness = try VerifyHarness(vm: vm)
        host = GuestWithTartHome(guest: harness.guest, tartHome: try TemporaryFolders.make("tart"), sshFolder: harness.store?.directory(vm: vm))
        image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try Data(count: 2_048).writeUnsynced(to: URL(fileURLWithPath: image))
    }

    var vm: String {
        harness.vm
    }

    var guest: FakeGuest {
        harness.guest
    }

    var store: SSHFileStore {
        harness.store!
    }

    var detector: GuestOSDetector {
        GuestOSDetector(tartHome: host.tartHome)
    }

    var clonePath: String {
        ToolCacheDisk(detector: detector).clonePath(vm: vm, name: "tools", image: image)
    }

    var tart: Tart {
        Tart(processRunner: host, logger: harness.log.logger("tart"))
    }

    func vmConfig(_ verify: Config.SSH.Verify, agentTimeout: String? = nil) -> Config.VM {
        Config.VM(
            source: .init(type: .local, image: nil, name: "golden-image"),
            hardware: nil,
            mounts: [],
            runnerCache: .copy, runnerCacheFolder: harness.cache.path,
            run: Config.RunOptions(noGraphics: true, noClipboard: false, nested: false, softnet: false),
            diskSizeGb: nil,
            ssh: harness.ssh(verify, agentTimeout: agentTimeout),
            guest: GuestOS.macos.rawValue,
            toolCache: .handMade(image)
        )
    }

    private func coordinator() -> VMShutdownCoordinator {
        VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: harness.log.logger("shutdown"), sshFiles: store), logger: harness.log.logger("shutdown"))
    }

    /// The control and coordinator a stop of sand run uses for one warm loop, as RunSetup builds them.
    func warmSlot() -> WarmSlot {
        WarmSlot(control: RunnerControl(vm: vm, logger: harness.log.logger("host")), coordinator: coordinator())
    }

    func runner(_ config: Config.RunnerConfig, drain: WarmDrainHandle? = nil, github: GitHubService? = nil, slot: WarmSlot? = nil) -> Runner {
        let ending = firstFailureParking(vm, stopAfter: config.stopAfter)
        return Runner(
            tart: tart,
            github: github,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: slot?.coordinator ?? coordinator(),
            control: slot?.control ?? RunnerControl(),
            vmName: vm,
            logLabel: vm,
            logLevel: .debug,
            logSink: harness.log.sink,
            sshRetryDelays: [0.001, 0.001],
            sshWaitInterval: 0.001,
            guestDetector: detector,
            drain: drain,
            restartBackoff: RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.001, multiplier: 1),
            sshFiles: store,
            budget: config.stopAfter.map { RunBudget(limit: $0) },
            parking: ending.parking,
            parkEndsRun: ending.parkEndsRun
        )
    }

    func lifecycle(_ config: Config.RunnerConfig, runningVMs: RunningVMs = RunningVMs(), control: RunnerControl = RunnerControl()) -> VMLifecycle {
        VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: nil,
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            guestDetector: detector,
            coordinator: coordinator(),
            control: control,
            toolCache: ToolCacheDisk(detector: detector),
            sshRetryDelays: [0.001, 0.001],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 5,
            logger: harness.log.logger("host"),
            vmLogger: harness.log.logger("vm"),
            sshFiles: store,
            runningVMs: runningVMs
        )
    }

    func onDemandRunner(_ config: Config.RunnerConfig, events: RecordedEvents, control: RunnerControl = RunnerControl()) -> OnDemandRunner {
        let job = QueuedJob(
            id: 7001, runId: 501, runAttempt: 1, repository: "ios/app", name: "build", workflowName: "ci",
            labels: ["self-hosted", vm], runnerGroupId: nil, runnerGroupName: nil, createdAt: Date(), htmlUrl: nil
        )
        return OnDemandRunner(
            vm: vm,
            job: job,
            demand: FakeDemandSource(),
            lifecycle: lifecycle(config, control: control),
            provisioner: GitHubProvisioner(),
            registrations: FakeRegistrations(log: EventLog()),
            registration: OnDemandRegistration(apiURL: "https://api.github.com", app: .appId(1), scope: .organization("ios"), runnerGroup: nil, nameBase: vm, extraLabels: []),
            events: events
        )
    }

    /// The teardown the on-demand scheduler gives a VM whose runner ended, with the same SSH file store.
    func onDemandTeardown() -> VMTeardown {
        VMTeardown(tart: tart, logger: harness.log.logger("teardown"), sshFiles: store)
    }

    func pinnedOptions() -> [String] {
        SSHClient.pinnedOptions(SSHIdentity(vm: vm, files: VMSSHFiles(directory: store.directory(vm: vm))))
    }

    func expectThePinnedStep(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let call = try #require(host.toolCacheCalls.first, sourceLocation: sourceLocation)
        #expect(host.toolCacheCalls.count == 1, sourceLocation: sourceLocation)
        #expect(call.executable == "ssh", sourceLocation: sourceLocation)
        #expect(VerifyHarness.optionsOf(call) == pinnedOptions(), sourceLocation: sourceLocation)
        let options = FakeGuest.options(call.arguments)
        #expect(options["HostKeyAlias"] == "sand-\(vm)", sourceLocation: sourceLocation)
        #expect(options["IdentityFile"] == store.directory(vm: vm).appendingPathComponent("id_ed25519").path, sourceLocation: sourceLocation)
        #expect(options["UserKnownHostsFile"] == store.directory(vm: vm).appendingPathComponent("known_hosts").path, sourceLocation: sourceLocation)
        #expect(options["StrictHostKeyChecking"] == "yes", sourceLocation: sourceLocation)
        #expect(options["PasswordAuthentication"] == "no", sourceLocation: sourceLocation)
        #expect(options["BatchMode"] == "yes", sourceLocation: sourceLocation)
        #expect(call.environment[SSHAskpass.passwordVariable] == nil, sourceLocation: sourceLocation)
        #expect(guest.passwordLoginIsOff, sourceLocation: sourceLocation)
        #expect(harness.log.lines.filter { $0.contains("tool cache is not available") }.isEmpty, sourceLocation: sourceLocation)
    }

    func expectInOrder(_ labels: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        let indices = labels.map { host.index($0) }
        #expect(indices.allSatisfy { $0 != nil }, "missing a step in \(host.steps)", sourceLocation: sourceLocation)
        #expect(indices.compactMap { $0 } == indices.compactMap { $0 }.sorted(), "steps out of order: \(host.steps)", sourceLocation: sourceLocation)
    }
}

/// The boot path where the host key pinning, the tool cache disk and the runner share meet.
@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct JoinedBootTests {
    @Test(arguments: [Config.SSH.Verify.auto, .required])
    func theWarmToolCacheStepUsesThePinnedClientAfterTheKeysAndBeforePreRun(verify: Config.SSH.Verify) async throws {
        let j = try JoinedHarness()
        try await j.runner(j.harness.scriptConfig(vm: j.vmConfig(verify))).run()

        #expect(j.host.tartRunArguments.first?.suffix(2) == ["--disk", "\(j.clonePath):sync=none"])
        try j.expectThePinnedStep()
        j.expectInOrder(["tart run", "host key", "login key", "ssh probe", "tool cache", "preRun"])
        #expect(j.host.steps.last == "tart delete")
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
    }

    @Test(arguments: [Config.SSH.Verify.auto, .required])
    func theOnDemandToolCacheStepUsesThePinnedClientAfterTheKeysAndBeforePreRun(verify: Config.SSH.Verify) async throws {
        let j = try JoinedHarness(vm: "macos-27-od1")
        let events = RecordedEvents()
        await j.onDemandRunner(j.harness.githubConfig(vm: j.vmConfig(verify)), events: events).run()

        #expect(events.failed.isEmpty)
        #expect(events.sessionEnds == [0])
        #expect(j.host.tartRunArguments.first?.suffix(2) == ["--disk", "\(j.clonePath):sync=none"])
        try j.expectThePinnedStep()
        j.expectInOrder(["tart run", "host key", "login key", "ssh probe", "tool cache", "preRun"])
    }

    @Test func withASilentAgentUnderAutoTheStepUsesThePasswordAsBefore() async throws {
        let j = try JoinedHarness()
        j.guest.agent = .silent
        try await j.runner(j.harness.scriptConfig(vm: j.vmConfig(.auto, agentTimeout: "1s"))).run()

        let call = try #require(j.host.toolCacheCalls.first)
        #expect(j.host.toolCacheCalls.count == 1)
        #expect(call.environment[SSHAskpass.passwordVariable] == "admin")
        #expect(FakeGuest.options(call.arguments)["IdentityFile"] == nil)
        #expect(j.host.index("host key") == nil)
        j.expectInOrder(["tart run", "ssh probe", "tool cache", "preRun"])
    }

    @Test func aWarmVMThatRequiredGivesUpOnLosesItsCloneAndNeverRunsTheStep() async throws {
        let j = try JoinedHarness()
        j.guest.loginKeyStep = .authorizedKeysFails
        let failure = await firstFailure(j.runner(j.harness.scriptConfig(vm: j.vmConfig(.required, agentTimeout: "1s"))))

        #expect(failure?.hasPrefix("boot: the VM could not be verified: ") == true)
        #expect(j.host.tartRunArguments.first?.suffix(2) == ["--disk", "\(j.clonePath):sync=none"])
        #expect(j.host.toolCacheCalls.isEmpty)
        #expect(j.guest.sshCalls.isEmpty)
        #expect(j.host.steps.last == "tart delete")
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
        #expect(!FileManager.default.fileExists(atPath: j.store.directory(vm: j.vm).path))
    }

    @Test func anOnDemandVMThatRequiredGivesUpOnLosesItsCloneAndNeverRunsTheStep() async throws {
        let j = try JoinedHarness(vm: "macos-27-od1")
        j.guest.loginKeyStep = .authorizedKeysFails
        let events = RecordedEvents()
        await j.onDemandRunner(j.harness.githubConfig(vm: j.vmConfig(.required, agentTimeout: "1s")), events: events).run()

        #expect(events.failed.count == 1)
        #expect(events.failed.first?.hasPrefix("boot: the VM could not be verified") == true)
        #expect(j.host.tartRunArguments.first?.suffix(2) == ["--disk", "\(j.clonePath):sync=none"])
        #expect(FileManager.default.fileExists(atPath: j.clonePath))
        #expect(await j.onDemandTeardown().destroy(j.vm))
        #expect(j.host.toolCacheCalls.isEmpty)
        #expect(j.guest.sshCalls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
        #expect(!FileManager.default.fileExists(atPath: j.store.directory(vm: j.vm).path))
    }

    @Test func aHostKeyRejectedByTheFirstProbeSkipsTheStep() async throws {
        let j = try JoinedHarness()
        j.guest.presentImpostor(fromConnection: 1)
        let lifecycle = j.lifecycle(j.harness.scriptConfig(vm: j.vmConfig(.auto)))
        let attachments = try await lifecycle.cloneFresh(name: j.vm, deleteLeftover: true)
        #expect(attachments.toolCaches.map(\.path) == [j.clonePath])

        let outcome = try await lifecycle.boot(name: j.vm, attachments: attachments)

        guard case .untrusted(let reason) = outcome else {
            Issue.record("expected an untrusted VM, got \(outcome)")
            return
        }
        #expect(reason == VMLifecycle.hostKeyRejection)
        #expect(j.host.index("ssh probe") != nil)
        #expect(j.host.toolCacheCalls.isEmpty)
        try await j.tart.delete(name: j.vm)
    }

    @Test func anSSHThatNeverAnswersSkipsTheStep() async throws {
        let j = try JoinedHarness()
        j.host.refuseProbes()
        let lifecycle = j.lifecycle(j.harness.scriptConfig(vm: j.vmConfig(.auto)))
        let attachments = try await lifecycle.cloneFresh(name: j.vm, deleteLeftover: true)
        #expect(attachments.toolCaches.map(\.path) == [j.clonePath])

        let outcome = try await lifecycle.boot(name: j.vm, attachments: attachments)

        guard case .sshNotReady = outcome else {
            Issue.record("expected SSH not ready, got \(outcome)")
            return
        }
        #expect(j.host.index("login key") != nil)
        #expect(j.host.index("ssh probe") != nil)
        #expect(j.host.toolCacheCalls.isEmpty)
        try await j.tart.delete(name: j.vm)
    }

    // MARK: a disk Tart refuses

    @Test(arguments: [Config.SSH.Verify.auto, .required])
    func aRefusedDiskStartsTheSameCloneAgainAndTheKeysAreSetUpOnceAfterIt(verify: Config.SSH.Verify) async throws {
        let j = try JoinedHarness()
        j.host.refuseDisk()
        try await j.runner(j.harness.scriptConfig(vm: j.vmConfig(verify))).run()

        let runs = j.host.tartRunArguments
        #expect(runs.count == 2)
        #expect(runs.first?.suffix(2) == ["--disk", "\(j.clonePath):sync=none"])
        #expect(runs.last == runs.first.map { Array($0.dropLast(2)) })
        #expect(j.guest.events.filter { $0 == "tart clone" }.count == 1)
        let secondRun = try #require(j.host.steps.lastIndex(of: "tart run"))
        #expect(j.host.steps.filter { $0 == "host key" }.count == 1)
        #expect(j.host.steps.filter { $0 == "login key" }.count == 1)
        #expect(secondRun < (j.host.index("host key") ?? -1))
        j.expectInOrder(["host key", "login key", "ssh probe", "preRun"])
        #expect(j.host.toolCacheCalls.isEmpty)
        #expect(!j.guest.sshCalls.isEmpty)
        #expect(j.guest.sshCalls.allSatisfy { VerifyHarness.optionsOf($0) == j.pinnedOptions() })
        #expect(j.guest.passwordLoginIsOff)
        #expect(j.host.steps.last == "tart delete")
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
    }

    @Test(arguments: [false, true])
    func underRequiredAVMStartedAgainWithoutItsDiskThatCannotBeVerifiedIsGivenUp(impostor: Bool) async throws {
        let j = try JoinedHarness()
        j.host.refuseDisk()
        if impostor {
            j.guest.presentImpostor(fromConnection: 1)
        } else {
            j.guest.loginKeyStep = .authorizedKeysFails
        }
        let failure = await firstFailure(j.runner(j.harness.scriptConfig(vm: j.vmConfig(.required, agentTimeout: "1s"))))

        #expect(failure?.hasPrefix("boot: the VM could not be verified: ") == true)
        let runs = j.host.tartRunArguments
        #expect(runs.count == 2)
        #expect(runs.last == runs.first.map { Array($0.dropLast(2)) })
        #expect(j.guest.events.filter { $0 == "tart clone" }.count == 1)
        #expect(j.host.index("preRun") == nil)
        #expect(j.host.toolCacheCalls.isEmpty)
        #expect(j.host.steps.last == "tart delete")
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
        #expect(!FileManager.default.fileExists(atPath: j.store.directory(vm: j.vm).path))
    }

    // A drain never cuts a boot short, the start again without the disk included: the boot ends, and the drain's
    // check after it stops the VM before preRun.
    @Test(arguments: ["refused run", "tart ip", "host key"])
    func aDrainDuringABootThatStartsAgainLetsItEndWithoutTheDiskAndStopsBeforePreRun(at moment: String) async throws {
        let j = try JoinedHarness()
        j.host.refuseDisk()
        let handle = WarmDrainHandle(label: j.vm, control: RunnerControl(), registrations: nil, registrationScope: nil, logger: j.harness.log.logger("drain"))
        j.host.onStep { label in
            if label == moment {
                await handle.drain(purpose: .stop)
            }
        }
        let task = Task { try await j.runner(j.harness.scriptConfig(vm: j.vmConfig(.auto)), drain: handle).run() }
        try await waitUntil("the drained loop to park") { await handle.phase == .parked }
        task.cancel()
        _ = await task.result

        let runs = j.host.tartRunArguments
        #expect(runs.count == 2)
        #expect(runs.last == runs.first.map { Array($0.dropLast(2)) })
        #expect(j.host.steps.filter { $0 == "host key" }.count == 1)
        #expect(j.host.index("preRun") == nil)
        #expect(j.host.toolCacheCalls.isEmpty)
        #expect(j.host.steps.last == "tart delete")
        #expect(j.harness.log.lines.contains { $0.contains("drain to stop: not running preRun") })
        #expect(!FileManager.default.fileExists(atPath: j.clonePath))
        #expect(!FileManager.default.fileExists(atPath: j.store.directory(vm: j.vm).path))
    }

    // The line sand logs when SIGQUIT ends it names the VMs whose tart run has not exited, and a refused start's tart
    // run has, though nothing logs its exit.
    @Test func aRefusedStartIsNotNamedAsRunningOnceTheVMThatStartedAgainStops() async throws {
        let j = try JoinedHarness()
        j.host.refuseDisk()
        let running = RunningVMs()
        let lifecycle = j.lifecycle(j.harness.scriptConfig(vm: j.vmConfig(.auto)), runningVMs: running)
        let attachments = try await lifecycle.cloneFresh(name: j.vm, deleteLeftover: false)
        #expect(!attachments.toolCaches.isEmpty)
        guard case .ready = try await lifecycle.boot(name: j.vm, attachments: attachments) else {
            Issue.record("the boot did not end ready: \(j.host.steps)")
            return
        }
        #expect(j.host.tartRunArguments.count == 2)
        #expect(running.names == [j.vm])

        try await j.tart.stop(name: j.vm)
        try await waitUntil("no tart run to be counted") { running.names.isEmpty }
    }

    // Every wait on the refused tart run cancels the task that waits, so the boot itself is cancelled only as it reads
    // the refused run's output, after it saw no cancellation the first time.
    @Test func aStopWhileTheRefusedRunsOutputIsReadDoesNotStartAgain() async throws {
        let j = try JoinedHarness()
        j.host.refuseDisk()
        j.host.onStep { label in
            if label == "refused run" {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let lifecycle = j.lifecycle(j.harness.scriptConfig(vm: j.vmConfig(.auto)))
        let attachments = try await lifecycle.cloneFresh(name: j.vm, deleteLeftover: false)
        let outcome = try await Task { try await lifecycle.boot(name: j.vm, attachments: attachments) }.value

        guard case .ipNotReady = outcome else {
            Issue.record("the boot did not end without an address: \(outcome)")
            return
        }
        #expect(j.host.tartRunArguments.count == 1)
        #expect(j.harness.log.lines.filter { $0.contains("tart run for \(j.vm) exited: ") }.count == 1)
        #expect(!j.harness.log.lines.contains { $0.contains("again without it") })
    }

    // MARK: a stop now of a pinned VM whose runner holds a job

    private static let jobEnded = "2026-01-01 10:00:00Z: Job build completed with result: Canceled"

    /// run.sh of a runner that holds a job: once the guest's sshd let the tell in, it reports the job and exits 0. Its
    /// log says when it started and can take lines.
    private func busyListener(_ j: JoinedHarness, log: EventLog) -> FakeListener {
        let listener = FakeListener(log: log)
        j.guest.onStart(GitHubProvisioner.jitConfigVariable) { listener.handle($0) }
        j.host.onTell {
            listener.print(Self.jobEnded)
            listener.end(exitCode: 0)
        }
        return listener
    }

    private func holdAJob(_ listener: FakeListener, log: EventLog, control: RunnerControl) async throws {
        try await waitUntil("run.sh") { log.count("run.sh started") == 1 }
        listener.print("2026-01-01 09:59:00Z: Running job: build")
        try await waitUntil("the job") { await control.sessionHoldsJob }
    }

    // The guest's sshd lets the tell in only with the pinned host key and the VM's login key still on disk, and the
    // VM's SSH folder goes with the VM, after the runner reported its job and within the stop's shortened timeout.
    private func expectThePinnedTell(_ j: JoinedHarness, reportLimit: Duration, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let tell = try #require(j.host.tellCalls.first, sourceLocation: sourceLocation)
        #expect(j.host.tellCalls.count == 1, sourceLocation: sourceLocation)
        #expect(tell.executable == "ssh", sourceLocation: sourceLocation)
        #expect(VerifyHarness.optionsOf(tell) == j.pinnedOptions(), sourceLocation: sourceLocation)
        #expect(tell.environment[SSHAskpass.passwordVariable] == nil, sourceLocation: sourceLocation)
        #expect(j.guest.passwordLoginIsOff, sourceLocation: sourceLocation)
        #expect(j.host.steps.filter { $0 == "run.sh" }.count == 1, sourceLocation: sourceLocation)
        #expect(j.harness.log.lines.contains { $0.contains("the runner on \(j.vm) finished cancelling its job") }, sourceLocation: sourceLocation)
        j.expectInOrder(["preRun", "run.sh", "tell"], sourceLocation: sourceLocation)
        let steps = j.host.steps
        let told = try #require(steps.firstIndex(of: "tell"), sourceLocation: sourceLocation)
        #expect(!steps[..<told].contains("tart stop"), "\(steps)", sourceLocation: sourceLocation)
        #expect(steps[told...].filter { $0.hasPrefix("tart ") }.prefix(2) == ["tart stop", "tart delete"], "\(steps)", sourceLocation: sourceLocation)
        let stop = try #require(j.host.stops.first, sourceLocation: sourceLocation)
        #expect(stop.sshFolderThere, sourceLocation: sourceLocation)
        let timeout = stop.arguments.firstIndex(of: "--timeout").flatMap { Int(stop.arguments[$0 + 1]) }
        let window = Int((reportLimit + RunnerControl.vmStopWindow).components.seconds)
        #expect(timeout.map { (VMDestroyer.shortestStopLimit...window).contains($0) } == true, "\(stop.arguments)", sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: j.store.directory(vm: j.vm).path), sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: j.clonePath), sourceLocation: sourceLocation)
    }

    private func githubService() -> GitHubService {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/ios/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/ios/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.answer("POST", "/orgs/ios/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        return GitHubService(auth: MockAuth(), session: session, organization: "ios", repository: nil, host: .dotCom)
    }

    // With the disk refused, the VM starts twice and its run.sh session, started over the client of the start that got
    // an address, is handed to the slot's control once.
    @Test(arguments: [false, true])
    func aStopNowOfAPinnedWarmVMTellsItsRunnerOverThePinnedClientBeforeTheFilesGo(refusedDisk: Bool) async throws {
        let j = try JoinedHarness()
        if refusedDisk {
            j.host.refuseDisk()
        }
        let log = EventLog()
        let listener = busyListener(j, log: log)
        let slot = j.warmSlot()
        let config = Config.RunnerConfig(
            name: j.vm,
            vm: j.vmConfig(.required),
            provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "ios", repository: nil, privateKeyPath: "/dev/null", runnerName: j.vm, extraLabels: nil)),
            preRun: "echo pre",
            postRun: nil,
            stopAfter: nil,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        let runner = j.runner(config, github: githubService(), slot: slot)
        let work = Task<Void, Error> { try await runner.run() }
        try await holdAJob(listener, log: log, control: slot.control)

        let cutOff = await Run.stopRunners(work, slots: [slot], reportLimit: .seconds(5), logger: j.harness.log.logger("sand.shutdown"))

        #expect(cutOff)
        #expect(j.host.tartRunArguments.count == (refusedDisk ? 2 : 1))
        #expect(j.host.toolCacheCalls.count == (refusedDisk ? 0 : 1))
        try expectThePinnedTell(j, reportLimit: .seconds(5))
    }

    // What the scheduler's shutdown does with one on-demand runner: hold and tell it, then tear its VM down with the
    // stop timeout the deadline leaves.
    @Test func aStopNowOfAPinnedOnDemandVMTellsItsRunnerOverThePinnedClientBeforeTheFilesGo() async throws {
        let j = try JoinedHarness(vm: "macos-27-od1")
        let log = EventLog()
        let listener = busyListener(j, log: log)
        let control = RunnerControl(vm: j.vm, logger: j.harness.log.logger("host"))
        let events = RecordedEvents()
        let runner = j.onDemandRunner(j.harness.githubConfig(vm: j.vmConfig(.required)), events: events, control: control)
        let run = Task { await runner.run() }
        try await holdAJob(listener, log: log, control: control)
        let deadline = ContinuousClock.now + .seconds(5)

        #expect(await control.holdForStop())
        #expect(await control.endJob(by: deadline) == .reported)
        try await waitUntil("the session to end") { !events.sessionEnds.isEmpty }
        #expect(await j.onDemandTeardown().destroy(j.vm, stopTimeout: VMDestroyer.stopTimeout(by: deadline + RunnerControl.vmStopWindow)))
        await control.terminateProvisioning()
        await run.value

        #expect(events.sessionEnds == [0])
        try expectThePinnedTell(j, reportLimit: .seconds(5))
    }

    // MARK: runner share and tool cache disk in one tart run

    private static let macOS = "Darwin\narm64\n"

    private func shareAndImage() async throws -> (cache: URL, tree: String, data: URL, tartHome: URL, image: String) {
        let cache = try await runnerArchiveCache(in: try TemporaryFolders.make("cache"))
        let tarball = try verifiedTarball(in: cache)
        let tree = cache.appendingPathComponent(RunnerCache.treeName(platform: tarball.platform, version: tarball.version, digest: tarball.digest)).path
        let image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try Data(count: 2_048).writeUnsynced(to: URL(fileURLWithPath: image))
        return (cache, tree, try TemporaryFolders.make("data"), try TemporaryFolders.make("tart"), image)
    }

    @Test func aWarmVMGetsTheShareAfterItsMountsAndTheCloneInOneTartRun() async throws {
        let s = try await shareAndImage()
        let host = FakeVMHost(vmName: "slot", tartHome: s.tartHome)
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }

        try await warmRunner(host: host, cache: s.cache, data: s.data, image: s.image).run()

        let clone = ToolCacheDisk(detector: GuestOSDetector(tartHome: s.tartHome)).clonePath(vm: "slot", name: "tools", image: s.image)
        #expect(host.tartRunArguments == [[
            "run", "slot", "--no-graphics",
            "--dir", "data:\(s.data.path):ro",
            "--dir", "\(s.tree):ro,tag=sand-actions-runner",
            "--disk", "\(clone):sync=none",
        ]])
        #expect(host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
        #expect(host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
    }

    @Test func anOnDemandVMGetsTheShareAfterItsMountsAndTheCloneInOneTartRun() async throws {
        let s = try await shareAndImage()
        let f = try await OnDemandFixture(
            cache: s.cache,
            runnerCache: .linked,
            guest: "macos",
            mounts: [.init(hostPath: s.data.path, name: "data", mode: .ro)],
            uname: Self.macOS,
            tartHome: s.tartHome,
            toolCache: .handMade(s.image)
        )

        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }
        f.listener.end(exitCode: 0)
        await task.value

        let clone = ToolCacheDisk(detector: GuestOSDetector(tartHome: s.tartHome)).clonePath(vm: OnDemandFixture.vm, name: "tools", image: s.image)
        #expect(f.host.tartRunArguments == [[
            "run", OnDemandFixture.vm, "--no-graphics",
            "--dir", "data:\(s.data.path):ro",
            "--dir", "\(s.tree):ro,tag=sand-actions-runner",
            "--disk", "\(clone):sync=none",
        ]])
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
        #expect(f.host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
    }

    @Test func aWarmVMWhoseDiskTartRefusesGetsItsMountsAndTheShareAgainWithoutTheClone() async throws {
        let s = try await shareAndImage()
        let host = FakeVMHost(vmName: "slot", tartHome: s.tartHome)
        host.endTartRun(stderr: "Error: Operation not supported") { $0.contains("--disk") }
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }

        try await warmRunner(host: host, cache: s.cache, data: s.data, image: s.image).run()

        let clone = ToolCacheDisk(detector: GuestOSDetector(tartHome: s.tartHome)).clonePath(vm: "slot", name: "tools", image: s.image)
        let shares = ["run", "slot", "--no-graphics", "--dir", "data:\(s.data.path):ro", "--dir", "\(s.tree):ro,tag=sand-actions-runner"]
        #expect(host.tartRunArguments == [shares + ["--disk", "\(clone):sync=none"], shares])
        #expect(host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.isEmpty)
        #expect(host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
    }

    // MARK: a leftover warm VM

    // The leftover's tool cache clone is in its Tart folder, so it goes with the VM, and clonefile, which never
    // replaces a file, gives the next VM its own. Its SSH folder was swept at start and nothing here needs it.
    @Test func aLeftoverWarmVMGoesWithItsToolCacheCloneAndTheNextVMGetsAFreshOne() async throws {
        let s = try await shareAndImage()
        let log = EventLog()
        let host = FakeVMHost(vmName: "slot", tracksClones: true, tartHome: s.tartHome, log: log)
        host.onExec("uname -s") { _ in succeeded(Self.macOS) }
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        host.place("slot", running: true)
        let clone = ToolCacheDisk(detector: GuestOSDetector(tartHome: s.tartHome)).clonePath(vm: "slot", name: "tools", image: s.image)
        try FileManager.default.createDirectory(at: try #require(host.vmDirectory("slot")), withIntermediateDirectories: true)
        try Data("leftover".utf8).writeUnsynced(to: URL(fileURLWithPath: clone))
        let store = SSHFileStore(root: try TemporaryFolders.make("state").appendingPathComponent("ssh"), owner: getpid())
        let records = WarmRecords.directory(stateDirectory: try TemporaryFolders.make("state"))
        let url = try writeWarmRecord(warmRecord(), in: records)
        let registrations = FakeRegistrations(log: log)
        let tart = Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical))
        let leftovers = WarmLeftovers(
            vm: "slot",
            lock: WarmVMLock(directory: records, vm: "slot"),
            directory: records,
            registrations: WarmRecordRegistrations(own: nil, others: registrations, apps: [AppIdentity(apiURL: "https://api.github.com", app: .appId(1))]),
            tart: tart,
            coordinator: nil,
            slots: nil,
            runningVMs: RunningVMs(),
            logger: Logger(label: "test", minimumLevel: .critical)
        )

        try await warmRunner(host: host, cache: s.cache, data: s.data, image: s.image, leftovers: leftovers, sshFiles: store).run()

        let delete = try #require(log.first("tart delete slot"), "\(log.entries)")
        #expect(try #require(log.first("DELETE 42")) < delete)
        #expect(delete < (try #require(log.first("tart clone"), "\(log.entries)")))
        #expect(host.tartRunArguments.count == 1)
        #expect(host.tartRunArguments.first?.suffix(2) == ["--disk", "\(clone):sync=none"])
        #expect(host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: clone))
    }

    @Test func anOnDemandVMWhoseDiskTartRefusesGetsItsMountsAndTheShareAgainWithoutTheClone() async throws {
        let s = try await shareAndImage()
        let f = try await OnDemandFixture(
            cache: s.cache,
            runnerCache: .linked,
            guest: "macos",
            mounts: [.init(hostPath: s.data.path, name: "data", mode: .ro)],
            uname: Self.macOS,
            tartHome: s.tartHome,
            toolCache: .handMade(s.image)
        )
        f.host.endTartRun(stderr: "Error: Operation not supported") { $0.contains("--disk") }

        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }
        f.listener.end(exitCode: 0)
        await task.value

        let vm = OnDemandFixture.vm
        let clone = ToolCacheDisk(detector: GuestOSDetector(tartHome: s.tartHome)).clonePath(vm: vm, name: "tools", image: s.image)
        let shares = ["run", vm, "--no-graphics", "--dir", "data:\(s.data.path):ro", "--dir", "\(s.tree):ro,tag=sand-actions-runner"]
        #expect(f.host.tartRunArguments == [shares + ["--disk", "\(clone):sync=none"], shares])
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.isEmpty)
        #expect(f.host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
    }

    // MARK: the runner tree and the park count of a boot

    private func trees(_ host: @escaping @Sendable () -> FakeVMHost?) throws -> RunnerTreeFiles {
        RunnerTreeFiles(directory: try TemporaryFolders.make("runner-trees")) {
            guard let host = host() else {
                return nil
            }
            return (try? await Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical)).list()).map { Set($0.map(\.name)) }
        }
    }

    // Tart refusing the disk is no fault of the VM's, so a VM that comes up without the disk counts nothing toward a
    // park, and its runner tree is the one it was cloned with until it goes.
    @Test func anOnDemandVMThatComesUpWithoutTheDiskCountsNothingAndKeepsItsTreeUntilItGoes() async throws {
        let s = try await shareAndImage()
        let host = Mutex<FakeVMHost?>(nil)
        let trees = try trees { host.withLock { $0 } }
        let f = try await OnDemandFixture(cache: s.cache, runnerCache: .linked, guest: "macos", uname: Self.macOS, tartHome: s.tartHome, toolCache: .handMade(s.image), trees: trees)
        host.withLock { $0 = f.host }
        f.host.endTartRun(stderr: "Error: Operation not supported") { $0.contains("--disk") }
        let file = trees.directory.appendingPathComponent("\(OnDemandFixture.vm).json")

        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }

        #expect(f.host.runCount(OnDemandFixture.vm) == 2)
        #expect(f.host.tartRunArguments.allSatisfy { $0.contains("\(s.tree):ro,tag=sand-actions-runner") })
        #expect(try JSONDecoder().decode(RunnerTreeFiles.Record.self, from: Data(contentsOf: file)).tree == (s.tree as NSString).lastPathComponent)
        #expect(!f.reports.all.contains { if case .typeFailed = $0 { true } else { false } })
        f.listener.end(exitCode: 0)
        await task.value
        try await f.waitFor("the tree file to go with the VM") { !FileManager.default.fileExists(atPath: file.path) }
    }

    enum BootFailure: String, CaseIterable, Sendable {
        case endsEarly
        case untrusted
    }

    // A boot that fails before SSH is ready is the VM's own failure: it counts, and the VM's runner tree is neither
    // reserved nor named by a file once the VM is gone. A VM Tart does not report as running ends untrusted, as here.
    @Test(arguments: BootFailure.allCases)
    func aVMWhoseBootFailsCountsAndLeavesNoTreeBehind(failure: BootFailure) async throws {
        let s = try await shareAndImage()
        let host = Mutex<FakeVMHost?>(nil)
        let trees = try trees { host.withLock { $0 } }
        let f = try await OnDemandFixture(cache: s.cache, runnerCache: .linked, guest: "macos", uname: Self.macOS, trees: trees)
        host.withLock { $0 = f.host }
        let expected: String
        switch failure {
        case .endsEarly:
            f.host.endTartRun(stderr: "Error: no network") { _ in true }
            expected = "boot: \(OnDemandRunnerError.ipNotReady)"
        case .untrusted:
            f.host.onExec("-lc 'true'") { _ in
                throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "Host key verification failed.", command: ["ssh"])
            }
            expected = "boot: \(OnDemandRunnerError.untrusted(VMLifecycle.hostKeyRejection))"
        }
        let file = trees.directory.appendingPathComponent("\(OnDemandFixture.vm).json")

        await f.start().value

        #expect(f.reports.all.contains(.typeFailed(expected, counts: .vm)))
        try await f.waitFor("the VM to go") { !f.host.isListed(OnDemandFixture.vm) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(await trees.inUse().isEmpty)
        #expect(f.log.count("run.sh started") == 0)
    }

    private func warmRunner(host: FakeVMHost, cache: URL, data: URL, image: String, leftovers: WarmLeftovers? = nil, sshFiles: SSHFileStore? = nil) -> Runner {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        session.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        let logger = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: logger)
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: Config.VM(
                source: .init(type: .local, image: nil, name: "golden"),
                hardware: nil,
                mounts: [.init(hostPath: data.path, name: "data", mode: .ro)],
                runnerCache: .linked, runnerCacheFolder: cache.path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: "macos",
                toolCache: .handMade(image)
            ),
            provisioner: .init(type: .github, script: nil, github: GitHubProvisionerConfig(appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: "slot", extraLabels: nil)),
            preRun: nil,
            postRun: nil,
            stopAfter: 1,
            healthCheck: Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
        )
        return Runner(
            tart: tart,
            github: GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom),
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: offlineRunnerVersionResolver(),
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .critical,
            logSink: nil,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            guestDetector: GuestOSDetector(tartHome: host.tartHome ?? TemporaryFolders.path("tart")),
            leftovers: leftovers,
            sshFiles: sshFiles,
            budget: config.stopAfter.map { RunBudget(limit: $0) }
        )
    }
}
