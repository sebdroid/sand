import ArgumentParser
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
final class MacOSGuestLimitTests {
    private let home: URL
    private let detector: GuestOSDetector

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    init() throws {
        home = TemporaryFolders.path("tart-home")
        for (name, os) in [("mac", "darwin"), ("ubuntu", "linux")] {
            let directory = home.appendingPathComponent("vms/\(name)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try #"{"os":"\#(os)"}"#.write(to: directory.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        }
        detector = GuestOSDetector(tartHome: home)
    }

    private func script(_ name: String, source: String, guest: String? = nil) -> (name: String, source: String, guest: String?) {
        (name, source, guest)
    }

    // Each script entry gets a type of its own, <name>-box, so each can name its own image and guest.
    private func issues(_ entries: [(name: String, source: String, guest: String?)], only: [String] = []) throws -> [ConfigValidationIssue] {
        let types = entries.map { entry in
            "  - { name: \(entry.name)-box, vm: { source: { type: local, name: \(entry.source) }" + (entry.guest.map { ", guest: \($0)" } ?? "") + " } }\n"
        }
        let scripts = entries.map { "  - { name: \($0.name), runnerType: \($0.name)-box, run: \"true\" }\n" }
        let config = try Config.load(data: Data(("runnerTypes:\n" + types.joined() + "script:\n" + scripts.joined()).utf8))
        return ConfigValidator(detector: detector).validateMacOSGuests(config, only: only)
    }

    private static let threeMacOSEntries = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
        script:
          - { name: a, runnerType: mac, run: "true" }
          - { name: b, runnerType: mac, run: "true" }
          - { name: c, runnerType: mac, run: "true" }
        """

    private static let limitError = "warm macOS VMs (script a, script b, script c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."

    @Test func moreThanTwoKnownMacOSGuestsIsAnErrorNamingTheVMs() throws {
        #expect(try issues([
            script("a", source: "mac"),
            script("b", source: "ubuntu"),
            script("c", source: "mac"),
            script("d", source: "ubuntu", guest: "macos")
        ]) == [.init(
            severity: .error,
            message: "warm macOS VMs (script a, script c, script d) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."
        )])
    }

    @Test func aGuestNotKnownYetKeepsItAWarningThatAsksForTheGuest() throws {
        #expect(try issues([
            script("a", source: "mac"),
            script("b", source: "mac"),
            script("c", source: "not-pulled")
        ]) == [.init(
            severity: .warning,
            message: "warm VMs that may boot macOS (script a, script b, script c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of script c yet. If it boots macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."
        )])
    }

    @Test func theWarningForGuestsNotKnownYetSaysTheNextStartRefusesThem() throws {
        #expect(try issues([
            script("a", source: "mac"),
            script("b", source: "not-pulled"),
            script("c", source: "not-pulled-either")
        ]) == [.init(
            severity: .warning,
            message: "warm VMs that may boot macOS (script a, script b, script c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of script b, script c yet. If they boot macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."
        )])
    }

    @Test func aConfigThatOnlyWarnedIsAnErrorOnceThePulledImagesTurnOutToBeMacOS() throws {
        let runners = ["a", "b", "c"].map { script($0, source: "pulled-later") }
        #expect(try issues(runners).map(\.severity) == [.warning])

        let directory = home.appendingPathComponent("vms/pulled-later")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"os":"darwin"}"#.write(to: directory.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)

        #expect(try issues(runners).map(\.severity) == [.error])
    }

    @Test func exactlyTwoMacOSGuestsAndAnyNumberOfLinuxOnesAreFine() throws {
        #expect(try issues([
            script("a", source: "mac"),
            script("b", source: "mac"),
            script("c", source: "ubuntu"),
            script("d", source: "mac", guest: "linux"),
            script("e", source: "not-pulled", guest: "linux")
        ]).isEmpty)
    }

    @Test func onlyLeavesTheOtherVMsOut() throws {
        let runners = ["a", "b", "c"].map { script($0, source: "mac") }
        #expect(try issues(runners).map(\.severity) == [.error])
        #expect(try issues(runners, only: ["a", "c"]).isEmpty)
    }

    @Test func runRefusesToStart() throws {
        let config = try Config.load(path: writeTempFile(contents: Self.threeMacOSEntries, suffix: ".yml").path)
        let failure = #expect(throws: CommandFailure.self) {
            try Run.check(config, path: "/etc/sand.yml", only: [], validator: ConfigValidator(detector: detector))
        }
        #expect(failure?.problems == ["/etc/sand.yml: \(Self.limitError)"])
    }

    @Test func aReloadIsCalledOff() {
        let verdict = ReloadCheck.fileChecks(
            ConfigSnapshot(path: "/etc/sand.yml", data: Data(Self.threeMacOSEntries.utf8)),
            only: [],
            validator: ConfigValidator(detector: detector)
        )
        guard case .invalid(.content, let problems) = verdict else {
            Issue.record("expected a content problem, got \(verdict)")
            return
        }
        #expect(problems == ["[error] \(Self.limitError)"])
    }

    @Test func validateFails() throws {
        let path = try writeTempFile(contents: Self.threeMacOSEntries, suffix: ".yml").path
        #expect(throws: ExitCode(1)) { try Validate.parse(["--config", path]).run() }
    }

    @Test func doctorReportsTheError() async throws {
        let path = try writeTempFile(contents: Self.threeMacOSEntries, suffix: ".yml").path
        let doctor = try Doctor.parse([])
        let issues = await doctor.checkConfig(.given(path))
        #expect(issues.contains(.init(severity: .error, message: Self.limitError)))
    }

    @Test func fullFixtureSetsTheGuest() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_runner_types_full_config.yml").path)
        #expect(config.resolvedRunnerTypes.map { $0.vm?.guestOverride } == [.macos, .linux, .linux])
    }
}
