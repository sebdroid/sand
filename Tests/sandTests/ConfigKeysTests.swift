import Foundation
import Testing
import Yams
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigKeysTests {
    private let runner = """
    runners:
      - name: slot
        vm:
          source:
            type: local
            name: golden
        provisioner:
          type: script
          config:
            run: "true"
    """

    private func issues(_ yaml: String) throws -> [ConfigValidationIssue] {
        try Config.load(path: writeTempFile(contents: yaml).path).keyIssues
    }

    @Test func unknownTopLevelKeyWarnsWithTheClosestName() throws {
        let found = try issues(runner + "\ngihub: []\n")
        #expect(found == [.init(severity: .warning, message: "unknown key 'gihub'; did you mean 'github'?")])
    }

    @Test func topLevelKeysStartingWithXAreIgnored() throws {
        let yaml = """
        x-mac: &mac
          type: local
          name: golden
        runners:
          - name: slot
            vm:
              source: *mac
            provisioner:
              type: script
              config:
                run: "true"
        """
        #expect(try issues(yaml).isEmpty)
    }

    @Test func unknownKeyInARunnersEntryWarns() throws {
        let yaml = runner + "\n    stopafter: 1\n    bogus: true\n"
        #expect(try issues(yaml) == [
            .init(severity: .warning, message: "runner slot: unknown key 'stopafter'; did you mean 'stopAfter'?"),
            .init(severity: .warning, message: "runner slot: unknown key 'bogus'."),
        ])
    }

    @Test func keysBelowARunnersEntryStayUnchecked() throws {
        let yaml = runner.replacingOccurrences(of: "name: golden", with: "name: golden\n        refrsh: 1h")
        #expect(try issues(yaml).isEmpty)
    }

    @Test func unknownKeysInTheNewSectionsAreErrorsWithTheirPath() throws {
        let yaml = runner + """

        defaults:
          vm:
            hardwre: { ramGb: 8 }
          idleTimout: 5m
        runnerTypes:
          - name: macos-27
            vm:
              source: { type: oci, image: ghcr.io/acme/macos:27 }
              mounts:
                - { host: /tmp, mode: ro, nmae: tmp }
            maxRunner: 2
        github:
          - name: work
            appId: 42
            offer: [macos-27]
            overrides:
              - { runnerType: macos-27, warn: 1 }
          - serverUrl: https://example.ghe.com
            appid: 7
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "defaults: unknown key 'vm.hardwre'; did you mean 'vm.hardware'?"),
            .init(severity: .error, message: "defaults: unknown key 'idleTimout'; did you mean 'idleTimeout'?"),
            .init(severity: .error, message: "runnerType macos-27: unknown key 'vm.mounts[0].nmae'; did you mean 'vm.mounts[0].name'?"),
            .init(severity: .error, message: "runnerType macos-27: unknown key 'maxRunner'; did you mean 'maxRunners'?"),
            .init(severity: .error, message: "github work: unknown key 'offer'; did you mean 'offers'?"),
            .init(severity: .error, message: "github work: overrides[0] (macos-27): unknown key 'warn'; did you mean 'warm'?"),
            .init(severity: .error, message: "github example.ghe.com: unknown key 'appid'; did you mean 'appId'?"),
        ])
    }

    @Test func mergedAnchorKeysCountAsWritten() throws {
        let yaml = runner + """

        x-work: &work
          appId: 42
          privateKeyPath: ~/work.pem
        github:
          - <<: *work
            organizations: [ios]
        """
        #expect(try issues(yaml).isEmpty)
    }

    @Test func keysTheMappingSetsItselfHideTheMergedOnes() throws {
        let yaml = runner + """

        x-base: &base
          vm: { source: { type: oci, image: ghcr.io/acme/old:1 }, hardwre: { ramGb: 8 } }
          idleTimout: 5m
        runnerTypes:
          - <<: *base
            name: mac
            vm: { source: { type: oci, image: ghcr.io/acme/new:1 } }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "runnerType mac: unknown key 'idleTimout'; did you mean 'idleTimeout'?"),
        ])
    }

    @Test func validatorReportsKeyIssuesFirst() throws {
        let config = try Config.load(path: writeTempFile(contents: runner + "\ngithb: []\n").path)
        #expect(ConfigValidator().validate(config).first == .init(severity: .warning, message: "unknown key 'githb'; did you mean 'github'?"))
    }

    @Test func suggestionsNeedACloseName() {
        #expect(ConfigKeys.closest(to: "Runners", in: ConfigKeys.topLevel) == "runners")
        #expect(ConfigKeys.closest(to: "runnerType", in: ConfigKeys.topLevel) == "runnerTypes")
        #expect(ConfigKeys.closest(to: "vms", in: ["vm", "name"]) == nil)
        #expect(ConfigKeys.closest(to: "zzz", in: ConfigKeys.topLevel) == nil)
    }

    @Test func fixturesHaveNoUnknownKeys() throws {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
        for file in try FileManager.default.contentsOfDirectory(atPath: fixtures.path) where file.hasSuffix(".yml") {
            let contents = try String(contentsOf: fixtures.appendingPathComponent(file), encoding: .utf8)
            #expect(ConfigKeys.issues(yaml: contents).isEmpty, "\(file)")
        }
    }

    // sample_full_config.yml sets every vm and healthCheck key of a runners entry. Checking them as type keys
    // keeps the hand-written schema in step with the Codable types it mirrors.
    @Test func everyRunnerVMKeyOfTheFullFixtureIsATypeKey() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/sample_full_config.yml")
        let root = try #require(try Yams.compose(yaml: String(contentsOf: fixture, encoding: .utf8)))
        let entries = try #require(root["runners"]?.sequence)
        for entry in entries {
            let keys = ["vm", "healthCheck"].compactMap { key in entry[key].map { (Node(key), $0) } }
            let yaml = try Yams.serialize(node: Node([(Node("defaults"), Node(keys))]))
            #expect(ConfigKeys.issues(yaml: yaml).isEmpty, "\(entry["name"]?.string ?? "")")
        }
    }
}

@Suite(.removesTemporaryFolders)
struct PartialVMTests {
    private let oci = Config.VMSource(type: .oci, image: "ghcr.io/acme/macos:27", name: nil)

    @Test func eachKeyOfTheOverlayReplacesTheBaseKeyWhole() {
        let base = Config.PartialVM(
            hardware: Config.Hardware(ramGb: 8, cpuCores: 4, display: nil, audio: nil),
            mounts: [Config.DirectoryMount(hostPath: "/a", name: nil, mode: .ro)],
            cache: Config.Cache(hostPath: "/cache", name: nil),
            diskSizeGb: 80
        )
        let overlay = Config.PartialVM(
            source: oci,
            hardware: Config.Hardware(ramGb: 16, cpuCores: nil, display: nil, audio: nil),
            guest: "macos"
        )
        let vm = overlay.overlaid(on: base).resolved
        #expect(vm?.source.image == "ghcr.io/acme/macos:27")
        #expect(vm?.hardware?.ramGb == 16)
        #expect(vm?.hardware?.cpuCores == nil)
        #expect(vm?.mounts.map(\.hostPath) == ["/a"])
        #expect(vm?.cache?.hostPath == "/cache")
        #expect(vm?.diskSizeGb == 80)
        #expect(vm?.guest == "macos")
        #expect(vm?.run.noGraphics == true)
        #expect(vm?.ssh.user == "admin")
    }

    @Test func aVMNeedsASourceFromEitherSide() {
        let defaults = Config.PartialVM(source: oci)
        #expect(Config.PartialVM().resolved == nil)
        #expect(Config.PartialVM().overlaid(on: defaults).resolved?.source.image == "ghcr.io/acme/macos:27")
        #expect(Config.PartialVM(diskSizeGb: 50).overlaid(on: nil).resolved == nil)
    }
}
