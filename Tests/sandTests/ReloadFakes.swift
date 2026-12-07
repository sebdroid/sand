import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import sand

enum ReloadSamples {
    static let path = "/Users/runner/sand.yml"
    static let first = """
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """
    static let second = first + "\n    stopAfter: 3\n"
    static let third = first.replacingOccurrences(of: "slot", with: "other")

    static func snapshot(_ yaml: String) -> ConfigSnapshot {
        ConfigSnapshot(path: path, data: Data(yaml.utf8))
    }

    static func config(_ yaml: String) -> Config {
        // The samples are known to load.
        try! Config.load(data: Data(yaml.utf8))
    }
}

/// A drain whose status the test sets, logging what the controller asks of it.
actor FakeDrain: ReloadDrain {
    private(set) var events: [String] = []
    private var current = DrainStatus()
    private var runs: [String: Int] = [:]

    func set(_ status: DrainStatus) {
        current = status
    }

    func setRuns(_ runs: [String: Int]) {
        self.runs = runs
    }

    private var begun: DrainPurpose?

    // As the real Drain: a second begin for the same purpose is nothing, and a drain to stop is never turned back.
    func begin(_ purpose: DrainPurpose) {
        guard begun == nil || (purpose == .stop && begun == .reload) else {
            return
        }
        begun = purpose
        events.append(purpose == .stop ? "begin stop" : "begin")
    }

    func callOff() {
        events.append("callOff")
        if begun == .reload {
            begun = nil
        }
    }

    func status() -> DrainStatus {
        current
    }

    func completedRuns() -> [String: Int] {
        runs
    }
}

/// The config file as the test sets it.
final class FakeConfigFile: Sendable {
    private let content = Mutex<ConfigRead>(.missing)

    init(_ yaml: String?) {
        set(yaml)
    }

    func set(_ yaml: String?) {
        content.withLock { $0 = yaml.map { .present(ReloadSamples.snapshot($0)) } ?? .missing }
    }

    func setRead(_ read: ConfigRead) {
        content.withLock { $0 = read }
    }

    var read: @Sendable (String) -> ConfigRead {
        { [self] _ in content.withLock { $0 } }
    }
}

/// Valid unless the test names a verdict for a content; each check is counted.
final class FakeChecker: ReloadChecking, Sendable {
    private let verdicts = Mutex<[String: [ReloadVerdict]]>([:])
    private let checked = Mutex<[String]>([])

    var checks: [String] {
        checked.withLock { $0 }
    }

    /// Verdicts for one content play in order, and the last one repeats.
    func answer(_ yaml: String, _ verdicts: ReloadVerdict...) {
        self.verdicts.withLock { $0[ConfigFile.sha256(Data(yaml.utf8))] = verdicts }
    }

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
        checked.withLock { $0.append(snapshot.sha256) }
        let verdict = verdicts.withLock { all -> ReloadVerdict? in
            guard var list = all[snapshot.sha256], !list.isEmpty else {
                return nil
            }
            let next = list.count > 1 ? list.removeFirst() : list[0]
            all[snapshot.sha256] = list
            return next
        }
        return verdict ?? .valid(try! Config.load(data: snapshot.data))
    }
}

/// Holds each sleep of the given length until the test fires it, so a ticker moves only when told.
final class TickGate: Sendable {
    private let fired = Mutex(0)
    private let taken = Mutex(0)

    func fire() {
        fired.withLock { $0 += 1 }
    }

    func wait() async throws {
        let mine = taken.withLock { value -> Int in
            value += 1
            return value
        }
        while fired.withLock({ $0 }) < mine {
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    var waiting: Int {
        taken.withLock { $0 } - fired.withLock { $0 }
    }
}

final class FakeReplacer: ProcessReplacing, Sendable {
    private let calls = Mutex<[(path: String, arguments: [String], environment: [String: String], inheriting: [Int32])]>([])
    private let log: EventLog

    init(log: EventLog) {
        self.log = log
    }

    var all: [(path: String, arguments: [String], environment: [String: String], inheriting: [Int32])] {
        calls.withLock { $0 }
    }

    func replace(path: String, arguments: [String], environment: [String: String], inheriting: [Int32]) -> Int32 {
        log.append("replace")
        calls.withLock { $0.append((path, arguments, environment, inheriting)) }
        return ENOENT
    }
}

/// A served setup whose work runs until it is stopped or the test ends it.
final class FakeSetup: RunningSetup, Sendable {
    let number: Int
    let config: Config
    let carriedRuns: [String: Int]
    let fakeDrain = FakeDrain()
    let finished = Latch()
    let stopGate = Latch()
    let left = Mutex(LeftBehind())
    let fails = Mutex(false)
    let cutsOff = Mutex(false)
    private let log: EventLog
    private let stopHangs: Bool
    private let stopHeld: Bool
    let appKeys: GitHubAppKeys
    let scriptInputs: ScriptInputs
    let parks: TypeParks?
    let parkFile: ParkFile?

    init(
        number: Int,
        config: Config,
        carriedRuns: [String: Int],
        log: EventLog,
        stopHangs: Bool = false,
        stopHeld: Bool = false,
        keys: GitHubAppKeys = GitHubAppKeys(),
        secrets: ScriptInputs = ScriptInputs(),
        parks: TypeParks? = nil,
        parkFile: ParkFile? = nil
    ) {
        self.number = number
        self.parkFile = parkFile
        appKeys = keys
        scriptInputs = secrets
        self.parks = parks
        self.config = config
        self.carriedRuns = carriedRuns
        self.log = log
        self.stopHangs = stopHangs
        self.stopHeld = stopHeld
    }

    var reloadDrain: ReloadDrain {
        fakeDrain
    }

    var holdsStateLock: Bool {
        false
    }

    func run() async throws {
        log.append("run \(number)\(await fakeDrain.events.isEmpty ? "" : " while draining")")
        while !finished.isOpen {
            try await Task.sleep(for: .milliseconds(1))
        }
        if fails.withLock({ $0 }) {
            throw ExitCode(EXIT_FAILURE)
        }
    }

    func stop(_ work: Task<Void, Error>) async -> Bool {
        log.append("stop \(number)")
        return await stopWork(work)
    }

    func stopForRestart(_ work: Task<Void, Error>) async -> Bool {
        log.append("restart stop \(number)")
        return await stopWork(work)
    }

    private func stopWork(_ work: Task<Void, Error>) async -> Bool {
        if stopHangs {
            try? await Task.sleep(for: .seconds(3_600))
        }
        if stopHeld {
            await stopGate.wait()
        }
        work.cancel()
        _ = await work.result
        return cutsOff.withLock { $0 }
    }

    func leftBehind() async -> LeftBehind {
        left.withLock { $0 }
    }

    func close() {
        log.append("close \(number)")
        parkFile?.close()
    }
}
