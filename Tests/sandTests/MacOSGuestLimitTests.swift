import Foundation
import Testing
@testable import sand

final class MacOSGuestLimitTests {
    private let home: URL
    private let detector: GuestOSDetector

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("tart-home-\(UUID().uuidString)", isDirectory: true)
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

    private func warnings(_ runners: [Config.RunnerConfig]) -> [String] {
        ConfigValidator().validateMacOSGuests(Config(runners: runners), detector: detector).map(\.message)
    }

    @Test func warnsAndNamesTheEntriesWhenMoreThanTwoAreMacOS() {
        let messages = warnings([
            runner("a", source: "mac"),
            runner("b", source: "ubuntu"),
            runner("c", source: "mac"),
            runner("d", source: "ubuntu", guest: "macos")
        ])
        #expect(messages == ["runners a, c, d boot macOS guests, but a Mac runs at most 2 macOS VMs at a time; sand run boots 2 of them and the others wait for a free slot."])
    }

    @Test func twoMacOSEntriesAndAnyNumberOfOthersAreFine() {
        #expect(warnings([
            runner("a", source: "mac"),
            runner("b", source: "mac"),
            runner("c", source: "ubuntu"),
            runner("d", source: "ubuntu"),
            runner("e", source: "ubuntu")
        ]).isEmpty)
    }

    @Test func unknownAndOverriddenGuestsAreNotCounted() {
        #expect(warnings([
            runner("a", source: "mac"),
            runner("b", source: "mac"),
            runner("c", source: "not-pulled"),
            runner("d", source: "mac", guest: "linux")
        ]).isEmpty)
    }

    @Test func doctorReportsTheWarning() throws {
        let entries = ["a", "b", "c"].map { name in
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
        }
        let path = try writeTempFile(contents: "runners:\n" + entries.joined(separator: "\n"), suffix: ".yml").path
        let doctor = try Doctor.parse([])
        let issues = doctor.checkConfig(at: path, explicit: true)
        #expect(issues.contains { $0.severity == .warning && $0.message.hasPrefix("runners a, b, c boot macOS guests") })
    }

    @Test func fullFixtureSetsTheGuest() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let config = try Config.load(path: root.appendingPathComponent("fixtures/sample_full_config.yml").path)
        #expect(config.runners.first?.vm.guestOverride == .linux)
    }
}
