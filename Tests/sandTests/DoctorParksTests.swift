import Foundation
import Synchronization
import Testing
@testable import sand

private final class Reported: Sendable {
    private let all = Mutex<[String]>([])

    func append(_ line: String) {
        all.withLock { $0.append(line) }
    }

    var lines: [String] {
        all.withLock { $0 }
    }
}

@Suite(.removesTemporaryFolders)
struct DoctorParksTests {
    // A warm-only config, so sand run keeps no on-demand state for it. Memory is unlimited, so the check leaves this
    // Mac's memory alone.
    static let yaml = ConfigYAML.script() + "host: { memory: unlimited }\n"

    // 08:00Z, plus minutes.
    private func at(_ minutes: Double) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60)
    }

    private func park(_ lastVM: String, _ lastError: String, since: Double, until: Double? = nil, failures: Int = 3) -> Park {
        Park(failures: failures, lastVM: lastVM, lastError: lastError, since: at(since), until: nil, untilDate: until.map(at))
    }

    private func stateDirectory() -> URL {
        TemporaryFolders.path("doctor-parks").appendingPathComponent("sand", isDirectory: true)
    }

    private func check(_ parks: DoctorParks) async throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let path = try writeTempFile(contents: Self.yaml).path
        let reported = Reported()
        let issues = try await Doctor.parse(["--config", path]).checkConfig(.given(path), parks: parks) { reported.append($0) }
        return (reported.lines, issues)
    }

    @Test func doctorShowsParksOfALiveRun() async throws {
        let directory = stateDirectory()
        try ParkFile(stateDirectory: directory, pid: 4242).write([
            .runnerType(named: "macos-26"): park("macos-26-od2", "install runner: failed to obtain a verified Actions runner", since: 2),
            .script("buildkite"): park("buildkite-1", "script: exit 1: token rejected", since: 10, until: 40),
        ])
        try ParkFile(stateDirectory: directory, pid: 4343).write([
            .route(typeNamed: "ubuntu", server: "work"): park("ubuntu-warm1", "run.sh: exit 1 before Listening for Jobs", since: 5, failures: 4),
        ])

        let (lines, issues) = try await check(DoctorParks(stateDirectory: directory, isRunning: { _ in true }, now: at(30)))

        #expect(Array(lines.prefix(5)) == [
            "- parked runner types, from sand run pid 4242:",
            "    runner type macos-26: since 08:02Z after 3 failed VMs in a row, until the config is reloaded or sand restarts; last macos-26-od2, install runner: failed to obtain a verified Actions runner",
            "    script entry buildkite: since 08:10Z after 3 failed VMs in a row, until 08:40Z; last buildkite-1, script: exit 1: token rejected",
            "- parked runner types, from sand run pid 4343:",
            "    runner type ubuntu on work: since 08:05Z after 4 failed VMs in a row, until the config is reloaded or sand restarts; last ubuntu-warm1, run.sh: exit 1 before Listening for Jobs",
        ])
        #expect(issues == [
            .init(severity: .warning, message: "runner type macos-26 is parked by sand run pid 4242 after 3 failed VMs in a row; reload the config (pkill -HUP -x sand) or restart sand to try again."),
            .init(severity: .warning, message: "script entry buildkite is parked by sand run pid 4242 until 08:40Z after 3 failed VMs in a row; reload the config (pkill -HUP -x sand) or restart sand to try again."),
            .init(severity: .warning, message: "runner type ubuntu on work is parked by sand run pid 4343 after 4 failed VMs in a row; reload the config (pkill -HUP -x sand) or restart sand to try again."),
        ])
    }

    // Doctor deletes nothing: the next sand run removes a dead process's file.
    @Test func doctorLeavesOutParksOfADeadRun() async throws {
        let directory = stateDirectory()
        let dead = ParkFile(stateDirectory: directory, pid: 4242)
        try dead.write([.runnerType(named: "macos-26"): park("macos-26-od2", "boot: the VM got no IP address", since: 2)])
        try ParkFile(stateDirectory: directory, pid: 4343).write([:])

        let (lines, issues) = try await check(DoctorParks(stateDirectory: directory, isRunning: { $0 != 4242 }, now: at(30)))

        #expect(lines.first == "- parked runner types: none")
        #expect(!lines.contains { $0.contains("parked runner types,") || $0.contains("macos-26") })
        #expect(issues.isEmpty)
        #expect(FileManager.default.fileExists(atPath: dead.url.path))
    }

    // The park of a runners entry, as the file of an older sand run that still runs records it, is shown by its kind
    // and name.
    @Test func doctorShowsTheParkOfAnOlderSandsRunnersEntry() async throws {
        let directory = stateDirectory()
        let folder = ParkFile.directory(stateDirectory: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            {"version":1,"pid":4242,"parks":[{"kind":"runner","name":"slot","failures":3,"lastVM":"slot","lastError":"preRun: exit 1: missing tool","since":"2027-01-15T08:00:00Z","until":null}]}
            """.utf8).writeUnsynced(to: folder.appendingPathComponent("4242.json"))

        let (lines, issues) = try await check(DoctorParks(stateDirectory: directory, isRunning: { _ in true }, now: at(30)))

        #expect(!FileManager.default.fileExists(atPath: OnDemandStateStore.fileURL(directory: directory).path))
        #expect(lines.contains("    runner slot: since 08:00Z after 3 failed VMs in a row, until the config is reloaded or sand restarts; last slot, preRun: exit 1: missing tool"))
        #expect(issues.map(\.severity) == [.warning])
        #expect(issues.last?.message.hasPrefix("runner slot is parked by sand run pid 4242 after 3 failed VMs") == true)
    }

    // A park until reload can be days old, and a timed one can end on another day.
    @Test func doctorNamesTheDateOfATimeOnAnotherDay() async throws {
        let directory = stateDirectory()
        try ParkFile(stateDirectory: directory, pid: 4242).write([
            .script("slot"): park("slot-1", "preRun: exit 1: missing tool", since: -3 * 24 * 60),
            .script("buildkite"): park("buildkite-1", "script: exit 1: token rejected", since: 10, until: 10 + 24 * 60),
        ])

        let (lines, issues) = try await check(DoctorParks(stateDirectory: directory, isRunning: { _ in true }, now: at(30)))

        #expect(lines.contains("    script entry slot: since 2027-01-12 08:00Z after 3 failed VMs in a row, until the config is reloaded or sand restarts; last slot-1, preRun: exit 1: missing tool"))
        #expect(lines.contains("    script entry buildkite: since 08:10Z after 3 failed VMs in a row, until 2027-01-16 08:10Z; last buildkite-1, script: exit 1: token rejected"))
        #expect(issues.contains(.init(severity: .warning, message: "script entry buildkite is parked by sand run pid 4242 until 2027-01-16 08:10Z after 3 failed VMs in a row; reload the config (pkill -HUP -x sand) or restart sand to try again.")))
    }

    @Test func doctorWithoutParksSaysNone() async throws {
        let (lines, issues) = try await check(DoctorParks(stateDirectory: stateDirectory()))

        #expect(lines.first == "- parked runner types: none")
        #expect(issues.isEmpty)
    }
}
