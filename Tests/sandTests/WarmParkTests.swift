import Foundation
import Synchronization
import Testing
@testable import sand

/// Sleeps that end only when the test ends them, the oldest first.
private final class ParkSleeps: Sendable {
    private let sleepers = Mutex<[(id: UUID, continuation: CheckedContinuation<Void, Error>)]>([])
    private let started = Mutex(0)

    var entered: Int {
        started.withLock { $0 }
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        started.withLock { $0 += 1 }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.withLock { $0.append((id, continuation)) }
            }
        } onCancel: {
            let sleeper = sleepers.withLock { sleepers in
                sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) }
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    var waiting: Int {
        sleepers.withLock { $0.count }
    }

    func endOldest() {
        sleepers.withLock { $0.isEmpty ? nil : $0.removeFirst() }?.continuation.resume()
    }
}

/// Counts calls, for fakes that answer differently from some call on.
private final class Counter: Sendable {
    private let value = Mutex(0)

    func next() -> Int {
        value.withLock { value in
            value += 1
            return value
        }
    }
}

/// A probe that passes or fails as the test says.
private final class Health: Sendable {
    private let passing = Mutex(true)

    var passes: Bool {
        passing.withLock { $0 }
    }

    func set(_ value: Bool) {
        passing.withLock { $0 = value }
    }
}

/// The phases a warm loop reports, in order.
private final class WarmPhases: RunnerObserver, Sendable {
    private let phases = Mutex<[WarmPhase]>([])

    func count(_ phase: WarmPhase) -> Int {
        phases.withLock { $0.filter { $0 == phase }.count }
    }

    var finishes: [WarmPhase] {
        phases.withLock { $0.filter { if case .finished = $0 { true } else { false } } }
    }

    func finished() -> Int {
        finishes.count
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        phases.withLock { $0.append(phase) }
    }
}

private func exitFailure(_ code: Int32, stderr: String = "") -> ProcessRunnerError {
    .failed(exitCode: code, stdout: "", stderr: stderr, command: ["ssh"])
}

private let limitRefusal = "Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded"

/// What `tart list` shows beside the warm VM: a suspended builder of sand's own when asked, and macOS VMs it did not start.
private func listing(builderSuspended: Bool, othersRunning: Int) -> String {
    let builder = builderSuspended ? [#"{"Name":"\#(ToolCacheBuildSpec.builderPrefix)0a1b2c3d4e5f","Running":false,"State":"suspended"}"#] : []
    let others = (0..<othersRunning).map { #"{"Name":"by-hand-\#($0)","Running":true,"State":"running"}"# }
    return "[" + (builder + others).joined(separator: ",") + "]"
}

private func failing(_ error: ProcessRunnerError) -> ProcessHandle {
    ProcessHandle(waitAsync: { throw error }, terminate: {})
}

/// An agent that serves no job and exits once the health check has passed twice since it started, so its first pass
/// was reported while it ran.
private func exitsAfterTwoPasses(_ host: FakeVMHost, _ error: ProcessRunnerError) -> ProcessHandle {
    let base = host.callCount("probe-health")
    return ProcessHandle(
        waitAsync: {
            while host.callCount("probe-health") < base + 2 {
                try await Task.sleep(for: .milliseconds(2))
            }
            throw error
        },
        terminate: {}
    )
}

/// Warm loops over fakes that report to one park book with a manual clock and timers the test ends.
private final class WarmParkHarness: Sendable {
    enum Kind {
        case script(String)
        case jit
        case token
    }

    static let local = Config.VMSource(type: .local, image: nil, name: "golden")

    let lines: LogLines
    let log = EventLog()
    let manual = ManualDemandClock()
    let timers = ParkSleeps()
    // A script VM's wait to count as working, which ends only when the test ends it.
    let working = ParkSleeps()
    let parks: TypeParks
    let tartHome = TemporaryFolders.path("tart")
    let cache: URL

    init(rules: [ParkUnit: ParkRule]) throws {
        lines = try LogLines()
        cache = try verifiedRunnerCache(in: TemporaryFolders.path("warm-park"))
        parks = TypeParks(
            rules: rules,
            clock: manual.clock,
            sleep: { [timers] in try await timers.sleep($0) },
            file: nil,
            logger: Logger(label: "sand.park", minimumLevel: .debug, sink: lines.sink)
        )
    }

    func host(_ name: String) -> FakeVMHost {
        let host = FakeVMHost(vmName: name, log: log)
        host.onExec("uname -s") { _ in succeeded("Darwin\narm64\n") }
        return host
    }

    func session(jit: Bool = true, token: Bool = true) -> FakeGitHubSession {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"ghs_access"}"#)
        session.answer("GET", "/orgs/org/actions/runner-groups?per_page=100&page=1", status: 200, body: #"{"total_count":1,"runner_groups":[{"id":1,"name":"Default","default":true}]}"#)
        if jit {
            session.answer("POST", "/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":42},"encoded_jit_config":"jit-config-secret"}"#)
        }
        if token {
            session.answer("POST", "/orgs/org/actions/runners/registration-token", status: 201, body: #"{"token":"runner-token"}"#)
        }
        session.answer("GET", "/orgs/org/actions/runners", status: 200, body: #"{"total_count":0,"runners":[]}"#)
        session.answer("DELETE", "/orgs/org/actions/runners/42", status: 204)
        return session
    }

    func runner(
        _ host: FakeVMHost,
        kind: Kind,
        unit: ParkUnit,
        listenUnit: ParkUnit? = nil,
        session: FakeGitHubSession? = nil,
        source: Config.VMSource = local,
        cache: URL? = nil,
        runnerCache: RunnerCacheMode = .copy,
        runnerRelease: GitHubRunnerVersionResolver = offlineRunnerVersionResolver(),
        ramGb: Int? = nil,
        preRun: String? = nil,
        postRun: String? = nil,
        healthCheck: Config.HealthCheck = Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600),
        stopAfter: Int? = nil,
        budget: RunBudget? = nil,
        slots: MacOSSlots? = nil,
        memory: MemoryBudget? = nil,
        observer: RunnerObserver? = nil,
        drain: WarmDrainHandle? = nil,
        restartBackoff: RestartBackoffPolicy = RestartBackoffPolicy(baseDelay: 0.001, maxDelay: 0.001, multiplier: 1),
        book: TypeParks? = nil,
        limitRefusals: MacOSLimitRefusals = MacOSLimitRefusals(),
        parkEndsRun: Bool = false
    ) -> Runner {
        let quiet = Logger(label: "test", minimumLevel: .critical)
        let tart = Tart(processRunner: host, logger: quiet)
        let provisioner: Config.Provisioner
        switch kind {
        case .script(let command):
            provisioner = .init(type: .script, script: .init(run: command), github: nil)
        case .jit:
            provisioner = .init(type: .github, script: nil, github: GitHubProvisionerConfig(
                appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: host.vmName, extraLabels: nil, registration: .jit
            ))
        case .token:
            provisioner = .init(type: .github, script: nil, github: GitHubProvisionerConfig(
                appId: 1, organization: "org", repository: nil, privateKeyPath: "/dev/null", runnerName: host.vmName, extraLabels: nil, registration: .token
            ))
        }
        let github: GitHubService? = provisioner.type == .github
            ? GitHubService(auth: MockAuth(), session: session ?? self.session(), organization: "org", repository: nil, host: .dotCom)
            : nil
        let config = Config.RunnerConfig(
            name: host.vmName,
            vm: Config.VM(
                source: source,
                hardware: ramGb.map { Config.Hardware(ramGb: $0, cpuCores: nil, display: nil, audio: nil) },
                mounts: [],
                runnerCache: runnerCache,
                runnerCacheFolder: (cache ?? self.cache).path,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: "macos"
            ),
            provisioner: provisioner,
            preRun: preRun,
            postRun: postRun,
            stopAfter: stopAfter,
            healthCheck: healthCheck
        )
        return Runner(
            tart: tart,
            github: github,
            provisioner: GitHubProvisioner(),
            runnerVersionResolver: runnerRelease,
            runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
            config: config,
            shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
            control: RunnerControl(),
            vmName: host.vmName,
            logLabel: host.vmName,
            logLevel: .info,
            logSink: lines.sink,
            sshRetryDelays: [0.01],
            sshWaitInterval: 0.001,
            healthCheckProbeTimeout: 5,
            macOSSlots: slots,
            memory: memory,
            guestDetector: GuestOSDetector(tartHome: tartHome),
            observer: observer,
            drain: drain,
            restartBackoff: restartBackoff,
            budget: budget ?? stopAfter.map { RunBudget(limit: $0) },
            parking: WarmParking(parks: book ?? parks, unit: unit, listenUnit: listenUnit),
            limitRefusals: limitRefusals,
            parkEndsRun: parkEndsRun,
            scriptWorkingSleep: { [working] in try await working.sleep($0) }
        )
    }

    func drainHandle(_ label: String, sleep: @escaping WarmDrainHandle.Sleep = { _ in try await Task.sleep(for: .seconds(3_600)) }) -> WarmDrainHandle {
        WarmDrainHandle(
            label: label,
            control: RunnerControl(),
            registrations: nil,
            registrationScope: nil,
            clock: manual.clock,
            sleep: sleep,
            logger: Logger(label: "host.\(label)", minimumLevel: .debug, sink: lines.sink)
        )
    }

    /// Starts the loop; `stop` cancels it and waits for its end, which a park must not hold up.
    func start(_ runner: Runner) -> Task<Void, Error> {
        Task { try await runner.run() }
    }

    func stop(_ task: Task<Void, Error>) async {
        task.cancel()
        _ = await task.result
    }

    func waitForPark(_ unit: ParkUnit, waiters: Int = 1, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil("\(unit.label) to park with \(waiters) loops waiting", sourceLocation: sourceLocation) { [parks] in
            let parked = await parks.park(of: unit) != nil
            let waiting = await parks.waiting(for: unit)
            return parked && waiting == waiters
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct WarmParkTests {
    private static let slot = ParkUnit.script("slot")
    private static let type = ParkUnit.runnerType(named: "t")
    private static let route = ParkUnit.route(typeNamed: "t", server: "work")

    @Test func warmTypeParksAndGivesBackItsMacOSSlot() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.endTartRun(stderr: "no network") { _ in true }
        let slots = MacOSSlots(warmReservations: ["slot"])
        let memory = MemoryBudget(budgetMb: 16_384, warmReservations: [("slot", 4_301)])
        #expect(await slots.freeForOnDemand() == 1)

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, ramGb: 4, slots: slots, memory: memory))
        try await h.waitForPark(Self.slot)

        #expect(await slots.freeForOnDemand() == 2)
        #expect(await memory.view().holders.isEmpty)
        #expect(host.runCount("slot") == 3)
        #expect(h.lines.count("[warning] sand.park script entry slot is parked after 3 failed VMs in a row (last slot, boot: the VM got no IP address); it boots nothing until \(ParkText.reload)") == 1)
        #expect(h.lines.count("[info] host.slot not booting slot: script entry slot is parked") == 1)
        await h.stop(task)
    }

    // Apple's limit refused the boot in a slot that sand's own suspended builder should have left free.
    @Test func warmBootsRefusedAtTheLimitBesideASuspendedBuilderParkNothing() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.answerTart("list") { _ in succeeded(listing(builderSuspended: true, othersRunning: 0)) }
        host.endTartRun(stderr: limitRefusal) { _ in true }
        let refusals = MacOSLimitRefusals()
        let stops = Box(0)
        refusals.onRefusedBesideSuspendedBuilder { stops.update { $0 += 1 } }

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, limitRefusals: refusals))
        try await waitUntil("four refused boots") { host.runCount("slot") >= 4 }
        await h.stop(task)
        #expect(stops.get >= 3)

        #expect(await h.parks.all().isEmpty)
        #expect(await h.parks.failed(Self.slot, vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(Self.slot, vm: "y", error: "e") == nil)
        #expect(h.lines.count("Apple's limit of running macOS VMs refused it although a suspended tool cache build had left a macOS slot free") >= 3)
    }

    @Test(arguments: [(false, 0), (true, 2)])
    func warmBootsRefusedAtTheLimitOtherwiseCount(builderSuspended: Bool, othersRunning: Int) async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.answerTart("list") { _ in succeeded(listing(builderSuspended: builderSuspended, othersRunning: othersRunning)) }
        host.endTartRun(stderr: limitRefusal) { _ in true }
        let refusals = MacOSLimitRefusals()
        let stops = Box(0)
        refusals.onRefusedBesideSuspendedBuilder { stops.update { $0 += 1 } }

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, limitRefusals: refusals))
        try await h.waitForPark(Self.slot)

        #expect(host.runCount("slot") == 3)
        #expect(stops.get == 0)
        #expect(h.lines.count("[warning] sand.park script entry slot is parked after 3 failed VMs in a row (last slot, boot: the VM got no IP address)") == 1)
        await h.stop(task)
    }

    @Test func warmParkEndTakesTheSlotAgain() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: ParkRule(after: 3, duration: .seconds(1_800))])
        let host = h.host("slot")
        let runs = Counter()
        host.endTartRun(stderr: "no network") { _ in runs.next() <= 3 }
        let agent = LongRunningCommand()
        host.onStart("run-agent") { _ in agent.handle() }
        let slots = MacOSSlots(capacity: 1, warmReservations: ["slot"])

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, slots: slots))
        try await h.waitForPark(Self.slot)
        #expect(await slots.takeOnDemand("t-od1"))

        h.timers.endOldest()
        try await waitUntil("the loop to wait for the slot") { h.lines.count("waiting for a macOS slot") == 1 }
        #expect(host.runCount("slot") == 3)
        #expect(await slots.freeForOnDemand() == 0)
        #expect(h.lines.count("[info] sand.park script entry slot: its park of 30m ended; it boots again, and its next failure parks it again (3 failed VMs in a row so far)") == 1)

        await slots.release(.onDemand("t-od1"))
        try await waitUntil("the boot in the slot") { host.callCount("run-agent") == 1 }
        #expect(host.runCount("slot") == 4)
        #expect(await slots.holders() == [.warm("slot")])
        await h.stop(task)
    }

    @Test func warmGitHubFailuresDoNotCount() async throws {
        for kind in [WarmParkHarness.Kind.jit, .token] {
            let h = try WarmParkHarness(rules: [Self.slot: .standard])
            let host = h.host("slot")
            let isJIT = if case .jit = kind { true } else { false }
            let session = h.session(jit: !isJIT, token: isJIT)
            let path = isJIT ? "/orgs/org/actions/runners/generate-jitconfig" : "/orgs/org/actions/runners/registration-token"

            let task = h.start(h.runner(host, kind: kind, unit: Self.slot, session: session))
            try await waitUntil("five refused registrations") { session.requests.filter { $0.url?.path == path }.count >= 5 }
            await h.stop(task)

            #expect(await h.parks.all().isEmpty)
            #expect(await h.parks.failed(Self.slot, vm: "x", error: "e") == nil)
            #expect(await h.parks.failed(Self.slot, vm: "y", error: "e") == nil)
        }
    }

    @Test func warmImagePullFailuresDoNotCount() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.cacheOCI([])
        host.failTart("pull", times: 5)
        let agent = LongRunningCommand()
        host.onStart("run-agent") { _ in agent.handle() }
        let image = Config.VMSource(type: .oci, image: "ghcr.io/acme/agent:latest", name: nil)

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, source: image))
        try await waitUntil("the boot after five failed pulls") { host.callCount("run-agent") == 1 }
        await h.stop(task)

        #expect(host.callCount("tart pull") == 6)
        #expect(await h.parks.all().isEmpty)
        #expect(await h.parks.failed(Self.slot, vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(Self.slot, vm: "y", error: "e") == nil)
    }

    @Test func warmRunnerDownloadFailuresPark() async throws {
        let h = try WarmParkHarness(rules: [Self.type: .standard, Self.route: .standard])
        let host = h.host("t-warm1")
        let empty = try TemporaryFolders.make("empty-cache")

        let task = h.start(h.runner(host, kind: .jit, unit: Self.type, listenUnit: Self.route, cache: empty))
        try await h.waitForPark(Self.type)
        await h.stop(task)

        #expect(await h.parks.park(of: Self.route) == nil)
        #expect(h.lines.count("[warning] sand.park runner type t is parked after 3 failed VMs in a row (last t-warm1, install runner: ") == 1)
    }

    // With runnerCache false the guest downloads the runner: github.com out of its reach is an outage, as a failed pull
    // is, while a file that does not match its digest is the VM's own failure.
    @Test func warmGuestDownloadOutagesDoNotCountButADigestThatDiffersParks() async throws {
        for (code, stderr) in [(Int32(20), "curl: (6) Could not resolve host: github.com"), (21, "digest \(String(repeating: "d", count: 64)), expected x")] {
            let h = try WarmParkHarness(rules: [Self.type: .standard, Self.route: .standard])
            let host = h.host("t-warm1")
            host.onExec("curl -fsSL") { _ in
                throw ProcessRunnerError.failed(exitCode: code, stdout: "", stderr: stderr + "\n", command: ["ssh"])
            }

            let task = h.start(h.runner(host, kind: .jit, unit: Self.type, listenUnit: Self.route, runnerCache: .off, runnerRelease: FixedRunnerRelease.resolver()))
            if code == 20 {
                try await waitUntil("five failed downloads") { host.callCount("curl -fsSL") >= 5 }
                await h.stop(task)
                #expect(await h.parks.all().isEmpty)
                #expect(await h.parks.failed(Self.type, vm: "x", error: "e") == nil)
                #expect(await h.parks.failed(Self.type, vm: "y", error: "e") == nil)
            } else {
                try await h.waitForPark(Self.type)
                await h.stop(task)
                #expect(await h.parks.park(of: Self.route) == nil)
                #expect(h.lines.count("[warning] sand.park runner type t is parked after 3 failed VMs in a row (last t-warm1, install runner: runnerCache false: VM t-warm1 downloaded runner 2.330.0, but its SHA-256 is ") == 1)
            }
        }
    }

    @Test func warmListeningResetsTheCount() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        let preRuns = Counter()
        host.onExec("pre-check") { _ in
            guard preRuns.next() > 2 else {
                throw exitFailure(1, stderr: "not ready")
            }
            return succeeded()
        }
        let sessions = Sessions(log: h.log)
        host.onStart("run.sh", withLines: { _, lines in sessions.handle(lines) })
        let phases = WarmPhases()

        let task = h.start(h.runner(host, kind: .jit, unit: Self.slot, preRun: "pre-check", observer: phases))
        try await waitUntil("run.sh") { sessions.count == 1 }
        sessions.session(1).print("√ Listening for Jobs")
        try await waitUntil("the marker") { phases.count(.listening) == 1 }

        #expect(await h.parks.failed(Self.slot, vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(Self.slot, vm: "y", error: "e") == nil)
        await h.stop(task)
    }

    // Each failure is checked before the next VM can succeed, since that success would clear a count it had raised.
    @Test func warmFailuresAfterListeningDoNotCount() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard, .script("agent"): .standard])
        let host = h.host("slot")
        let health = Health()
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:\(health.passes ? 0 : 1)\n") }
        let sessions = Sessions(log: h.log)
        host.onStart("run.sh", withLines: { _, lines in sessions.handle(lines) })
        let phases = WarmPhases()
        let probing = Config.HealthCheck(command: "probe-health", interval: 0.01, delay: 0)

        let task = h.start(h.runner(host, kind: .jit, unit: Self.slot, healthCheck: probing, observer: phases))
        try await waitUntil("run.sh") { sessions.count == 1 }
        try await waitUntil("a probe that passed") { host.callCount("probe-health") >= 2 }
        sessions.session(1).print("√ Listening for Jobs")
        try await waitUntil("the marker") { phases.count(.listening) == 1 }
        health.set(false)
        try await waitUntil("the end of the VM") { phases.finished() == 1 }

        #expect(h.lines.count("marking healthCheck failed") == 1)
        #expect(await h.parks.failed(Self.slot, vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(Self.slot, vm: "y", error: "e") == nil)
        await h.stop(task)

        let agentHost = h.host("agent")
        let agentRuns = Counter()
        let held = LongRunningCommand()
        agentHost.onStart("run-agent") { _ in agentRuns.next() == 1 ? ProcessHandle(waitAsync: { succeeded() }, terminate: {}) : held.handle() }
        agentHost.onExec("post-fail") { _ in throw exitFailure(1, stderr: "upload failed") }
        let agentPhases = WarmPhases()
        let agent = h.start(h.runner(agentHost, kind: .script("run-agent"), unit: .script("agent"), postRun: "post-fail", observer: agentPhases))
        try await waitUntil("the failed postRun and the next VM's command") { agentPhases.finished() == 1 && agentHost.callCount("run-agent") == 2 }

        #expect(agentHost.callCount("post-fail") == 1)
        #expect(await h.parks.failed(.script("agent"), vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(.script("agent"), vm: "y", error: "e") == nil)
        await h.stop(agent)
    }

    @Test func scriptEntryParksOnItsOwn() async throws {
        let entry = ParkUnit.script("buildkite")
        let agentType = ParkUnit.runnerType(named: "agent")
        let h = try WarmParkHarness(rules: [entry: .standard, agentType: .standard])
        let host = h.host("buildkite-1")
        host.onStart("agent start") { _ in failing(exitFailure(1, stderr: "token rejected")) }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry))
        try await h.waitForPark(entry)
        await h.stop(task)

        #expect(await h.parks.park(of: agentType) == nil)
        #expect(h.lines.count("[warning] sand.park script entry buildkite is parked after 3 failed VMs in a row (last buildkite-1, script: exit 1: token rejected)") == 1)
    }

    private static let buildkite = ParkUnit.script("buildkite")
    private static let probing = Config.HealthCheck(command: "probe-health", interval: 0.01, delay: 0)

    private static func passingProbes(_ host: FakeVMHost) {
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n") }
    }

    @Test func aScriptHealthCheckPassAloneIsNoSuccess() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let host = h.host("buildkite-1")
        Self.passingProbes(host)
        host.onStart("agent start") { [host] _ in exitsAfterTwoPasses(host, exitFailure(1, stderr: "job failed")) }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        try await h.waitForPark(entry)
        await h.stop(task)

        #expect(host.callCount("agent start") == 3)
        #expect(h.lines.count("[warning] sand.park script entry buildkite is parked after 3 failed VMs in a row (last buildkite-1, script: exit 1: job failed)") == 1)
    }

    // Each agent exits 1 once its VM has lifted the park the test raised, so it fails after it counted as working.
    @Test func aScriptVMThatRanLongEnoughWithAPassIsASuccess() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let host = h.host("buildkite-1")
        Self.passingProbes(host)
        let starts = Counter()
        host.onStart("agent start") { [lines = h.lines] _ in
            let lifts = starts.next()
            return ProcessHandle(
                waitAsync: {
                    while lines.count("is no longer parked: buildkite-1 ran its command") < lifts {
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    throw exitFailure(1, stderr: "job failed")
                },
                terminate: {}
            )
        }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        for vm in 1...3 {
            try await waitUntil("agent \(vm) and its wait") { host.callCount("agent start") == vm && h.working.waiting == 1 }
            for other in ["x", "y", "z"] {
                _ = await h.parks.failed(entry, vm: other, error: "refused")
            }
            #expect(await h.parks.park(of: entry) != nil)
            h.working.endOldest()
            try await waitUntil("the lift by agent \(vm)") { await h.parks.park(of: entry) == nil }
        }
        try await waitUntil("the VM after the third") { host.callCount("agent start") == 4 }
        await h.stop(task)

        #expect(h.lines.count("[info] sand.park script entry buildkite is no longer parked: buildkite-1 ran its command for 5m and passed its health check") == 3)
        #expect(await h.parks.failed(entry, vm: "x", error: "e") == nil)
        #expect(await h.parks.failed(entry, vm: "y", error: "e") == nil)
    }

    @Test func aWorkingScriptVMLiftsAParkWhileItRuns() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let host = h.host("buildkite-1")
        Self.passingProbes(host)
        let agent = LongRunningCommand()
        host.onStart("agent start") { _ in agent.handle() }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        try await waitUntil("the agent and its wait") { host.callCount("agent start") == 1 && h.working.waiting == 1 }
        for vm in ["x", "y", "z"] {
            _ = await h.parks.failed(entry, vm: vm, error: "refused")
        }
        #expect(await h.parks.park(of: entry) != nil)
        h.working.endOldest()
        try await waitUntil("the lift") { await h.parks.park(of: entry) == nil }

        #expect(h.lines.count("[info] sand.park script entry buildkite is no longer parked: buildkite-1 ran its command for 5m and passed its health check") == 1)
        #expect(!agent.terminated)
        await h.stop(task)
    }

    // The first probe is held until the park is raised, so its pass comes while the VM is parked.
    @Test func aPassBeforeTheWorkingTimeLiftsNoPark() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let host = h.host("buildkite-1")
        let released = Health()
        released.set(false)
        host.onExec("probe-health") { _ in
            while !released.passes {
                try await Task.sleep(for: .milliseconds(2))
            }
            return succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n")
        }
        let agent = LongRunningCommand()
        host.onStart("agent start") { _ in agent.handle() }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        try await waitUntil("the agent, its wait and a held probe") {
            host.callCount("agent start") == 1 && h.working.waiting == 1 && host.callCount("probe-health") == 1
        }
        for vm in ["x", "y", "z"] {
            _ = await h.parks.failed(entry, vm: vm, error: "refused")
        }
        #expect(await h.parks.park(of: entry) != nil)
        released.set(true)
        let probes = host.callCount("probe-health")
        try await waitUntil("three more passing probes") { host.callCount("probe-health") >= probes + 3 }

        #expect(await h.parks.park(of: entry) != nil)
        #expect(h.lines.count("no longer parked") == 0)
        await h.stop(task)
    }

    @Test func aHealthCheckFailureAfterEarlyPassesCountsForAScript() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let host = h.host("buildkite-1")
        let probes = Counter()
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:\(probes.next() % 3 == 0 ? 1 : 0)\n") }
        host.onStart("agent start") { _ in LongRunningCommand().handle() }

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        try await h.waitForPark(entry)
        await h.stop(task)

        #expect(host.callCount("tart clone") == 3)
        #expect(h.lines.count("[warning] sand.park script entry buildkite is parked after 3 failed VMs in a row (last buildkite-1, health check: exit code 1)") == 1)
    }

    @Test func aStopBeforeTheWorkingTimeCountsNothing() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: ParkRule(after: 2, duration: nil)])
        let host = h.host("buildkite-1")
        Self.passingProbes(host)
        let agent = LongRunningCommand()
        host.onStart("agent start") { _ in agent.handle() }
        #expect(await h.parks.failed(entry, vm: "x", error: "refused") == nil)

        let task = h.start(h.runner(host, kind: .script("agent start"), unit: entry, healthCheck: Self.probing))
        try await waitUntil("the agent and two passing probes") { host.callCount("agent start") == 1 && host.callCount("probe-health") >= 2 }
        await h.stop(task)

        #expect(await h.parks.park(of: entry) == nil)
        #expect(await h.parks.failed(entry, vm: "y", error: "refused") != nil)
    }

    // The loop that parked its unit stops, and the other may have one VM past its park check.
    @Test func twoLoopsOfAQuickFailingScriptStayParked() async throws {
        let entry = Self.buildkite
        let h = try WarmParkHarness(rules: [entry: .standard])
        let hosts = [h.host("buildkite-1"), h.host("buildkite-2")]
        for host in hosts {
            Self.passingProbes(host)
            host.onStart("agent start") { [host] _ in exitsAfterTwoPasses(host, exitFailure(1, stderr: "token rejected")) }
        }

        let tasks = hosts.map { h.start(h.runner($0, kind: .script("agent start"), unit: entry, healthCheck: Self.probing)) }
        try await h.waitForPark(entry, waiters: 2)
        for task in tasks {
            await h.stop(task)
        }

        #expect(h.lines.count("no longer parked") == 0)
        #expect(hosts.map { $0.callCount("agent start") }.reduce(0, +) <= 4)
    }

    @Test func aParkedWarmLoopIsQuietForADrain() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.endTartRun(stderr: "no network") { _ in true }
        let handle = h.drainHandle("slot", sleep: { _ in })
        let drain = Drain(handles: [handle])

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot, drain: handle))
        try await h.waitForPark(Self.slot)
        await drain.begin(.reload)

        #expect(await handle.phase == .idle)
        #expect(await drain.status().quiet)
        await h.stop(task)
    }

    @Test func aLoopThatParksItsUnitSitsOutBeforeItsRestartBackoff() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.endTartRun(stderr: "no network") { _ in true }
        let backoffs = Counter()

        let task = h.start(h.runner(
            host, kind: .script("run-agent"), unit: Self.slot,
            drain: h.drainHandle("slot", sleep: { _ in _ = backoffs.next() }),
            restartBackoff: RestartBackoffPolicy(baseDelay: 1, maxDelay: 1, multiplier: 1)
        ))
        try await h.waitForPark(Self.slot)

        #expect(backoffs.next() == 3)
        await h.stop(task)
    }

    // The loop sits out the park that the third failure starts, so only the first two promise a restart.
    @Test func theFailureThatParksItsUnitPromisesNoRestart() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        host.onStart("run-agent") { _ in failing(exitFailure(1, stderr: "agent crashed")) }

        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: Self.slot))
        try await h.waitForPark(Self.slot)
        await h.stop(task)

        let restarts = h.lines.lines.filter { $0.contains("restart scheduled") }
        #expect(restarts.count == 2, "\(restarts)")
        #expect(restarts.allSatisfy { $0.hasSuffix("[warning] host.slot restart scheduled in 0.001s (provisioner failed)") }, "\(restarts)")
        #expect(h.lines.count("[warning] host.slot provisioner failed, restarting VM") == 2)
        #expect(h.lines.count("[warning] host.slot provisioner failed; its unit is parked, so the VM is not restarted") == 1)
        #expect(host.callCount("run-agent") == 3)
    }

    @Test func warmAndOnDemandShareOneCount() async throws {
        let f = try await SchedulerFixture(parking: true)
        let parks = try #require(f.parks)
        let type = ParkUnit.runnerType(named: "macos-27")
        let h = try WarmParkHarness(rules: [:])
        let host = h.host("macos-27-warm1")
        let preRuns = Counter()
        let held = LongRunningCommand()
        host.onExec("pre-check") { _ in
            guard preRuns.next() > 2 else {
                throw exitFailure(1, stderr: "not ready")
            }
            _ = try await held.handle().waitAsync()
            return succeeded()
        }
        let task = h.start(h.runner(host, kind: .script("run-agent"), unit: type, preRun: "pre-check", book: parks))
        try await waitUntil("two failed warm VMs") { host.callCount("pre-check") >= 3 }
        f.host.failTart("clone", times: 1)
        f.demand.setJobs([f.job(7001)])
        await f.scheduler.step()
        try await f.waitFor("the park") { await parks.park(of: type) != nil }

        #expect(await parks.park(of: type)?.failures == 3)
        #expect(await f.scheduler.typeBackoffs[TypeKey.runnerType(0)]?.failures == 1)
        await h.stop(task)
    }

    @Test func warmTokenRegistrationFailuresDoNotCount() async throws {
        let h = try WarmParkHarness(rules: [Self.type: .standard, Self.route: .standard])
        let host = h.host("t-warm1")
        let configs = Counter()
        let listeners = Counter()
        host.onStart("echo \"Runner configured") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        host.onStart("config.sh") { _ in
            configs.next() <= 5 ? failing(exitFailure(1, stderr: "Http response code: Forbidden")) : ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        host.onStart("run.sh") { _ in
            _ = listeners.next()
            return failing(exitFailure(1, stderr: "session conflict"))
        }

        let task = h.start(h.runner(host, kind: .token, unit: Self.type, listenUnit: Self.route))
        try await h.waitForPark(Self.route)
        await h.stop(task)

        #expect(host.callCount("config.sh") == 8)
        #expect(host.callCount("run.sh") == 3)
        #expect(await h.parks.park(of: Self.type) == nil)
        #expect(h.lines.count("[warning] sand.park runner type t on work is parked after 3 failed VMs in a row (last t-warm1, run.sh: exit 1 before Listening for Jobs)") == 1)
    }

    // A VM that ends on its health check before it listened has no exit code, so the scheduler does not take it for a
    // runner that restarts after a clean exit, even though config.sh exited 0 before run.sh started.
    @Test func aHealthCheckFailureAfterConfigShReportsNoExitCode() async throws {
        let h = try WarmParkHarness(rules: [Self.slot: .standard])
        let host = h.host("slot")
        let health = Health()
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:\(health.passes ? 0 : 1)\n") }
        host.onStart("echo \"Runner configured") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        host.onStart("config.sh") { _ in ProcessHandle(waitAsync: { succeeded() }, terminate: {}) }
        let sessions = Sessions(log: h.log)
        host.onStart("run.sh", withLines: { _, lines in
            health.set(false)
            return sessions.handle(lines)
        })
        let phases = WarmPhases()
        let probing = Config.HealthCheck(command: "probe-health", interval: 0.01, delay: 0)

        let task = h.start(h.runner(host, kind: .token, unit: Self.slot, healthCheck: probing, observer: phases))
        try await waitUntil("the end of the VM") { phases.finished() >= 1 }
        await h.stop(task)

        #expect(host.callCount("config.sh") >= 1)
        #expect(h.lines.count("marking healthCheck failed") >= 1)
        #expect(phases.finishes.first == .finished(jobSeen: false, exitCode: nil))
    }

    @Test func aLoopInItsBackoffBootsNothingOnceParked() async throws {
        let h = try WarmParkHarness(rules: [Self.type: .standard])
        let slots = MacOSSlots(warmReservations: ["t-warm1", "t-warm2"])
        let backoff = ParkSleeps()
        let first = h.host("t-warm1")
        let second = h.host("t-warm2")
        for host in [first, second] {
            host.onExec("pre-check") { _ in throw exitFailure(1, stderr: "not ready") }
        }
        let waiting = h.start(h.runner(
            second, kind: .script("run-agent"), unit: Self.type, preRun: "pre-check", slots: slots,
            drain: h.drainHandle("t-warm2", sleep: { try await backoff.sleep($0) }),
            restartBackoff: RestartBackoffPolicy(baseDelay: 1, maxDelay: 1, multiplier: 1)
        ))
        try await waitUntil("the second loop in its backoff") { backoff.entered == 1 }

        let failing = h.start(h.runner(first, kind: .script("run-agent"), unit: Self.type, preRun: "pre-check", slots: slots))
        try await h.waitForPark(Self.type)
        #expect(first.callCount("tart clone") == 2)

        backoff.endOldest()
        try await h.waitForPark(Self.type, waiters: 2)

        #expect(second.callCount("tart clone") == 1)
        #expect(await slots.freeForOnDemand() == 2)
        #expect(h.lines.count("[info] host.t-warm2 not booting t-warm2: runner type t is parked") == 1)
        await h.stop(failing)
        await h.stop(waiting)
    }
}

// A loop with a stopAfter takes the path of any loop for a failed run: the VM is replaced after the restart backoff,
// the run is not counted, and its failures count toward its unit's park.
@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct BoundedRunFailureTests {
    private static let crashed = exitFailure(1, stderr: "agent crashed")

    private static func exits(_ code: Int32) -> ProcessHandle {
        code == 0 ? ProcessHandle(waitAsync: { succeeded() }, terminate: {}) : failing(crashed)
    }

    private func bounded(
        _ h: WarmParkHarness,
        _ host: FakeVMHost,
        unit: ParkUnit,
        stopAfter: Int,
        budget: RunBudget? = nil,
        parkEndsRun: Bool = true,
        healthCheck: Config.HealthCheck = Config.HealthCheck(command: "probe-health", interval: 30, delay: 3_600)
    ) -> Runner {
        h.runner(host, kind: .script("run-agent"), unit: unit, healthCheck: healthCheck, stopAfter: stopAfter, budget: budget, parkEndsRun: parkEndsRun)
    }

    private func setup(_ runners: [Runner]) -> RunSetup {
        RunSetup(runners: runners, warmSlots: [], scheduler: nil, servesOnDemand: false, keys: GitHubAppKeys())
    }

    @Test(arguments: [ParkUnit.script("pool"), .runnerType(named: "t")])
    func aBoundedLoopWhoseRunsKeepFailingParksAndSandExitsOneNamingThePark(unit: ParkUnit) async throws {
        let h = try WarmParkHarness(rules: [unit: .standard])
        let host = h.host("slot")
        host.onStart("run-agent") { _ in Self.exits(1) }

        await #expect(throws: CommandFailure(
            problems: ["stopAfter: \(unit.label) is parked until a reload, and every other run has ended, so sand exits 1: \(unit.label) is parked after 3 failed VMs in a row (last slot, script: exit 1: agent crashed)"],
            exitCode: EXIT_FAILURE
        )) { try await setup([bounded(h, host, unit: unit, stopAfter: 5)]).run() }
        #expect(host.callCount("tart clone") == 3)
        #expect(h.lines.count("run did not complete (vm=slot): provisioner failed; it does not count toward stopAfter") == 3)
        #expect(h.lines.count("restart scheduled in 0.001s (provisioner failed)") == 2)
        #expect(h.lines.count("restart scheduled") == 2)
    }

    @Test func aBoundedScriptLoopWhoseAgentFailsWhileItsHealthCheckPassesExitsOneNamingThePark() async throws {
        let unit = ParkUnit.script("pool")
        let h = try WarmParkHarness(rules: [unit: .standard])
        let host = h.host("slot")
        host.onExec("probe-health") { _ in succeeded("__SAND_HEALTHCHECK_EXIT_CODE__:0\n") }
        host.onStart("run-agent") { [host] _ in exitsAfterTwoPasses(host, Self.crashed) }
        let probing = Config.HealthCheck(command: "probe-health", interval: 0.01, delay: 0)

        await #expect(throws: CommandFailure(
            problems: ["stopAfter: \(unit.label) is parked until a reload, and every other run has ended, so sand exits 1: \(unit.label) is parked after 3 failed VMs in a row (last slot, script: exit 1: agent crashed)"],
            exitCode: EXIT_FAILURE
        )) { try await setup([bounded(h, host, unit: unit, stopAfter: 5, healthCheck: probing)]).run() }
        #expect(host.callCount("tart clone") == 3)
    }

    @Test(arguments: [ParkUnit.script("pool"), .runnerType(named: "t")])
    func aFailedRunBetweenGoodRunsIsTriedAgainAndTheTotalStaysExact(unit: ParkUnit) async throws {
        let h = try WarmParkHarness(rules: [unit: .standard])
        let host = h.host("slot")
        let runs = Counter()
        host.onStart("run-agent") { _ in Self.exits(runs.next() == 2 ? 1 : 0) }

        try await setup([bounded(h, host, unit: unit, stopAfter: 3)]).run()

        #expect(host.callCount("tart clone") == 4)
        #expect(host.callCount("run-agent") == 4)
        #expect(await h.parks.all().isEmpty)
    }

    @Test func twoLoopsOfOneTypeShareTheCountWhenOneRunFails() async throws {
        let unit = ParkUnit.script("pool")
        let h = try WarmParkHarness(rules: [unit: .standard])
        let budget = RunBudget(limit: 3)
        let first = h.host("pool-1")
        let second = h.host("pool-2")
        let firstRuns = Counter()
        first.onStart("run-agent") { _ in Self.exits(firstRuns.next() == 1 ? 1 : 0) }
        second.onStart("run-agent") { _ in Self.exits(0) }

        try await setup([bounded(h, first, unit: unit, stopAfter: 3, budget: budget), bounded(h, second, unit: unit, stopAfter: 3, budget: budget)]).run()

        #expect(first.callCount("tart clone") + second.callCount("tart clone") == 4)
        #expect(await budget.finished == 3)
        #expect(!(await budget.hasRoom))
    }

    @Test func parkAfterNeverTriesAFailedRunAgainPastThree() async throws {
        let unit = ParkUnit.script("pool")
        let h = try WarmParkHarness(rules: [unit: ParkRule(after: nil, duration: nil)])
        let host = h.host("slot")
        let runs = Counter()
        host.onStart("run-agent") { _ in Self.exits(runs.next() <= 5 ? 1 : 0) }

        try await setup([bounded(h, host, unit: unit, stopAfter: 1)]).run()

        #expect(host.callCount("run-agent") == 6)
        #expect(await h.parks.all().isEmpty)
    }

    @Test func theEndOfAParkForLetsTheRunsGoOn() async throws {
        let unit = ParkUnit.script("pool")
        let h = try WarmParkHarness(rules: [unit: ParkRule(after: 3, duration: .seconds(1_800))])
        let host = h.host("slot")
        let runs = Counter()
        host.onStart("run-agent") { _ in Self.exits(runs.next() <= 3 ? 1 : 0) }

        let task = Task { try await setup([bounded(h, host, unit: unit, stopAfter: 2)]).run() }
        try await h.waitForPark(unit)
        #expect(host.callCount("run-agent") == 3)

        h.timers.endOldest()
        try await task.value

        #expect(host.callCount("run-agent") == 5)
        #expect(await h.parks.all().isEmpty)
    }

    // Two script entries of one runner type: each parks on its own and both draw on the type's count.
    private func heldPool(_ h: WarmParkHarness, budget: RunBudget, parkedRuns: Int) -> (parked: FakeVMHost, holding: FakeVMHost, held: Latch, runners: [Runner]) {
        let parked = h.host("a-1")
        let holding = h.host("b-1")
        let runs = Counter()
        parked.onStart("run-agent") { _ in Self.exits(runs.next() <= parkedRuns ? 1 : 0) }
        let held = Latch()
        let holdingRuns = Counter()
        holding.onStart("run-agent") { _ in
            guard holdingRuns.next() == 1 else {
                return Self.exits(0)
            }
            return ProcessHandle(waitAsync: { await held.wait(); return succeeded() }, terminate: {})
        }
        let runners = [
            bounded(h, parked, unit: .script("a"), stopAfter: 2, budget: budget),
            bounded(h, holding, unit: .script("b"), stopAfter: 2, budget: budget),
        ]
        return (parked, holding, held, runners)
    }

    @Test func aLoopParkedForATimeEndsOnceTheOtherLoopsTakeTheLastRun() async throws {
        let rule = ParkRule(after: 3, duration: .seconds(1_800))
        let h = try WarmParkHarness(rules: [.script("a"): rule, .script("b"): rule])
        let budget = RunBudget(limit: 2)
        let pool = heldPool(h, budget: budget, parkedRuns: .max)
        let exited = Latch()
        let task = Task {
            defer { exited.open() }
            try await setup(pool.runners).run()
        }
        try await h.waitForPark(.script("a"))
        try await waitUntil("the other loop's first run") { pool.holding.callCount("run-agent") == 1 }

        pool.held.open()
        let exitedDuringThePark = try await eventually { exited.isOpen }
        task.cancel()
        let result = await task.result

        #expect(exitedDuringThePark)
        #expect(throws: Never.self) { try result.get() }
        #expect(await h.parks.park(of: .script("a")) != nil)
        #expect(pool.parked.callCount("run-agent") == 3)
        #expect(pool.holding.callCount("run-agent") == 2)
        #expect(await budget.finished == 2)
    }

    @Test func aParkThatEndsBeforeTheRunsAreTakenLetsTheParkedLoopRunAgain() async throws {
        let rule = ParkRule(after: 3, duration: .seconds(1_800))
        let h = try WarmParkHarness(rules: [.script("a"): rule, .script("b"): rule])
        let budget = RunBudget(limit: 2)
        let pool = heldPool(h, budget: budget, parkedRuns: 3)
        let task = Task { try await setup(pool.runners).run() }
        try await h.waitForPark(.script("a"))
        try await waitUntil("the other loop's first run") { pool.holding.callCount("run-agent") == 1 }

        h.timers.endOldest()
        try await waitUntil("the parked loop's next run") { pool.parked.callCount("run-agent") == 4 }
        pool.held.open()
        try await task.value

        #expect(pool.holding.callCount("run-agent") == 1)
        #expect(await budget.finished == 2)
        #expect(await h.parks.all().isEmpty)
    }

    @Test func anImagePullOutageDoesNotCountTowardThePark() async throws {
        let unit = ParkUnit.script("pool")
        let h = try WarmParkHarness(rules: [unit: .standard])
        let host = h.host("slot")
        host.cacheOCI([])
        host.failTart("pull", times: 5)
        host.onStart("run-agent") { _ in Self.exits(0) }
        let image = Config.VMSource(type: .oci, image: "ghcr.io/acme/agent:latest", name: nil)
        let runner = h.runner(host, kind: .script("run-agent"), unit: unit, source: image, stopAfter: 1, budget: RunBudget(limit: 1), parkEndsRun: true)

        try await setup([runner]).run()

        #expect(host.callCount("tart pull") == 6)
        #expect(host.callCount("run-agent") == 1)
    }

    @Test func aParkedBoundedLoopSitsOutWhileALoopWithoutStopAfterKeepsSandRunning() async throws {
        let unit = ParkUnit.script("pool")
        let open = ParkUnit.script("open")
        let h = try WarmParkHarness(rules: [unit: .standard, open: .standard])
        let host = h.host("slot")
        host.onStart("run-agent") { _ in Self.exits(1) }
        let openHost = h.host("open")
        let agent = LongRunningCommand()
        openHost.onStart("serve") { _ in agent.handle() }

        let task = Task { try await setup([
            bounded(h, host, unit: unit, stopAfter: 5, parkEndsRun: false),
            h.runner(openHost, kind: .script("serve"), unit: open),
        ]).run() }
        try await h.waitForPark(unit)
        try await waitUntil("the other loop's agent") { openHost.callCount("serve") == 1 }

        #expect(host.callCount("tart clone") == 3)
        #expect(h.lines.count("not booting slot: script entry pool is parked") == 1)
        task.cancel()
        _ = await task.result
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct BoundedRunEndLineTests {
    @Test func theRunShExitThatUsesUpStopAfterPromisesNoRestart() async throws {
        let f = try WarmLeftoverFixture(stopAfter: 1)
        let task = f.start()
        try await f.waitForSession(1).end(exitCode: 0)

        try await task.value

        #expect(f.lines.count("restart scheduled") == 0)
        #expect(f.lines.count("[warning] host.slot github provisioner completed; runner exited; stopAfter has no run left, so the VM is not restarted") == 1)
        #expect(f.lines.count("restarting VM") == 0)
    }

    @Test func aRunShExitThatParksItsUnitSaysNoRestartBeforeTheStopAfterOne() {
        #expect(Runner.runnerExitedLine(parked: true, lastRun: false) == "github provisioner completed; runner exited; its unit is parked, so the VM is not restarted")
        #expect(Runner.runnerExitedLine(parked: true, lastRun: true) == "github provisioner completed; runner exited; its unit is parked, so the VM is not restarted")
    }

    @Test(arguments: [2, nil] as [Int?])
    func aRunShExitWithRunsLeftKeepsItsRestartLine(stopAfter: Int?) async throws {
        let f = try WarmLeftoverFixture(stopAfter: stopAfter)
        let task = f.start()
        try await f.waitForSession(1).end(exitCode: 0)
        _ = try await f.waitForSession(2)

        #expect(f.lines.count("[warning] host.slot restart scheduled (provisioner exited)") == 1)
        #expect(f.lines.count("restart scheduled") == 1)
        #expect(f.lines.count("[warning] host.slot github provisioner completed; runner exited, restarting VM") == 1)
        task.cancel()
        _ = await task.result
    }
}
