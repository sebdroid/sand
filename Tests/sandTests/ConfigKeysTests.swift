import Foundation
import Testing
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

    @Test func keysBelowARunnersEntryWarnWithTheirPath() throws {
        let yaml = """
        runners:
          - name: slot
            vm:
              source: { type: local, name: golden, refrsh: 1h }
              hardware: { ramGB: 8 }
            provisioner:
              type: script
              config: { run: "true", rnu: x }
            healthCheck: { command: "true", intervl: 5 }
          - name: hub
            vm: { source: { type: local, name: golden } }
            provisioner:
              type: github
              config: { appId: 1, organization: ios, privateKeyPath: /k.pem, runnerName: hub, runnerGrup: ci }
        """
        #expect(try issues(yaml) == [
            .init(severity: .warning, message: "runner slot: unknown key 'vm.source.refrsh'; did you mean 'vm.source.refresh'?"),
            .init(severity: .warning, message: "runner slot: unknown key 'vm.hardware.ramGB'; did you mean 'vm.hardware.ramGb'?"),
            .init(severity: .warning, message: "runner slot: unknown key 'provisioner.config.rnu'; did you mean 'provisioner.config.run'?"),
            .init(severity: .warning, message: "runner slot: unknown key 'healthCheck.intervl'; did you mean 'healthCheck.interval'?"),
            .init(severity: .warning, message: "runner hub: unknown key 'provisioner.config.runnerGrup'; did you mean 'provisioner.config.runnerGroup'?"),
        ])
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

    @Test func aRunnerTypesRunnerNameIsAKnownKey() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, runnerName: ec2-1-mac, vm: { source: { type: local, name: golden } } }
          - { name: box, runnername: ec2-1-box, vm: { source: { type: local, name: golden } } }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "runnerType box: unknown key 'runnername'; did you mean 'runnerName'?"),
        ])
    }

    @Test func anOverridesLinesRegistrationIsAKnownKey() throws {
        let yaml = """
        github:
          - name: work
            appId: 42
            overrides:
              - { runnerType: mac, warm: 1, registration: token }
              - { runnerType: box, warm: 1, registraton: token }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "github work: overrides[1] (box): unknown key 'registraton'; did you mean 'registration'?"),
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

    @Test func theRunnerCacheKeysAreKnownAndTheShareKeysAreRetiredEverywhere() throws {
        let yaml = """
        host:
          caches: { runner: /tmp/sand-cache }
        defaults:
          vm: { runnerCache: copy, cache: { shareLayout: copy } }
        runnerTypes:
          - name: ubuntu
            vm: { source: { type: local, name: ubuntu }, runnerCache: false }
        runners:
          - name: slot
            vm:
              source: { type: local, name: golden }
              runnerCach: linked
              cache: { host: /tmp/sand-cache, share: true }
            provisioner: { type: script, config: { run: "true" } }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "defaults: vm.cache.shareLayout is gone: links is now vm.runnerCache: linked; mixed and copy were removed"),
            .init(severity: .warning, message: "runner slot: unknown key 'vm.runnerCach'; did you mean 'vm.runnerCache'?"),
            .init(severity: .error, message: "runner slot: vm.cache.share is now vm.runnerCache: linked (the default) or copy"),
        ])
        #expect(try issues("host: { caches: { runners: /tmp/c } }") == [
            .init(severity: .error, message: "unknown key 'host.caches.runners'; did you mean 'host.caches.runner'?")
        ])
    }

    @Test func parkKeysAreKnownWhereAccepted() throws {
        let found = try issues("""
            defaults:
              parkAfter: 3
              parkFor: reload
            runnerTypes:
              - name: box
                vm: { source: { type: local, name: golden } }
                parkAfter: never
                parkFor: 30m
            github:
              - name: work
                appId: 1
                privateKeyPath: /k.pem
                organizations: [acme]
                parkFor: 1h
                overrides:
                  - { runnerType: box, parkAfter: 2 }
            script:
              - { name: agent, runnerType: box, run: agent start, parkAfter: 5 }
            runners:
              - name: slot
                vm: { source: { type: local, name: golden } }
                provisioner: { type: script, config: { run: "true" } }
                parkAfter: 4
                parkFor: 2h
            """)

        #expect(found == [
            .init(severity: .error, message: "github work: unknown key 'parkFor'."),
            .init(severity: .error, message: "github work: overrides[0] (box): unknown key 'parkAfter'."),
            .init(severity: .error, message: "script agent: unknown key 'parkAfter'."),
        ])
    }
}

@Suite(.removesTemporaryFolders)
struct PartialVMTests {
    private let oci = Config.VMSource(type: .oci, image: "ghcr.io/acme/macos:27", name: nil)

    @Test func eachKeyOfTheOverlayReplacesTheBaseKeyWhole() {
        let base = Config.PartialVM(
            hardware: Config.Hardware(ramGb: 8, cpuCores: 4, display: nil, audio: nil),
            mounts: [Config.DirectoryMount(hostPath: "/a", name: nil, mode: .ro)],
            runnerCache: .copy, runnerCacheFolder: "/cache",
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
        #expect(vm?.runnerCache == .copy)
        #expect(vm?.runnerCacheFolder == "/cache")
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
