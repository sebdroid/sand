import Foundation
import Synchronization
import Testing
@testable import sand

private final class ParkLog: Sendable {
    let path: String
    let sink: LogFileSink

    init() throws {
        path = try TemporaryFolders.make("log").appendingPathComponent("sand.log").path
        sink = try LogFileSink(path: path)
    }

    var logger: Logger {
        Logger(label: "sand.park", minimumLevel: .debug, sink: sink)
    }

    var lines: [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func count(_ level: LogLevel, _ text: String) -> Int {
        lines.filter { $0.contains("[\(level.rawValue)] sand.park ") && $0.hasSuffix(text) }.count
    }

    func count(containing text: String) -> Int {
        lines.filter { $0.contains(text) }.count
    }
}

/// Sleeps that end only when the test ends them.
private final class TimerGate: Sendable {
    private let sleepers = Mutex<[(id: UUID, duration: Duration, continuation: CheckedContinuation<Void, Error>)]>([])

    var durations: [Duration] {
        sleepers.withLock { $0.map(\.duration) }
    }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.withLock { $0.append((id, duration, continuation)) }
            }
        } onCancel: {
            let sleeper = sleepers.withLock { sleepers in
                sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) }
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func endOldest() {
        let sleeper = sleepers.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        sleeper?.continuation.resume()
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct TypeParksTests {
    private static let type = ParkUnit.runnerType(named: "macos-26")
    private static let start = ContinuousClock.now
    // 14:02:11 UTC.
    private static let date = Date(timeIntervalSince1970: 1_800_021_731)
    private static let clock = DemandClock(instant: { start }, date: { date })

    private let log: ParkLog

    init() throws {
        log = try ParkLog()
    }

    private func book(_ rules: [ParkUnit: ParkRule] = [type: .standard], sleep: TypeParks.Sleep? = nil, file: ParkFile? = nil) -> TypeParks {
        TypeParks(rules: rules, clock: Self.clock, sleep: sleep ?? { _ in try await Task.sleep(for: .seconds(3_600)) }, file: file, logger: log.logger)
    }

    @Test func parksAfterThreeFailuresInARow() async throws {
        let parks = book()

        let first = await parks.failed(Self.type, vm: "macos-26-od1", error: "boot: the VM got no IP address")
        let second = await parks.failed(Self.type, vm: "macos-26-warm1", error: "boot: the VM got no IP address")
        let third = await parks.failed(Self.type, vm: "macos-26-od2", error: "install runner: failed to obtain a verified Actions runner\nmore detail")

        #expect(first == nil && second == nil)
        #expect(third == Park(failures: 3, lastVM: "macos-26-od2", lastError: "install runner: failed to obtain a verified Actions runner", since: Self.date, until: nil, untilDate: nil))
        #expect(await parks.park(of: Self.type) == third)
        #expect(log.count(.warning, "runner type macos-26 is parked after 3 failed VMs in a row (last macos-26-od2, install runner: failed to obtain a verified Actions runner); it boots nothing until the config is reloaded (pkill -HUP -x sand) or sand restarts") == 1)
        #expect(log.count(containing: "is parked") == 1)
    }

    @Test func aSuccessBetweenFailuresStartsAgain() async throws {
        let parks = book()

        _ = await parks.failed(Self.type, vm: "macos-26-od1", error: "boot: the VM got no IP address")
        _ = await parks.failed(Self.type, vm: "macos-26-od2", error: "boot: the VM got no IP address")
        await parks.succeeded(Self.type, vm: "macos-26-od3", how: "printed Listening for Jobs")
        let fourth = await parks.failed(Self.type, vm: "macos-26-od4", error: "boot: the VM got no IP address")
        let fifth = await parks.failed(Self.type, vm: "macos-26-od5", error: "boot: the VM got no IP address")

        #expect(fourth == nil && fifth == nil)
        #expect(await parks.all().isEmpty)
        #expect(log.count(containing: "parked") == 0)
    }

    @Test func failuresOfDifferentReasonsCountTogether() async throws {
        let parks = book()

        _ = await parks.failed(Self.type, vm: "macos-26-od1", error: "clone: tart clone failed")
        _ = await parks.failed(Self.type, vm: "macos-26-od2", error: "preRun: exit 1: no such file")
        let third = await parks.failed(Self.type, vm: "macos-26-od3", error: "health check: probe failed")

        #expect(third?.failures == 3)
        #expect(third?.lastError == "health check: probe failed")
    }

    @Test func neverDoesNotPark() async throws {
        let parks = book([Self.type: ParkRule(after: nil, duration: nil)])

        for number in 1...10 {
            #expect(await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address") == nil)
        }

        #expect(await parks.all().isEmpty)
        #expect(log.lines.isEmpty)
    }

    @Test func parkAfterOneParksAtOnce() async throws {
        let parks = book([Self.type: ParkRule(after: 1, duration: nil)])

        let park = await parks.failed(Self.type, vm: "macos-26-od1", error: "boot: the VM got no IP address")

        #expect(park?.failures == 1)
        #expect(log.count(.warning, "runner type macos-26 is parked after 1 failed VM in a row (last macos-26-od1, boot: the VM got no IP address); it boots nothing until the config is reloaded (pkill -HUP -x sand) or sand restarts") == 1)
    }

    @Test func aUnitWithoutARuleIsNeverCounted() async throws {
        let parks = book()
        let other = ParkUnit.script("mac")

        for number in 1...5 {
            #expect(await parks.failed(other, vm: "mac-\(number)", error: "boot: the VM got no IP address") == nil)
        }

        #expect(await parks.all().isEmpty)
    }

    @Test func aTimedParkEndsAndTheNextFailureParksAgain() async throws {
        let gate = TimerGate()
        let unit = ParkUnit.script("buildkite")
        let parks = book([unit: ParkRule(after: 3, duration: .seconds(1_800))], sleep: { try await gate.sleep($0) })
        for number in 1...3 {
            _ = await parks.failed(unit, vm: "buildkite-\(number)", error: "script: exit 1: token rejected")
        }
        let park = try #require(await parks.park(of: unit))
        let waiter = Task { try await parks.waitUntilClear(unit) }
        try await waitUntil("the waiter and the timer") { await parks.waiting(for: unit) == 1 && !gate.durations.isEmpty }

        gate.endOldest()
        try await waiter.value

        #expect(park.until == Self.start + .seconds(1_800))
        #expect(park.untilDate == Self.date.addingTimeInterval(1_800))
        #expect(log.count(.warning, "script entry buildkite is parked for 30m, until 14:32Z, after 3 failed VMs in a row (last buildkite-3, script: exit 1: token rejected); it boots nothing until then, or until the config is reloaded (pkill -HUP -x sand) or sand restarts") == 1)
        #expect(log.count(.info, "script entry buildkite: its park of 30m ended; it boots again, and its next failure parks it again (3 failed VMs in a row so far)") == 1)
        #expect(await parks.park(of: unit) == nil)

        let again = await parks.failed(unit, vm: "buildkite-1", error: "script: exit 1: token rejected")

        #expect(again?.failures == 4)
        #expect(log.count(.warning, "script entry buildkite is parked again for 30m, until 14:32Z, after 4 failed VMs in a row (last buildkite-1, script: exit 1: token rejected); it boots nothing until then, or until the config is reloaded (pkill -HUP -x sand) or sand restarts") == 1)
    }

    @Test func aParkThatEndsOnAnotherDayNamesTheDate() async throws {
        let unit = ParkUnit.script("buildkite")
        let parks = book([unit: ParkRule(after: 3, duration: .seconds(86_400))])
        for number in 1...3 {
            _ = await parks.failed(unit, vm: "buildkite-\(number)", error: "script: exit 1: token rejected")
        }

        #expect(log.count(.warning, "script entry buildkite is parked for 24h, until 2027-01-16 14:02Z, after 3 failed VMs in a row (last buildkite-3, script: exit 1: token rejected); it boots nothing until then, or until \(ParkText.reload)") == 1)
        #expect(ParkText.moment(Self.date.addingTimeInterval(1_800), now: Self.date) == "14:32Z")
    }

    @Test func aSuccessLiftsAParkAndWakesWaiters() async throws {
        let script = ParkUnit.script("buildkite")
        let parks = book([Self.type: .standard, script: .standard])
        for number in 1...3 {
            _ = await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address")
            _ = await parks.failed(script, vm: "buildkite-\(number)", error: "script: exit 1: token rejected")
        }
        let first = Task { try await parks.waitUntilClear(Self.type) }
        let second = Task { try await parks.waitUntilClear(Self.type) }
        try await waitUntil("two waiters") { await parks.waiting(for: Self.type) == 2 }

        await parks.succeeded(Self.type, vm: "macos-26-od4", how: "printed Listening for Jobs")
        try await first.value
        try await second.value
        await parks.succeeded(script, vm: "buildkite-1", how: "'s command exited 0")

        #expect(await parks.all().isEmpty)
        #expect(log.count(.info, "runner type macos-26 is no longer parked: macos-26-od4 printed Listening for Jobs") == 1)
        #expect(log.count(.info, "script entry buildkite is no longer parked: buildkite-1's command exited 0") == 1)
        #expect(await parks.failed(Self.type, vm: "macos-26-od5", error: "boot: the VM got no IP address") == nil)
    }

    @Test func aLiftForAReasonResetsTheCountAndSaysWhy() async throws {
        let unit = ParkUnit.script("buildkite")
        let parks = book([unit: .standard])
        for number in 1...3 {
            _ = await parks.failed(unit, vm: "buildkite-\(number)", error: "script: exit 1: token rejected")
        }

        await parks.lift(unit, reason: "a new value of secrets.BUILDKITE_AGENT_TOKEN was loaded without a reload")

        #expect(await parks.park(of: unit) == nil)
        #expect(log.count(.info, "script entry buildkite is no longer parked: a new value of secrets.BUILDKITE_AGENT_TOKEN was loaded without a reload") == 1)
        #expect(await parks.failed(unit, vm: "buildkite-1", error: "script: exit 1: token rejected") == nil)
    }

    @Test func failuresWhileParkedLogNoNewWarning() async throws {
        let parks = book()
        for number in 1...3 {
            _ = await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address")
        }
        let park = await parks.park(of: Self.type)

        let fourth = await parks.failed(Self.type, vm: "macos-26-od4", error: "preRun: exit 1: missing")
        let fifth = await parks.failed(Self.type, vm: "macos-26-od5", error: "preRun: exit 1: missing")

        #expect(park != nil && fourth == park && fifth == park)
        #expect(log.count(containing: "[warning]") == 1)
    }

    @Test func waitUntilClearEndsOnCancellation() async throws {
        let parks = book()
        for number in 1...3 {
            _ = await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address")
        }
        let waiter = Task { try await parks.waitUntilClear(Self.type) }
        try await waitUntil("the waiter") { await parks.waiting(for: Self.type) == 1 }

        waiter.cancel()

        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(await parks.waiting(for: Self.type) == 0)
        #expect(await parks.park(of: Self.type) != nil)
    }

    @Test func parkFileFollowsTheParks() async throws {
        let directory = try TemporaryFolders.make("state")
        let file = ParkFile(stateDirectory: directory, pid: 4242)
        let timed = ParkUnit.script("mac")
        let parks = book([Self.type: .standard, timed: ParkRule(after: 3, duration: .seconds(1_800))], file: file)
        func live() -> [ParkFile.Contents] {
            ParkFile.readLive(directory: file.directory) { $0 == 4242 }
        }

        _ = await parks.failed(Self.type, vm: "macos-26-od1", error: "boot: the VM got no IP address")
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        for number in 2...3 {
            _ = await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address")
        }
        for _ in 1...3 {
            _ = await parks.failed(timed, vm: "mac", error: "preRun: exit 1: missing")
        }

        #expect(file.url.path == directory.appendingPathComponent("parked/4242.json").path)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let parked = try #require(live().first)
        #expect(parked.pid == 4242 && parked.version == 1)
        #expect(parked.parks.map(\.unit) == [Self.type, .script("mac")])
        #expect(parked.parks.map(\.failures) == [3, 3])
        #expect(parked.parks.map(\.lastVM) == ["macos-26-od3", "mac"])
        #expect(parked.parks.map(\.lastError) == ["boot: the VM got no IP address", "preRun: exit 1: missing"])
        #expect(parked.parks.map(\.since) == [Self.date, Self.date])
        #expect(parked.parks.map(\.until) == [nil, Self.date.addingTimeInterval(1_800)])
        #expect(try String(contentsOf: file.url, encoding: .utf8).contains(#""until":null"#))

        await parks.succeeded(Self.type, vm: "macos-26-od4", how: "took a job")
        await parks.succeeded(timed, vm: "mac", how: "printed Listening for Jobs")

        #expect(live().map(\.parks) == [[]])

        file.close()

        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        try file.write([Self.type: Park(failures: 3, lastVM: "x", lastError: "y", since: Self.date, until: nil, untilDate: nil)])
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(ParkFile.readLive(directory: file.directory) { _ in true }.isEmpty)
    }

    @Test func onlyTheFilesOfLiveProcessesAreReadAndOnlyDeadOnesRemoved() throws {
        let directory = try TemporaryFolders.make("state")
        let live = ParkFile(stateDirectory: directory, pid: 100)
        let dead = ParkFile(stateDirectory: directory, pid: 200)
        let park = Park(failures: 3, lastVM: "mac", lastError: "boot: x", since: Self.date, until: nil, untilDate: nil)
        try live.write([.script("mac"): park])
        try dead.write([.script("mac"): park])
        try Data("{}".utf8).writeUnsynced(to: live.directory.appendingPathComponent("200.json.tmp"))
        try Data("{}".utf8).writeUnsynced(to: live.directory.appendingPathComponent("notes.json"))

        #expect(ParkFile.readLive(directory: live.directory) { $0 == 100 }.map(\.pid) == [100])

        ParkFile.removeDead(directory: live.directory) { $0 == 100 }

        #expect(try FileManager.default.contentsOfDirectory(atPath: live.directory.path).sorted() == ["100.json", "notes.json"])
    }

    @Test func onlyAVMsFirstSuccessCounts() async throws {
        let parks = book()
        let listened = ParkTicket(parks: parks, unit: Self.type, vm: "macos-26-warm1")
        await listened.succeeded("printed Listening for Jobs")
        for number in 1...3 {
            _ = await ParkTicket(parks: parks, unit: Self.type, vm: "macos-26-od\(number)").failed("boot: the VM got no IP address")
        }

        await listened.succeeded("took a job")
        let afterSuccess = await listened.failed("health check: probe failed")

        #expect(await parks.park(of: Self.type)?.failures == 3)
        #expect(afterSuccess == nil)
        #expect(log.count(containing: "no longer parked") == 0)
    }

    @Test func aTicketReportsItsVMsFirstSuccessAndItsFailuresBeforeIt() async throws {
        let parks = book()
        for number in 1...3 {
            _ = await parks.failed(Self.type, vm: "macos-26-od\(number)", error: "boot: the VM got no IP address")
        }
        let ticket = ParkTicket(parks: parks, unit: Self.type, vm: "macos-26-od4")

        #expect(await ticket.failed("boot: the VM got no IP address")?.failures == 3)
        #expect(!ticket.hasSucceeded)
        await ticket.succeeded("took a job")

        #expect(ticket.hasSucceeded)
        #expect(await parks.park(of: Self.type) == nil)
        #expect(log.count(.info, "runner type macos-26 is no longer parked: macos-26-od4 took a job") == 1)
    }

    @Test func aTicketSendsARunnerThatNeverListenedToItsRouteAndItsSuccessClearsBoth() async throws {
        let route = ParkUnit.route(typeNamed: "macos-26", server: "work")
        let parks = book([Self.type: .standard, route: .standard])
        for number in 1...3 {
            let ticket = ParkTicket(parks: parks, unit: Self.type, listenUnit: route, vm: "macos-26-od\(number)")
            _ = await ticket.failed("run.sh ended (exit 1) without a job", counts: .listen)
            _ = await ticket.failed("prepare: tart pull failed", counts: .uncounted)
        }
        _ = await parks.failed(Self.type, vm: "macos-26-od4", error: "boot: the VM got no IP address")

        #expect(await parks.park(of: route)?.failures == 3)
        #expect(await parks.park(of: Self.type) == nil)
        #expect(log.count(.warning, "runner type macos-26 on work is parked after 3 failed VMs in a row (last macos-26-od3, run.sh ended (exit 1) without a job); it boots nothing until \(ParkText.reload)") == 1)

        await ParkTicket(parks: parks, unit: Self.type, listenUnit: route, vm: "macos-26-od5").succeeded("printed Listening for Jobs")

        #expect(await parks.all().isEmpty)
        #expect(await parks.failed(Self.type, vm: "macos-26-od6", error: "boot: the VM got no IP address") == nil)
        #expect(await parks.failed(Self.type, vm: "macos-26-od7", error: "boot: the VM got no IP address") == nil)
        #expect(ParkFile.Entry(unit: route, park: Park(failures: 3, lastVM: "x", lastError: "e", since: Self.date, until: nil, untilDate: nil)).unit == route)
    }
}
