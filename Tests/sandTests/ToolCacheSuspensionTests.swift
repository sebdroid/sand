import CryptoKit
import Foundation
import Testing
@testable import sand

/// The order of a suspend and a resume against a builder that answers on a clock the order's own pauses move.
private struct OrderRig {
    let guest = SuspendGuest()
    let lines: LogLines
    let folder: URL

    init() throws {
        lines = try LogLines()
        folder = try TemporaryFolders.make("suspend")
    }

    var tartHome: URL {
        folder.appendingPathComponent("tart")
    }

    var setup: ToolCacheSuspension.Setup {
        guest.setup(store: folder.appendingPathComponent("suspend.json"), tartHome: tartHome)
    }

    var order: ToolCacheSuspension.Order {
        ToolCacheSuspension.Order(tart: Tart(processRunner: guest, logger: Logger(label: "test", minimumLevel: .critical)), setup: setup, logger: Logger(label: "test", minimumLevel: .debug, sink: lines.sink))
    }

    func builder(_ platform: GuestOS = .macos, softnet: Bool = false, interface: String? = "en1") -> ToolCacheSuspension.Builder {
        ToolCacheSuspension.Builder(
            vm: SuspendGuest.vm, platform: platform, softnet: softnet, ssh: Config.SSH(user: "admin", password: "admin", port: 22, verify: .off), identity: nil,
            address: "10.0.0.9", shareCheck: SuspendGuest.check, sharePath: "/Volumes/My Shared Files", interface: interface
        )
    }

    // A tart run that the order starts as the resume's, through the guest's own process runner.
    func resume(_ builder: ToolCacheSuspension.Builder, pgid: Int32? = 812) async -> Result<ToolCacheSuspension.Resumed, ToolCacheSuspension.ResumeFailure> {
        let guest = guest
        return await order.resume(builder, start: { try guest.start(executable: "tart", arguments: ["run", SuspendGuest.vm, "--suspendable"]) }, pgid: pgid)
    }

    func started() throws -> ProcessHandle {
        try guest.start(executable: "tart", arguments: ["run", SuspendGuest.vm, "--suspendable"])
    }

    /// The calls after the resume's tart run.
    var afterRun: [String] {
        Array(guest.log.drop { $0 != "tart run" }.dropFirst())
    }
}

private func key(_ platform: GuestOS = .macos, _ network: ToolCacheSuspension.Network = .nat, build: String = "25A1") -> ToolCacheSuspension.Key {
    ToolCacheSuspension.Key(hostOSBuild: build, tartVersion: "2.42.0", sandVersion: "test", platform: platform, network: network, daemon: false)
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheSuspensionTests {
    // MARK: The record

    @Test func eachGuestSystemAndNetworkModeHasItsOwnRecordAndAChangedKeyIsProvenAgain() throws {
        let store = ToolCacheSuspension.Store(path: try TemporaryFolders.make("state").appendingPathComponent("suspend.json"))
        let proven = ToolCacheSuspension.Proven(
            cycles: 2, suspendSeconds: [11.8, 12.1], resumeSeconds: [20, 18], answeredSeconds: [16.4, 15], clockSetSeconds: [45.7, 30], addressChanged: true,
            fallbackRenewal: false, shareRemounted: true
        )
        for platform in GuestOS.allCases {
            for network in ToolCacheSuspension.Network.allCases {
                #expect(store.verdict(for: key(platform, network)) == .unknown)
            }
        }
        store.record(.init(key: key(.macos, .nat), proven: proven, unavailable: nil, at: Date()))
        store.markUnavailable(key(.macos, .softnet), reason: "cycle 2: tart run ended without saving: SuspendFailed", now: Date())
        store.record(.init(key: key(.linux, .nat), proven: proven, unavailable: nil, at: Date()))
        store.markUnavailable(key(.linux, .softnet), reason: "after a resume, the guest's clock could not be set", now: Date())

        #expect(store.verdict(for: key(.macos, .nat)) == .proven)
        #expect(store.verdict(for: key(.macos, .softnet)) == .unavailable("cycle 2: tart run ended without saving: SuspendFailed"))
        #expect(store.verdict(for: key(.linux, .nat)) == .proven)
        #expect(store.verdict(for: key(.linux, .softnet)) == .unavailable("after a resume, the guest's clock could not be set"))
        #expect(store.verdict(for: key(.macos, .nat, build: "25B7")) == .unknown)
        var otherTart = key(.macos, .nat)
        otherTart.tartVersion = "2.43.0"
        #expect(store.verdict(for: otherTart) == .unknown)

        store.record(.init(key: key(.macos, .nat, build: "25B7"), proven: proven, unavailable: nil, at: Date()))
        #expect(store.entries().count == 4)
        #expect(store.verdict(for: key(.macos, .nat)) == .unknown)
        #expect(ToolCacheSuspension.provenLine(key(), proven) == "suspension proven on this Mac for macOS builders on NAT (2 cycles, suspend 12.1s, resume 20.0s, address changed 16.4s after the resume, clock set forward 45.7s)")
        #expect(ToolCacheSuspension.unavailableLine(key(.linux, .softnet), "x") == "suspension is unavailable on this Mac for Linux builders on softnet: x; builds run to their end and a job that needs their place waits")
    }

    // MARK: Before a suspend

    @Test func aSuspendStopsTheStepsGroupConfirmsItStoppedThenSuspendsAndWaitsForSuspended() async throws {
        let rig = try OrderRig()
        let run = try rig.started()
        let builder = rig.builder()

        #expect(await rig.order.stop(builder, pgid: 812) == .stopped)
        _ = try await rig.order.suspend(builder, tartRun: run)

        #expect(rig.guest.log == ["tart run", "ssh 10.0.0.9 stop", "ssh 10.0.0.9 confirm", "tart suspend", "tart list"])
        #expect(rig.guest.isSuspended)
        #expect(ToolCacheSuspension.Scripts.stop(812) == "sudo -n kill -STOP -- -812")
        #expect(ToolCacheSuspension.Scripts.resume(812) == "sudo -n kill -CONT -- -812")
    }

    @Test func aGroupThatCannotBeConfirmedStoppedIsContinuedAndTheBuilderIsNotSuspended() async throws {
        let rig = try OrderRig()
        rig.guest.answer("ps -A -o pgid") { _, _, _ in succeeded("running 1 of 3\n") }

        let stop = await rig.order.stop(rig.builder(), pgid: 812)

        #expect(stop == .notStopped("its step's processes could not be confirmed stopped within 10s"))
        #expect(rig.guest.log.last == "ssh 10.0.0.9 continue")
        #expect(!rig.guest.log.contains("tart suspend"))
        #expect(rig.guest.elapsed >= .seconds(10) && rig.guest.elapsed < .seconds(12))
    }

    enum Counted: String, CaseIterable, Sendable {
        case none
        case two
        case failing
        case noCount
    }

    @Test(arguments: [GuestOS.macos, .linux], Counted.allCases)
    func theConnectionsOfAStoppedGroupAreReadInTheGuestAndAnythingButACountIsAConnectionHeld(platform: GuestOS, counted: Counted) async throws {
        let rig = try OrderRig()
        let command = ToolCacheSuspension.Scripts.connections(812, platform: platform)
        rig.guest.answer(command) { _, _, _ in
            switch counted {
            case .none: succeeded("0\n")
            case .two: succeeded("Last login: today\n2\n")
            case .failing: throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "sudo: a password is required", command: ["ssh"])
            case .noCount: succeeded("")
            }
        }

        let found = await rig.order.connections(rig.builder(platform), pgid: 812)

        let expected: ToolCacheSuspension.Connections = switch counted {
        case .none: .none
        case .two: .held(2)
        case .failing: .unknown("sudo: a password is required")
        case .noCount: .unknown("it printed nothing")
        }
        #expect(found == expected)
        #expect(rig.guest.log == ["ssh 10.0.0.9 \(command)"])
    }

    @Test(arguments: [0, 1] as [Int32])
    func aGroupIDOf0Or1IsNeverSentAndCountsAsAConnectionHeld(pgid: Int32) async throws {
        let rig = try OrderRig()

        let found = await rig.order.connections(rig.builder(), pgid: pgid)

        #expect(found == .unknown(ToolCacheSuspension.Order.noGroup))
        #expect(rig.guest.log.isEmpty)
    }

    @Test func aSuspendWaitsAtMost120SecondsForSuspended() async throws {
        let rig = try OrderRig()
        rig.guest.suspendSaves = false
        let run = try rig.started()

        let failure = await #expect(throws: ToolCacheSuspension.SuspendFailure.self) {
            try await rig.order.suspend(rig.builder(), tartRun: run)
        }

        #expect(failure?.reason == "tart list did not show \(SuspendGuest.vm) suspended within 2m")
        #expect(rig.guest.elapsed >= .seconds(120) && rig.guest.elapsed < .seconds(122))
    }

    @Test(arguments: [true, false])
    func aSuspendThatFailsIsAFailure(refused: Bool) async throws {
        let rig = try OrderRig()
        if refused {
            rig.guest.suspendRefusal = "the VM is not suspendable"
        } else {
            rig.guest.saveFails = "SuspendFailed: the VM could not be saved"
        }
        let run = try rig.started()

        let failure = await #expect(throws: ToolCacheSuspension.SuspendFailure.self) {
            try await rig.order.suspend(rig.builder(), tartRun: run)
        }

        #expect(failure?.reason == (refused ? "tart suspend failed: the VM is not suspendable" : "tart run ended without saving: SuspendFailed: the VM could not be saved"))
    }

    // MARK: After a resume

    @Test func aLinuxResumeLooksTheAddressUpRenewsItLooksItUpAgainSetsTheClockChecksTheShareThenContinues() async throws {
        let rig = try OrderRig()

        let resumed = try await rig.resume(rig.builder(.linux)).get()

        #expect(rig.afterRun == [
            "ip agent", "ssh 10.0.0.9 check", "ssh 10.0.0.9 renew", "ip agent", "ssh 10.0.0.9 check", "ssh 10.0.0.9 renewed",
            "ssh 10.0.0.9 clock at \(String(format: "%.3f", SuspendGuest.epoch))", "ssh 10.0.0.9 share", "ssh 10.0.0.9 continue",
        ])
        #expect(rig.guest.standardInputs == [ToolCacheSuspension.Scripts.linuxClock])
        #expect(!resumed.addressChanged)
        #expect(resumed.clockSetSeconds == 30)
        #expect(resumed.text == "address kept 0.0s after the resume, guest clock set forward 30.0s, shared folder read correctly")
    }

    @Test func aMacOSResumeHasNoRenewalAndSendsNoIpconfigWhileAnAddressAnswers() async throws {
        let rig = try OrderRig()

        _ = try await rig.resume(rig.builder(.macos)).get()

        #expect(rig.afterRun == ["ip agent", "ssh 10.0.0.9 check", "ssh 10.0.0.9 clock at \(String(format: "%.3f", SuspendGuest.epoch))", "ssh 10.0.0.9 share", "ssh 10.0.0.9 continue"])
        #expect(rig.guest.standardInputs == [ToolCacheSuspension.Scripts.macOSClock])
        #expect(!rig.guest.log.contains { $0.hasPrefix("exec") || $0.contains("renew") })
    }

    @Test(arguments: [GuestOS.macos, .linux])
    func noContinueIsSentBeforeEveryCheckHasPassed(platform: GuestOS) async throws {
        for failing in ["check", "renewed", "clock", "share"] where platform == .linux || failing != "renewed" {
            let rig = try OrderRig()
            switch failing {
            case "check":
                rig.guest.answer("in/share-check") { _, _, _ in succeeded("another\n0\n") }
            case "renewed":
                rig.guest.answer(".sand-tcb/renew.rc") { _, _, _ in succeeded("1\n") }
            case "clock":
                rig.guest.answer(" -s ") { _, _, _ in throw ProcessRunnerError.failed(exitCode: 9, stdout: "", stderr: "", command: ["ssh"]) }
            default:
                rig.guest.answer("sand-tool-cache-build/share-check") { _, _, _ in succeeded("stale\n") }
            }
            rig.guest.exec = { _ in throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "guest agent is not running", command: ["tart"]) }

            let outcome = await rig.resume(rig.builder(platform))

            guard case .failure = outcome else {
                Issue.record("a resume whose \(failing) failed went on")
                continue
            }
            #expect(!rig.guest.log.contains("ssh 10.0.0.9 continue"))
        }
    }

    enum Unanswered: String, CaseIterable, Sendable {
        case refused
        case silent
        case noAddress
    }

    // Right after a softnet macOS guest's resume the agent still gave the old address, or none, and the guest had a new
    // one about 16 s later.
    @Test(arguments: Unanswered.allCases)
    func theFirstAddressIsNotTrustedAndTheLookupGoesOnUntilTheBuilderAnswers(unanswered: Unanswered) async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { elapsed, _ in
            elapsed >= .seconds(16) ? "10.241.33.50" : unanswered == .noAddress ? nil : "192.168.96.154"
        }
        let guest = rig.guest
        rig.guest.answer("in/share-check") { host, _, _ in
            guard host == "10.241.33.50" else {
                if unanswered == .silent {
                    guest.advance(.seconds(10))
                    throw TimeoutError(seconds: 10)
                }
                throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "ssh: connect to host \(host) port 22: Connection refused", command: ["ssh"])
            }
            return succeeded("\(SuspendGuest.check)\n\(Int(guest.macClock) - 40)\n")
        }

        let resumed = try await rig.resume(rig.builder(.macos, softnet: true)).get()

        #expect(resumed.addressChanged)
        #expect(resumed.builder.address == "10.241.33.50")
        #expect(resumed.answeredSeconds >= 16 && resumed.answeredSeconds <= (unanswered == .silent ? 24 : 16))
        #expect(resumed.text.hasPrefix("address changed from 10.0.0.9 to 10.241.33.50 "))
        #expect(!rig.guest.log.contains("ip default"))
        let lookups = rig.guest.log.filter { $0 == "ip agent" }.count
        #expect(unanswered == .silent ? lookups == 3 : lookups == 9)
        #expect(!rig.guest.log.contains { $0.hasPrefix("ssh 192.168.96.154") && !$0.hasSuffix("check") })
        #expect(!rig.guest.log.contains { $0.hasPrefix("exec") })
    }

    @Test func onNATTheAgentIsAskedFirstAndTheDefaultResolverWhenTheAgentDoesNotAnswer() async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { _, agent in agent ? nil : "10.0.0.9" }

        _ = try await rig.resume(rig.builder(.macos, softnet: false)).get()

        #expect(rig.afterRun.prefix(3) == ["ip agent", "ip default", "ssh 10.0.0.9 check"])
    }

    @Test func anAddressWhoseCheckValueIsAnotherGetsNothingMoreAndTheLookupsGoOn() async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { elapsed, _ in elapsed >= .seconds(4) ? "10.0.0.10" : "10.0.0.9" }
        let guest = rig.guest
        rig.guest.answer("in/share-check") { host, _, _ in
            succeeded(host == "10.0.0.9" ? "ffffffffffffffffffffffffffffffff\n0\n" : "\(SuspendGuest.check)\n\(Int(guest.macClock))\n")
        }

        let resumed = try await rig.resume(rig.builder()).get()

        #expect(resumed.builder.address == "10.0.0.10")
        #expect(rig.guest.log.filter { $0.hasPrefix("ssh 10.0.0.9") } == ["ssh 10.0.0.9 check", "ssh 10.0.0.9 check"])
    }

    @Test(arguments: [nil, "en7"] as [String?])
    func aMacOSGuestWithNoAddressWithin60SecondsGetsTheRenewalThroughTheAgentOnceThen30SecondsMore(interface: String?) async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { _, _ in nil }

        let outcome = await rig.resume(rig.builder(.macos, interface: interface))

        #expect(outcome.failure == .noAddressAfterFallback)
        #expect(rig.guest.log.filter { $0.hasPrefix("exec") } == ["exec \(SuspendGuest.vm) /usr/bin/sudo -n /usr/sbin/ipconfig set \(interface ?? "en0") DHCP"])
        #expect(rig.guest.elapsed >= .seconds(90) && rig.guest.elapsed < .seconds(94))
        #expect(outcome.failure?.text == "the builder did not answer at any address within 60s, nor within 30s of a renewal through the guest agent")
    }

    @Test func anAddressThatAnswersAfterTheRenewalThroughTheAgentResumes() async throws {
        let rig = try OrderRig()
        let renewed = Box(false)
        rig.guest.lookup = { _, _ in renewed.get ? "10.0.0.12" : nil }
        rig.guest.exec = { _ in
            renewed.set(true)
            return succeeded()
        }

        let resumed = try await rig.resume(rig.builder(.macos, softnet: true)).get()

        #expect(resumed.fallback)
        #expect(resumed.text.contains(" after the resume, after a renewal through the guest agent, guest clock"))
    }

    enum NoFallback: String, CaseIterable, Sendable {
        case silentAgent
        case agentNotRunning
        case noExec
    }

    @Test(arguments: NoFallback.allCases)
    func aSilentAgentOrATartWithoutExecGivesNoFallback(case kind: NoFallback) async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { _, _ in nil }
        rig.guest.exec = { _ in
            switch kind {
            case .silentAgent:
                throw TimeoutError(seconds: 10)
            case .agentNotRunning:
                throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "Error: failed to connect to the guest agent", command: ["tart"])
            case .noExec:
                throw ProcessRunnerError.failed(exitCode: 64, stdout: "", stderr: "Error: Unexpected argument 'exec'", command: ["tart"])
            }
        }

        let outcome = await rig.resume(rig.builder(.macos))

        #expect(outcome.failure == .agentSilent)
        #expect(rig.guest.elapsed >= .seconds(60) && rig.guest.elapsed < .seconds(63))
        #expect(outcome.failure?.text == "the builder did not answer at any address within 60s, and the guest agent did not answer for a renewal")
    }

    @Test func aLinuxGuestGetsNoFallbackAndItsResumeFailsAt60Seconds() async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { _, _ in nil }

        let outcome = await rig.resume(rig.builder(.linux))

        #expect(outcome.failure == .noAddress)
        #expect(!rig.guest.log.contains { $0.hasPrefix("exec") })
        #expect(rig.guest.elapsed >= .seconds(60) && rig.guest.elapsed < .seconds(63))
    }

    @Test func aBuilderWithoutTheAgentOnNATIsFoundByTheDefaultResolverAndGetsNoFallback() async throws {
        let rig = try OrderRig()
        rig.guest.lookup = { elapsed, agent in agent ? nil : elapsed < .seconds(100) ? "10.0.0.9" : nil }
        rig.guest.exec = { _ in throw TimeoutError(seconds: 10) }

        _ = try await rig.resume(rig.builder(.linux)).get()
        #expect(rig.guest.log.contains("ip default"))

        let silent = try OrderRig()
        silent.guest.lookup = { _, _ in nil }
        silent.guest.exec = { _ in throw TimeoutError(seconds: 10) }
        #expect(await silent.resume(silent.builder(.macos)).failure == .agentSilent)
    }

    @Test func aLinuxRenewalThatFailsIsRunOnceMoreAndASecondFailureFailsTheResume() async throws {
        let rig = try OrderRig()
        let renewals = Box(0)
        rig.guest.answer("networkctl renew") { _, _, _ in
            renewals.update { $0 += 1 }
            return succeeded()
        }
        rig.guest.answer(".sand-tcb/renew.rc") { _, _, _ in succeeded(renewals.get == 1 ? "1\n" : "0\n") }
        _ = try await rig.resume(rig.builder(.linux)).get()
        #expect(renewals.get == 2)

        let failing = try OrderRig()
        failing.guest.answer(".sand-tcb/renew.rc") { _, _, _ in succeeded("1\n") }
        let outcome = await failing.resume(failing.builder(.linux))
        #expect(outcome.failure == .renewal)
        #expect(failing.guest.log.filter { $0.hasSuffix(" renew") }.count == 2)
        #expect(outcome.failure?.text == "the guest's address could not be renewed")
    }

    // Without pinned keys the check value is the only identity check, and the first renewal may have moved the builder.
    @Test func theSecondLinuxRenewalGoesOnlyToAnAddressWhereTheBuilderWasFoundAgain() async throws {
        let rig = try OrderRig()
        let renewals = Box(0)
        rig.guest.lookup = { _, _ in renewals.get == 0 ? "10.0.0.9" : "10.0.0.10" }
        let guest = rig.guest
        rig.guest.answer("networkctl renew") { _, _, _ in
            renewals.update { $0 += 1 }
            return succeeded()
        }
        rig.guest.answer("in/share-check") { host, _, _ in
            let here = renewals.get == 0 ? "10.0.0.9" : "10.0.0.10"
            return succeeded(host == here ? "\(SuspendGuest.check)\n\(Int(guest.macClock))\n" : "ffffffffffffffffffffffffffffffff\n0\n")
        }
        rig.guest.answer(".sand-tcb/renew.rc") { _, _, _ in succeeded(renewals.get == 1 ? "1\n" : "0\n") }

        let resumed = try await rig.resume(rig.builder(.linux)).get()

        #expect(resumed.builder.address == "10.0.0.10")
        let renews = rig.guest.log.indices.filter { rig.guest.log[$0].hasSuffix(" renew") }
        #expect(renews.map { rig.guest.log[$0] } == ["ssh 10.0.0.9 renew", "ssh 10.0.0.10 renew"])
        #expect(rig.guest.log[renews[1] - 1] == "ssh 10.0.0.10 check")
    }

    @Test(arguments: [0, 1] as [Int32])
    func aGroupIdThatWouldReachTheSessionOrEveryProcessIsNeverStopped(pgid: Int32) async throws {
        let rig = try OrderRig()

        #expect(await rig.order.stop(rig.builder(), pgid: pgid) == .notStopped("its step has no process group sand can stop"))
        #expect(rig.guest.log.isEmpty)
        #expect(!ToolCacheSuspension.Scripts.stoppable(pgid))
        #expect(ToolCacheSuspension.Scripts.stoppable(812))
    }

    @Test(arguments: [GuestOS.macos, .linux])
    func linesALoginProfilePrintsBeforeTheCheckAndTheReadBackAreLeftOut(platform: GuestOS) async throws {
        let rig = try OrderRig()
        let guest = rig.guest
        rig.guest.answer("in/share-check") { _, _, _ in succeeded("Welcome to the builder\n\(SuspendGuest.check)\n\(Int(guest.macClock) - 30)\n") }
        rig.guest.answer(" -s ") { _, _, _ in
            succeeded(String(format: "Welcome to the builder\n%.3f\n", guest.macClock) + (platform == .linux ? String(format: "%.0f\n", guest.macClock - 1) : ""))
        }

        let resumed = try await rig.resume(rig.builder(platform)).get()

        #expect(resumed.clockSetSeconds == 30)
        #expect(rig.guest.log.filter { $0.contains(" clock ") }.count == 1)
    }

    @Test func aReadBackThatCannotBeReadIsAMissFollowedByAddAndASecondFailsTheResume() async throws {
        let rig = try OrderRig()
        let calls = Box(0)
        let guest = rig.guest
        rig.guest.answer(" -s ") { _, _, _ in
            calls.update { $0 += 1 }
            return succeeded(calls.get == 1 ? "garbled\n" : String(format: "%.3f\n", guest.macClock))
        }
        _ = try await rig.resume(rig.builder()).get()
        #expect(rig.guest.log.filter { $0.contains(" clock ") } == ["ssh 10.0.0.9 clock at 1800000000.000", "ssh 10.0.0.9 clock add 0.000"])

        let unreadable = try OrderRig()
        unreadable.guest.answer(" -s ") { _, _, _ in succeeded("garbled\n") }
        #expect(await unreadable.resume(unreadable.builder(.linux)).failure == .clock)
        #expect(unreadable.guest.log.filter { $0.contains(" clock ") } == ["ssh 10.0.0.9 clock at 1800000000.000", "ssh 10.0.0.9 clock add 0.000"])
    }

    // MARK: A stop during the order

    @Test func aStopInTheAddressWindowEndsTheResumeAtOnceAsAStop() async throws {
        let rig = try OrderRig()
        let reached = Box(false)
        rig.guest.answer("in/share-check") { _, _, _ in
            reached.set(true)
            while true {
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let order = rig.order
        let builder = rig.builder(.macos, softnet: true)
        let guest = rig.guest
        let task = Task {
            await order.resume(builder, start: { try guest.start(executable: "tart", arguments: ["run", SuspendGuest.vm, "--suspendable"]) }, pgid: 812)
        }
        try await waitUntil("the check at the first address") { reached.get }

        task.cancel()
        let outcome = await task.value

        #expect(outcome.failure == .cancelled)
        #expect(outcome.failure?.marksUnavailable == false)
        #expect(rig.guest.elapsed < .seconds(10))
        #expect(!rig.guest.log.contains { $0.hasPrefix("exec") })
        #expect(!rig.guest.log.contains("ssh 10.0.0.9 continue"))
    }

    // MARK: The clock

    @Test func aReadBackMoreThanTwoSecondsOffIsFollowedByAddWithThatDifferenceAndNeverASecondAt() async throws {
        let rig = try OrderRig()
        let guest = rig.guest
        rig.guest.answer(" -s ") { _, remote, _ in
            succeeded(String(format: "%.3f\n", guest.macClock - (remote.contains(" at ") ? 2.5 : 0.1)))
        }

        _ = try await rig.resume(rig.builder()).get()

        let clocks = rig.guest.log.filter { $0.contains(" clock ") }
        #expect(clocks == ["ssh 10.0.0.9 clock at \(String(format: "%.3f", SuspendGuest.epoch))", "ssh 10.0.0.9 clock add 2.500"])
    }

    @Test func aRefusedSetIsTriedOnceMoreInTheSameFormAndASecondRefusalOrMissFailsTheResume() async throws {
        let rig = try OrderRig()
        let calls = Box(0)
        let guest = rig.guest
        rig.guest.answer(" -s ") { _, _, _ in
            calls.update { $0 += 1 }
            if calls.get == 1 {
                throw ProcessRunnerError.failed(exitCode: 9, stdout: "", stderr: "", command: ["ssh"])
            }
            return succeeded(String(format: "%.3f\n", guest.macClock))
        }
        _ = try await rig.resume(rig.builder()).get()
        #expect(rig.guest.log.filter { $0.contains(" clock ") } == ["ssh 10.0.0.9 clock at 1800000000.000", "ssh 10.0.0.9 clock at 1800000000.000"])

        let refused = try OrderRig()
        refused.guest.answer(" -s ") { _, _, _ in throw ProcessRunnerError.failed(exitCode: 9, stdout: "", stderr: "", command: ["ssh"]) }
        #expect(await refused.resume(refused.builder()).failure == .clock)
        #expect(refused.guest.log.filter { $0.contains(" clock ") }.count == 2)

        let missed = try OrderRig()
        let missedGuest = missed.guest
        missed.guest.answer(" -s ") { _, _, _ in succeeded(String(format: "%.3f\n", missedGuest.macClock - 5)) }
        #expect(await missed.resume(missed.builder()).failure == .clock)
        #expect(missed.guest.log.filter { $0.contains(" clock ") } == ["ssh 10.0.0.9 clock at 1800000000.000", "ssh 10.0.0.9 clock add 5.000"])
    }

    @Test func theLinuxClockDeviceIsLoggedAndNeverUsedToSetTheClock() async throws {
        let rig = try OrderRig()
        let guest = rig.guest
        rig.guest.answer(" -s ") { _, _, _ in succeeded(String(format: "%.3f\n%.0f\n", guest.macClock, guest.macClock - 64)) }

        _ = try await rig.resume(rig.builder(.linux)).get()

        #expect(rig.lines.count("\(SuspendGuest.vm)'s clock device reads 64s behind the Mac") == 1)
        #expect(rig.guest.log.filter { $0.contains(" clock ") }.count == 1)
    }

    // The texts a real guest ran, each checked there by its SHA-256 against the design.
    @Test func theClockTextsAreTheOnesRealGuestsRan() {
        func sha(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        #expect(sha(ToolCacheSuspension.Scripts.macOSClock) == "ff9e70e6384e515a1d0274d684686c769660fd157847183404bf1bad22cc326a")
        #expect(sha(ToolCacheSuspension.Scripts.linuxClock) == "e9a885cd64e9cf60fc20447c68aaba52ef196955047bb9b30ea689e3229a2ffb")
    }

    // MARK: The share

    @Test func aShareThatMisreadsIsMountedAgainAtOnceWithSudoAndThenReadOnceASecond() async throws {
        let rig = try OrderRig()
        let reads = Box(0)
        rig.guest.answer("sand-tool-cache-build/share-check") { _, _, _ in
            reads.update { $0 += 1 }
            return succeeded(reads.get < 4 ? "" : SuspendGuest.check + "\n")
        }

        let resumed = try await rig.resume(rig.builder()).get()

        #expect(resumed.shareRemounted)
        #expect(resumed.text.hasSuffix("shared folder mounted again"))
        let after = Array(rig.guest.log.drop { !$0.hasSuffix(" share") })
        #expect(after == ["ssh 10.0.0.9 share", "ssh 10.0.0.9 remount", "ssh 10.0.0.9 share", "ssh 10.0.0.9 share", "ssh 10.0.0.9 share", "ssh 10.0.0.9 continue"])
        #expect(ToolCacheSuspension.Scripts.remount("/Volumes/My Shared Files", platform: .macos) == "sudo -n umount -f '/Volumes/My Shared Files'; [ -d '/Volumes/My Shared Files' ] || sudo -n mkdir -p '/Volumes/My Shared Files'; sudo -n mount_virtiofs -r com.apple.virtio-fs.automount '/Volumes/My Shared Files'")
        #expect(ToolCacheSuspension.Scripts.remount("/home/admin/.sand-tcb/share", platform: .linux) == "sudo -n umount -l '/home/admin/.sand-tcb/share'; sudo -n mount -t virtiofs -o ro com.apple.virtio-fs.automount '/home/admin/.sand-tcb/share'")
    }

    @Test func aShareStillWrongThirtySecondsAfterItWasMountedAgainFailsTheResume() async throws {
        let rig = try OrderRig()
        rig.guest.answer("sand-tool-cache-build/share-check") { _, _, _ in succeeded("") }

        let outcome = await rig.resume(rig.builder())

        #expect(outcome.failure == .share)
        #expect(rig.guest.log.filter { $0.hasSuffix(" remount") }.count == 1)
        #expect(rig.guest.log.filter { $0.hasSuffix(" share") }.count >= 30)
    }

    // MARK: A restore that fails

    @Test func aResumeWhoseTartRunEndsEarlyRemovesTheStateFile() async throws {
        let rig = try OrderRig()
        let state = ToolCacheSuspension.Order.stateFile(tartHome: rig.tartHome, vm: SuspendGuest.vm)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved".utf8).writeUnsynced(to: state)
        rig.guest.startEndsWith = "Error: the virtual machine failed to restore"

        let outcome = await rig.resume(rig.builder())

        #expect(outcome.failure == .restore("Error: the virtual machine failed to restore"))
        #expect(outcome.failure?.marksUnavailable == false)
        #expect(!FileManager.default.fileExists(atPath: state.path))
        #expect(FileManager.default.fileExists(atPath: state.deletingLastPathComponent().path))
    }

    // A VM started by hand between the placer's check and the resume: the saved state was never tried.
    @Test func aResumeRefusedAtApplesLimitKeepsTheStateFile() async throws {
        let rig = try OrderRig()
        let state = ToolCacheSuspension.Order.stateFile(tartHome: rig.tartHome, vm: SuspendGuest.vm)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved".utf8).writeUnsynced(to: state)
        rig.guest.startEndsWith = "Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded"

        let outcome = await rig.resume(rig.builder())

        #expect(outcome.failure == .limit("Error: Domain=VZErrorDomain Code=6 VirtualMachineLimitExceeded"))
        #expect(outcome.failure?.marksUnavailable == false)
        #expect(FileManager.default.fileExists(atPath: state.path))
    }

    @Test func aRequestWaitingWhenTheBuildCannotServeItIsRefusedAtOnce() async throws {
        let control = ToolCacheSuspendControl()
        control.setBlocker(nil)
        let asked = Task { await control.requestSuspend() }
        try await waitUntil("the request") { control.hasRequest }

        control.setBlocker("it is shutting down")
        control.refuseWaiting()

        #expect(await asked.value == .refused("it is shutting down"))
        #expect(!control.hasRequest)
    }

    @Test func aGrantEndsTheSuspendedStateAtOnceAndIsTakenOnce() async throws {
        let control = ToolCacheSuspendControl()
        control.setBlocker(nil)
        let asked = Task { await control.requestSuspend() }
        try await waitUntil("the request") { control.hasRequest }
        control.answer(.suspended(running: 1))
        _ = await asked.value
        #expect(control.isSuspended)

        control.grantResume()

        #expect(!control.isSuspended)
        #expect(control.takeGrant())
        #expect(!control.takeGrant())
        control.grantResume()
        #expect(!control.takeGrant())
    }

    @Test func aRefusalAtTheLimitCountsOnlyWhenFewerOtherMacOSVMsRanThanTheLimitAllows() {
        let refusals = MacOSLimitRefusals()
        let text = "Error: VZErrorDomain Code=6 VirtualMachineLimitExceeded"

        refusals.note(text, othersRunning: 2)
        refusals.note("Error: something else", othersRunning: 0)
        #expect(refusals.seen == 0)
        refusals.note(text, othersRunning: 1)
        refusals.note(text)
        #expect(refusals.seen == 2)
    }

    @Test func guestPathsAndInterfacesAreTakenOnlyInPlainCharacters() {
        #expect(ToolCacheSuspension.Scripts.guestPath("/Volumes/My Shared Files") == "/Volumes/My Shared Files")
        #expect(ToolCacheSuspension.Scripts.guestPath("/Users/admin/.sand-tcb/share") == "/Users/admin/.sand-tcb/share")
        #expect(ToolCacheSuspension.Scripts.guestPath("/tmp/x'; rm -rf /") == nil)
        #expect(ToolCacheSuspension.Scripts.guestPath("relative") == nil)
        #expect(ToolCacheSuspension.Scripts.interface("en0") == "en0")
        #expect(ToolCacheSuspension.Scripts.interface("en0;reboot") == nil)
        #expect(ToolCacheSuspension.Scripts.interface("") == nil)
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self {
            return failure
        }
        return nil
    }
}
