import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ConfigKeysTests {
    private let minimal = "script: []\n"

    private func issues(_ yaml: String) throws -> [ConfigValidationIssue] {
        try Config.load(path: writeTempFile(contents: yaml).path).keyIssues
    }

    @Test func unknownTopLevelKeyWarnsWithTheClosestName() throws {
        let found = try issues(minimal + "\ngihub: []\n")
        #expect(found == [.init(severity: .warning, message: "unknown key 'gihub'; did you mean 'github'?")])
    }

    @Test func topLevelKeysStartingWithXAreIgnored() throws {
        let yaml = """
        x-mac: &mac
          type: local
          name: golden
        runnerTypes:
          - name: box
            vm:
              source: *mac
        script:
          - { name: slot, runnerType: box, run: "true" }
        """
        #expect(try issues(yaml).isEmpty)
    }

    @Test func unknownKeysInTheNewSectionsAreErrorsWithTheirPath() throws {
        let yaml = minimal + """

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

    @Test func aRunnerTypeTakesWarmAndRunnerGroupButDefaultsDoesNot() throws {
        let yaml = """
        defaults:
          warm: 1
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, runnerGroup: macos }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "defaults: warm is set per runner type; write it on each type that keeps VMs warm."),
        ])
    }

    private static func placed(defaults: String = "", type: String = "", server: String = "", entry: String = "", line: String = "") -> String {
        """
        defaults: { idleTimeout: 5m\(defaults) }
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: golden } }\(type) }
        github:
          - { name: work, appId: 1, privateKeyPath: /k.pem, organizations: [my-org]\(server), overrides: { macos-xcode: { warm: 1\(entry) } } }
          - { name: older, appId: 2, privateKeyPath: /k.pem, organizations: [my-org], overrides: [{ runnerType: macos-xcode, warm: 1\(line) }] }
        """
    }

    private static let sampleValues = [
        "warm": "1", "runnerGroup": "macos", "maxRunners": "2", "registration": "token", "stopAfter": "3",
        "organizations": "[my-org]", "repositories": "[my-org/app]", "offers": "[macos-xcode]", "idleTimeout": "10m",
        "vm": "{ guest: macos }", "preRun": "\"true\"", "postRun": "\"true\"", "healthCheck": "{ command: \"true\" }",
        "parkAfter": "2", "parkFor": "1h", "runnerName": "mac-1", "pollInterval": "1m",
    ]

    @Test func eachMisplacedKeySaysWhereItGoes() throws {
        let typeSettings = [
            "vm": "vm belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "preRun": "preRun belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "postRun": "postRun belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "healthCheck": "healthCheck belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "parkAfter": "parkAfter belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "parkFor": "parkFor belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "stopAfter": "stopAfter belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
            "runnerName": "runnerName belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another.",
        ]
        let underOverrides = typeSettings.merging([
            "offers": "offers is about the whole server; write it on the github entry itself.",
            "pollInterval": "pollInterval is about the whole server; write it on the github entry itself.",
        ]) { _, new in new }

        let defaults = [
            "warm": "warm is set per runner type; write it on each type that keeps VMs warm.",
            "runnerGroup": "runnerGroup belongs to one server's organizations; write it on a github entry, a runner type or under overrides.<type>.",
            "maxRunners": "maxRunners caps one runner type, one github entry or one overrides entry; write it there.",
            "registration": "registration is set per github entry; write it on the entry, or under its overrides.<type> for one type there.",
            "stopAfter": "stopAfter counts the runs of one runner type; write it on the type.",
        ]
        let type = [
            "registration": "registration is set per github entry; write it on the entry, or under its overrides.<type> for one type there.",
            "organizations": "organizations is set on a github entry, which says where its types are offered; write it there.",
            "repositories": "repositories is set on a github entry, which says where its types are offered; write it there.",
            "offers": "offers is set on a github entry, which says where its types are offered; write it there.",
        ]
        let server = typeSettings.merging([
            "warm": "warm is set per runner type; write it on the type, or under overrides.<type> for this entry.",
            "idleTimeout": "idleTimeout is how long a runner type's VMs wait idle; write it on the type, in defaults, or under overrides.<type> for this entry.",
        ]) { _, new in new }

        #expect(ConfigKeys.issues(yaml: Self.placed()).isEmpty)
        let places: [(label: String, messages: [String: String], yaml: (String) -> String)] = [
            ("defaults", defaults, { Self.placed(defaults: $0) }),
            ("runnerType macos-xcode", type, { Self.placed(type: $0) }),
            ("github work", server, { Self.placed(server: $0) }),
            ("github work: overrides.macos-xcode", underOverrides, { Self.placed(entry: $0) }),
            ("github older: overrides[0] (macos-xcode)", underOverrides, { Self.placed(line: $0) }),
        ]
        for place in places {
            for (key, message) in place.messages {
                let value = try #require(Self.sampleValues[key])
                #expect(
                    ConfigKeys.issues(yaml: place.yaml(", \(key): \(value)")) == [.init(severity: .error, message: "\(place.label): \(message)")],
                    "\(place.label) \(key)"
                )
            }
        }
    }

    @Test func aMisplacedKeyGetsOneMessageAndIsNeverSuggested() throws {
        let config = try Config.load(path: writeTempFile(contents: Self.placed(defaults: ", warm: 1", server: ", parkFor: 1h")).path)
        let found = ConfigValidator().validate(config).filter { $0.message.hasPrefix("defaults:") || $0.message.contains("parkFor") || $0.message.contains("unknown key") }
        #expect(found == [
            .init(severity: .error, message: "defaults: warm is set per runner type; write it on each type that keeps VMs warm."),
            .init(severity: .error, message: "github work: parkFor belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another."),
        ])

        #expect(ConfigKeys.issues(yaml: Self.placed(defaults: ", wram: 1", type: ", registraton: token", entry: ", polInterval: 1m")) == [
            .init(severity: .error, message: "defaults: unknown key 'wram'."),
            .init(severity: .error, message: "runnerType macos-xcode: unknown key 'registraton'."),
            .init(severity: .error, message: "github work: overrides.macos-xcode: unknown key 'polInterval'."),
        ])
        #expect(ConfigKeys.issues(yaml: Self.placed(entry: ", runnertype: x")) == [
            .init(severity: .error, message: "github work: overrides.macos-xcode: unknown key 'runnertype'."),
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
        let yaml = minimal + """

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
        let yaml = minimal + """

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
        let config = try Config.load(path: writeTempFile(contents: minimal + "\ngithb: []\n").path)
        #expect(ConfigValidator().validate(config).first == .init(severity: .warning, message: "unknown key 'githb'; did you mean 'github'?"))
    }

    @Test func suggestionsNeedACloseName() {
        #expect(ConfigKeys.closest(to: "Script", in: ConfigKeys.topLevel) == "script")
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
          - name: slot
            vm:
              source: { type: local, name: golden }
              runnerCach: linked
              cache: { host: /tmp/sand-cache, share: true }
        """
        #expect(try issues(yaml) == [
            .init(severity: .error, message: "defaults: vm.cache.shareLayout is gone: links is now vm.runnerCache: linked; mixed and copy were removed"),
            .init(severity: .error, message: "runnerType slot: unknown key 'vm.runnerCach'; did you mean 'vm.runnerCache'?"),
            .init(severity: .error, message: "runnerType slot: vm.cache.share is now vm.runnerCache: linked (the default) or copy"),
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
            """)

        #expect(found == [
            .init(severity: .error, message: "github work: parkFor belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another."),
            .init(severity: .error, message: "github work: overrides[0] (box): parkAfter belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another."),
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
