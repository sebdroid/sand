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

    private func runner(_ name: String, source: String, guest: String? = nil) -> Config.RunnerConfig {
        Config.RunnerConfig(
            name: name,
            vm: Config.VM(
                source: Config.VMSource(type: .local, image: nil, name: source),
                hardware: nil,
                mounts: [],
                cache: nil,
                run: .default,
                diskSizeGb: nil,
                ssh: .standard,
                guest: guest
            ),
            provisioner: Config.Provisioner(type: .script, script: .init(run: "true"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: nil
        )
    }

    private func issues(_ runners: [Config.RunnerConfig], only: [String] = []) -> [ConfigValidationIssue] {
        ConfigValidator(detector: detector).validateMacOSGuests(Config(runners: runners), only: only)
    }

    private static let threeMacOSEntries = "runners:\n" + ["a", "b", "c"].map { name in
        """
          - name: \(name)
            vm:
              source:
                type: local
                name: golden
              guest: macos
            provisioner:
              type: script
              config:
                run: "true"
        """
    }.joined(separator: "\n")

    private static let limitError = "warm macOS VMs (runner a, runner b, runner c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."

    @Test func moreThanTwoKnownMacOSGuestsIsAnErrorNamingTheVMs() {
        #expect(issues([
            runner("a", source: "mac"),
            runner("b", source: "ubuntu"),
            runner("c", source: "mac"),
            runner("d", source: "ubuntu", guest: "macos")
        ]) == [.init(
            severity: .error,
            message: "warm macOS VMs (runner a, runner c, runner d) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."
        )])
    }

    @Test func aGuestNotKnownYetKeepsItAWarningThatAsksForTheGuest() {
        #expect(issues([
            runner("a", source: "mac"),
            runner("b", source: "mac"),
            runner("c", source: "not-pulled")
        ]) == [.init(
            severity: .warning,
            message: "warm VMs that may boot macOS (runner a, runner b, runner c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of runner c yet. If it boots macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."
        )])
    }

    @Test func theWarningForGuestsNotKnownYetSaysTheNextStartRefusesThem() {
        #expect(issues([
            runner("a", source: "mac"),
            runner("b", source: "not-pulled"),
            runner("c", source: "not-pulled-either")
        ]) == [.init(
            severity: .warning,
            message: "warm VMs that may boot macOS (runner a, runner b, runner c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of runner b, runner c yet. If they boot macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."
        )])
    }

    @Test func aConfigThatOnlyWarnedIsAnErrorOnceThePulledImagesTurnOutToBeMacOS() throws {
        let runners = ["a", "b", "c"].map { runner($0, source: "pulled-later") }
        #expect(issues(runners).map(\.severity) == [.warning])

        let directory = home.appendingPathComponent("vms/pulled-later")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try #"{"os":"darwin"}"#.write(to: directory.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)

        #expect(issues(runners).map(\.severity) == [.error])
    }

    @Test func exactlyTwoMacOSGuestsAndAnyNumberOfLinuxOnesAreFine() {
        #expect(issues([
            runner("a", source: "mac"),
            runner("b", source: "mac"),
            runner("c", source: "ubuntu"),
            runner("d", source: "mac", guest: "linux"),
            runner("e", source: "not-pulled", guest: "linux")
        ]).isEmpty)
    }

    @Test func onlyLeavesTheOtherVMsOut() {
        let runners = ["a", "b", "c"].map { runner($0, source: "mac") }
        #expect(issues(runners).map(\.severity) == [.error])
        #expect(issues(runners, only: ["a", "c"]).isEmpty)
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
        let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_full_config.yml").path)
        #expect(config.runners.first?.vm.guestOverride == .linux)
    }
}
