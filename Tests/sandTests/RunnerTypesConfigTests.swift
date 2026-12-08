import Foundation
import Testing
@testable import sand

let ownerExampleYAML = """
host:
  caches: { runner: ~/.cache/sand/actions-runner }

defaults:
  vm:
    hardware: { ramGb: 8, cpuCores: 4 }
    runnerCache: copy
  healthCheck:
    command: pgrep -fl /Users/admin/actions-runner/run.sh

runnerTypes:
  - name: macos-27
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
  - name: macos-26
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-tahoe-xcode:latest } }
  - name: macos-15
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-sequoia-xcode:latest } }
  - name: ubuntu
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest }, guest: linux }
    maxRunners: 4
  - name: linter
    vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest } }

github:
  - appId: 111111
    privateKeyPath: ~/.config/sand/dotcom.pem
    organizations: [my-org]
    repositories: [someone/tool]
    offers: [macos-27, macos-26, ubuntu]
  - name: work
    serverUrl: https://example.ghe.com
    appId: 42
    privateKeyPath: ~/.config/sand/work.pem
    organizations: [ios, platform]
    runnerGroup: macos
    pollInterval: 15s
    overrides:
      - { runnerType: macos-27, runnerGroup: macos-27, extraLabels: [xcode-27], maxRunners: 1 }
      - { runnerType: macos-15, organizations: [ios], warm: 1 }

script:
  - { name: lint, runnerType: linter, run: ./lint.sh }
"""

@Suite(.removesTemporaryFolders)
struct RunnerTypesConfigTests {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    @Test func ownerExampleDecodesEverySection() throws {
        let config = try load(ownerExampleYAML)
        #expect(config.keyIssues.isEmpty)
        #expect(config.runnerTypes.map(\.name) == ["macos-27", "macos-26", "macos-15", "ubuntu", "linter"])
        #expect(config.github.map(\.resolvedName) == ["github.com", "work"])
        #expect(config.github[0].privateKeyPath == "\(home)/.config/sand/dotcom.pem")
        #expect(config.github[0].offers == ["macos-27", "macos-26", "ubuntu"])
        #expect(config.github[1].overrides.map(\.runnerType) == ["macos-27", "macos-15"])
        #expect(config.github[1].overrides[1].warm == 1)
        #expect(config.host?.caches?.runner == "\(home)/.cache/sand/actions-runner")
        #expect(config.defaults?.vm?.runnerCache == .copy)
        #expect(config.pollInterval(for: config.github[0]) == "30s")
        #expect(config.pollInterval(for: config.github[1]) == "15s")
        #expect(config.script.map(\.name) == ["lint"])
    }

    @Test func typesTakeWhatTheyLeaveOutFromDefaults() throws {
        let types = try load(ownerExampleYAML).resolvedRunnerTypes
        #expect(types[0].vm?.source.image == "ghcr.io/cirruslabs/macos-27-xcode:latest")
        #expect(types[0].vm?.hardware?.ramGb == 8)
        #expect(types[0].vm?.runnerCacheFolder == "\(home)/.cache/sand/actions-runner")
        #expect(types[0].vm?.runnerCache == .copy)
        #expect(types[0].healthCheck?.command == "pgrep -fl /Users/admin/actions-runner/run.sh")
        #expect(types[0].idleTimeout == "5m")
        #expect(types[3].vm?.guest == "linux")
        #expect(types[3].maxRunners == 4)
    }

    @Test func aTypeSettingWinsOverDefaultsAndDefaultsWinOverTheBuiltIn() throws {
        let types = try load("""
        defaults:
          preRun: echo defaults
          postRun: echo defaults
          healthCheck: { command: pgrep defaults }
          idleTimeout: 10m
        runnerTypes:
          - name: own
            vm: { source: { type: local, name: golden } }
            preRun: echo own
            postRun: echo own
            healthCheck: { command: pgrep own }
            idleTimeout: 2m
          - name: some
            vm: { source: { type: local, name: golden } }
            postRun: echo some
        github:
          - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
        """).resolvedRunnerTypes
        #expect(types.map(\.preRun) == ["echo own", "echo defaults"])
        #expect(types.map(\.postRun) == ["echo own", "echo some"])
        #expect(types.map(\.healthCheck?.command) == ["pgrep own", "pgrep defaults"])
        #expect(types.map(\.idleTimeout) == ["2m", "10m"])
    }

    @Test func overridesLinesMatchTheServersTargetsIgnoringCase() throws {
        let routes = try load("""
        runnerTypes:
          - { name: box, vm: { source: { type: local, name: golden } } }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [acme, other]
            repositories: [acme/app]
            overrides:
              - { runnerType: box, organizations: [Acme], repositories: [ACME/App], warm: 0 }
        """).routes()
        #expect(routes.map(\.targets) == [["other"], ["Acme", "ACME/App"]])
    }

    @Test func ownerExampleResolvesToOneRoutePerTypeServerAndTargetSet() throws {
        let routes = try load(ownerExampleYAML).routes()
        let summary = routes.map { route in
            "\(route.server) \(route.name) \(route.targets.joined(separator: ",")) group=\(route.runnerGroup ?? "-") warm=\(route.warm) max=\(route.maxRunners.map(String.init) ?? "-")"
        }
        #expect(summary == [
            "github.com macos-27 my-org,someone/tool group=- warm=0 max=-",
            "github.com macos-26 my-org,someone/tool group=- warm=0 max=-",
            "github.com ubuntu my-org,someone/tool group=- warm=0 max=-",
            "work macos-27 ios,platform group=macos-27 warm=0 max=1",
            "work macos-26 ios,platform group=macos warm=0 max=-",
            "work macos-15 platform group=macos warm=0 max=-",
            "work macos-15 ios group=macos warm=1 max=1",
            "work ubuntu ios,platform group=macos warm=0 max=-",
        ])
        #expect(routes[3].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "macos-27", "xcode-27"])
        #expect(routes[3].label == "github work: overrides[0] (macos-27)")
        #expect(routes[2].resolvedLabels == ["self-hosted", "Linux", "ARM64", "sand", "ubuntu"])
        #expect(routes[2].typeMaxRunners == 4)
        #expect(routes[2].label == "github github.com: ubuntu")
        #expect(routes.filter { !$0.isOnDemand }.map(\.label) == ["github work: overrides[1] (macos-15)"])
    }

    @Test func labelsJoinEveryLevelAndDropDuplicatesIgnoringCase() throws {
        let yaml = """
        defaults:
          extraLabels: [xcode, SAND]
          idleTimeout: 10m
        runnerTypes:
          - name: mac
            vm: { source: { type: local, name: golden } }
            extraLabels: ["big,Xcode"]
            idleTimeout: 7m
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [acme]
            repositories: [acme/app]
            extraLabels: [MAC, office]
            maxRunners: 3
            overrides:
              - { runnerType: MAC, repositories: [acme/app], extraLabels: [release], idleTimeout: 3m }
        """
        let routes = try load(yaml).routes()
        #expect(routes.map(\.targets) == [["acme"], ["acme/app"]])
        #expect(routes[0].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "big", "office"])
        #expect(routes[1].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "big", "office", "release"])
        #expect(routes.map(\.idleTimeout) == ["7m", "3m"])
        #expect(routes.map(\.serverMaxRunners) == [3, 3])
    }

    @Test func aGuestFromTheDetectorSetsTheOSLabel() throws {
        let yaml = """
        runnerTypes:
          - name: box
            vm: { source: { type: local, name: golden } }
        github:
          - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
        """
        let routes = try load(yaml).routes { _ in .linux }
        #expect(routes.first?.resolvedLabels == ["self-hosted", "Linux", "ARM64", "sand", "box"])
        #expect(routes.first?.guest == .linux)
    }

    @Test func aConfigWithoutRunnerTypesServesNothing() throws {
        let typesOnly = try load("""
        runnerTypes:
          - { name: box, vm: { source: { type: local, name: golden } } }
        github:
          - { appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
        """)
        #expect(!ConfigValidator().validate(typesOnly).contains { $0.message == ConfigValidator.servesNothing })

        for yaml in ["pollInterval: 1m\n", "script: []\n"] {
            let config = try load(yaml)
            #expect(ConfigValidator().validate(config) == [.init(severity: .error, message: "the config serves nothing: define runnerTypes, and the github or script entries that use them.")])
        }
    }

    @Test func runnerNameNamesTheRunnersOfEveryRouteAndLeavesTheLabelAlone() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, runnerName: ec2-1-mac, vm: { source: { type: local, name: golden } } }
          - { name: box, vm: { source: { type: local, name: other } } }
        github:
          - name: one
            appId: 1
            privateKeyPath: /k.pem
            organizations: [ios]
            overrides: [{ runnerType: mac, warm: 1 }]
          - name: two
            serverUrl: https://example.ghe.com
            appId: 2
            privateKeyPath: /k2.pem
            organizations: [platform]
        """)

        #expect(config.resolvedRunnerTypes.map(\.runnerName) == ["ec2-1-mac", "box"])
        let warm = try #require(config.warmRouteRunners().first)
        #expect(warm.vmName == "mac-warm1")
        #expect(warm.config.provisioner.github?.runnerName == "ec2-1-mac")
        let scheduled = try ScheduledRoute.routes(config: config)
        #expect(scheduled.map(\.typeName) == ["mac", "box", "mac", "box"])
        #expect(scheduled.map(\.nameBase) == ["ec2-1-mac", "box", "ec2-1-mac", "box"])
        #expect(scheduled.map { $0.runnerConfig.provisioner.github?.runnerName } == ["ec2-1-mac", "box", "ec2-1-mac", "box"])
        #expect(config.routes().allSatisfy { $0.resolvedLabels.contains($0.name) && !$0.resolvedLabels.contains("ec2-1-mac") })
    }

    private static let oneTarget = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures/sample_runner_types_one_target.yml")

    @Test func aTypesWarmKeepsItsOneTargetWarm() throws {
        let config = try Config.load(path: Self.oneTarget.path)
        #expect(config.keyIssues.isEmpty)
        #expect(config.runnerTypes[0].warm == 1)
        #expect(config.runnerTypes[0].runnerGroup == "macos")

        let routes = config.routes()
        #expect(routes.count == 1)
        let route = try #require(routes.first)
        #expect(route.label == "github example.ghe.com: macos-xcode")
        #expect(route.organizations == ["my-org"])
        #expect(route.runnerGroup == "macos")
        #expect(route.warm == 1 && route.warmFromType)
        #expect(route.maxRunners == 2 && route.typeMaxRunners == 2)
        #expect(route.isOnDemand)

        let warm = config.warmRouteRunners()
        #expect(warm.map(\.vmName) == ["macos-xcode-warm1"])
        #expect(warm.first?.config.provisioner.github?.runnerGroup == "macos")
        #expect(warm.first?.config.provisioner.github?.organization == "my-org")
        #expect(try ScheduledRoute.routes(config: config).map(\.runnerGroup) == ["macos"])
    }

    @Test func aTypesWarmAloneKeepsEveryVMWarm() throws {
        let route = try #require(try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 2 }
        github:
          - { appId: 1, privateKeyPath: /k.pem, repositories: [acme/app] }
        """).routes().first)
        #expect(route.warm == 2 && route.maxRunners == 2 && route.typeMaxRunners == nil)
        #expect(!route.isOnDemand)
        #expect(route.repositories == ["acme/app"] && route.runnerGroup == nil)
    }

    @Test func aLinesWarmWinsOverTheTypes() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 2, maxRunners: 3 }
        github:
          - { appId: 1, privateKeyPath: /k.pem, organizations: [acme], overrides: [LINE] }
        """
        let ownWarm = try #require(try load(yaml.replacingOccurrences(of: "LINE", with: "{ runnerType: mac, warm: 1 }")).routes().first)
        #expect(ownWarm.warm == 1 && !ownWarm.warmFromType && ownWarm.maxRunners == 1 && ownWarm.typeMaxRunners == 3)
        #expect(!ownWarm.isOnDemand)

        let noWarm = try #require(try load(yaml.replacingOccurrences(of: "LINE", with: "{ runnerType: mac, warm: 0 }")).routes().first)
        #expect(noWarm.warm == 0 && !noWarm.warmFromType && noWarm.maxRunners == nil)

        let capOnly = try #require(try load(yaml.replacingOccurrences(of: "LINE", with: "{ runnerType: mac, maxRunners: 4 }")).routes().first)
        #expect(capOnly.label == "github github.com: overrides[0] (mac)")
        #expect(capOnly.warm == 2 && capOnly.warmFromType && capOnly.maxRunners == 4)
    }

    @Test func aLineRunnerGroupWinsOverTheTypesAndTheTypesOverTheServers() throws {
        let routes = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, runnerGroup: type-group }
          - { name: box, vm: { source: { type: local, name: other } } }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [ios, platform]
            repositories: [someone/tool]
            runnerGroup: server-group
            overrides:
              - { runnerType: mac, organizations: [ios], runnerGroup: line-group }
              - { runnerType: mac, repositories: [someone/tool] }
        """).routes()
        let summary = routes.map { "\($0.name) \($0.targets.joined(separator: ",")) \($0.runnerGroup ?? "-")" }
        #expect(summary == [
            "mac platform type-group",
            "mac ios line-group",
            "mac someone/tool -",
            "box ios,platform,someone/tool server-group",
        ])
    }

    @Test func aTypeKeyThatDoesNotApplyLeavesRoutesAsToday() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, maxRunners: 3KEYS }
          - { name: box, vm: { source: { type: local, name: other } }KEYS }
        github:
          - { name: one, appId: 1, privateKeyPath: /k.pem, organizations: [ios, platform], runnerGroup: server-group, offers: [mac] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, organizations: [acme], offers: [mac] }
          - { name: three, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, repositories: [acme/app, acme/web], offers: [box] }
        """
        let plain = try load(yaml.replacingOccurrences(of: "KEYS", with: ""))
        let keyed = try load(yaml.replacingOccurrences(of: "KEYS", with: ", warm: 1, runnerGroup: type-group"))
        #expect(keyed.runnerTypes.map(\.warm) == [1, 1])
        #expect(keyed.routes() == plain.routes())
        #expect(keyed.warmRouteRunners().isEmpty)
    }

    @Test func reachCountsTwoEntriesOnOneOrganizationTwice() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1 }
          - { name: box, vm: { source: { type: local, name: other } } }
        github:
          - { name: one, appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
          - { name: two, appId: 1, privateKeyPath: /k.pem, organizations: [ACME], offers: [mac] }
          - { name: three, appId: 1, privateKeyPath: /k.pem, repositories: [acme/app], offers: [box] }
        """)
        let mac = config.reach(ofType: 0)
        #expect(mac.entries == [0, 1])
        #expect(mac.targets == [
            Config.TypeReach.Target(entry: 0, kind: .organization, name: "acme"),
            Config.TypeReach.Target(entry: 1, kind: .organization, name: "ACME"),
        ])
        #expect(!mac.takesWarm && !mac.takesRunnerGroup)
        #expect(config.routes().filter { $0.name == "mac" }.map(\.warm) == [0, 0])

        let box = config.reach(ofType: 1)
        #expect(box.entries == [0, 2])
        #expect(box.targets.map(\.kind) == [SharedTarget.Kind.organization, .repository])
    }

    @Test func aLinesRegistrationReplacesTheEntrysForItsVMs() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } } }
          - { name: box, vm: { source: { type: local, name: other } } }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [ios, platform]
            overrides:
              - { runnerType: mac, organizations: [ios], warm: 1, registration: token }
              - { runnerType: mac, organizations: [platform], warm: 1 }
              - { runnerType: box, registration: jit }
        """)

        #expect(config.warmRouteRunners().map { $0.config.provisioner.github?.registration } == [.token, nil])
        #expect(try ScheduledRoute.routes(config: config).map { $0.runnerConfig.provisioner.github?.registration } == [.token, nil, .jit])
    }
}
