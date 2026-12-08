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
        #expect(routes[0].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office", "big"])
        #expect(routes[1].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office", "big", "release"])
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

    private static func warmSummary(_ config: Config) -> [String] {
        config.warmRouteRunners().map { warm in
            guard let github = warm.config.provisioner.github else {
                return "\(warm.vmName) -"
            }
            let target = github.repository.map { "\(github.organization)/\($0)" } ?? github.organization
            return "\(warm.vmName) \(target) \(github.runnerGroup ?? "-")"
        }
    }

    @Test func aTypesWarmAndGroupApplyToEveryTarget() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, maxRunners: 3, warm: 1, runnerGroup: type-group }
          - { name: box, vm: { source: { type: local, name: other } }, warm: 1 }
        github:
          - { name: one, appId: 1, privateKeyPath: /k.pem, organizations: [ios, platform], runnerGroup: server-group, offers: [mac] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, organizations: [acme], offers: [mac] }
          - { name: three, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, repositories: [acme/app, acme/web], offers: [box] }
        """)
        let routes = config.routes()
        #expect(routes.map { "\($0.server) \($0.targetsText) warm=\($0.warm) each=\($0.warmEach) max=\($0.maxRunners.map(String.init) ?? "-")" } == [
            "one ios, platform (group type-group) warm=2 each=1 max=2",
            "two acme (group type-group) warm=1 each=1 max=1",
            "three acme/app, acme/web warm=2 each=1 max=2",
        ])
        #expect(Self.warmSummary(config) == [
            "mac-warm1 ios type-group",
            "mac-warm2 platform type-group",
            "mac-warm3 acme type-group",
            "box-warm1 acme/app -",
            "box-warm2 acme/web -",
        ])
        #expect(config.warmRouteRunners().map(\.routeIndex) == [0, 0, 1, 2, 2])
    }

    // Numbers run per type over the whole file, in route order and then target order, whichever place sets warm.
    @Test func warmVMsAreNumberedPerTypeAcrossRoutesAndTargets() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, runnerGroup: macos }
        github:
          - name: one
            appId: 1
            privateKeyPath: /k.pem
            organizations: [ios, platform, tools]
            repositories: [someone/app]
            overrides: [{ runnerType: mac, organizations: [platform], warm: 2 }]
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, repositories: [acme/web] }
        """)
        #expect(Self.warmSummary(config) == [
            "mac-warm1 ios macos",
            "mac-warm2 tools macos",
            "mac-warm3 someone/app -",
            "mac-warm4 platform macos",
            "mac-warm5 platform macos",
            "mac-warm6 acme/web -",
        ])
        #expect(config.warmRouteRunners().map(\.routeIndex) == [0, 0, 0, 1, 1, 2])
    }

    @Test func twoEntriesOnOneOrganizationEachKeepTheTypesWarm() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1 }
          - { name: box, vm: { source: { type: local, name: other } } }
        github:
          - { name: one, appId: 1, privateKeyPath: /k.pem, organizations: [acme] }
          - { name: two, appId: 1, privateKeyPath: /k.pem, organizations: [ACME], offers: [mac] }
          - { name: three, appId: 1, privateKeyPath: /k.pem, repositories: [acme/app], offers: [box] }
        """)
        #expect(config.offeringEntries(ofType: 0) == [0, 1])
        #expect(config.offeringEntries(ofType: 1) == [0, 2])
        #expect(config.routes().filter { $0.name == "mac" }.map(\.warm) == [1, 1])
        #expect(Self.warmSummary(config) == ["mac-warm1 acme -", "mac-warm2 ACME -"])
    }

    // A route that takes the type's warm boots on demand only into what the type's one cap leaves.
    @Test func aTypesWarmTakesWhatTheTypesCapLeaves() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1MAX }
        github:
          - { name: one, appId: 1, privateKeyPath: /k.pem, organizations: [acme, tools], overrides: [{ runnerType: mac, organizations: [tools], warm: 2 }] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: /k.pem, organizations: [ios] }
        """
        func caps(_ max: String) throws -> [String] {
            try load(yaml.replacingOccurrences(of: "MAX", with: max)).routes().map {
                "\($0.targets.joined(separator: ",")) \($0.maxRunners.map(String.init) ?? "-") \($0.isOnDemand ? "on demand" : "warm only")"
            }
        }
        #expect(try caps("") == ["acme 1 warm only", "tools 2 warm only", "ios 1 warm only"])
        #expect(try caps(", maxRunners: 4") == ["acme 1 warm only", "tools 2 warm only", "ios 1 warm only"])
        #expect(try caps(", maxRunners: 6") == ["acme 3 on demand", "tools 2 warm only", "ios 3 on demand"])
    }

    // Moving warm from a line for one organization to a type that two take gives each its own VM. The name that was
    // warm for other-org now registers in my-org, and its records still name other-org, so the next start removes the
    // old runner there; no boot delay carries over, since the two routes become one.
    @Test func movingWarmFromALineToTheTypeGivesEachTargetItsOwnVM() throws {
        let before = """
        runnerTypes:
          - name: macos-xcode
            vm: { source: { type: local, name: golden }, guest: macos }
            maxRunners: 2

        github:
          - name: work
            serverUrl: https://example.ghe.com
            clientId: Iv23liExampleWorkApp
            privateKeyPath: /k.pem
            organizations: [my-org, other-org]
            overrides:
              - { runnerType: macos-xcode, organizations: [other-org], warm: 1, maxRunners: 2 }
        """
        let after = """
        runnerTypes:
          - name: macos-xcode
            vm: { source: { type: local, name: golden }, guest: macos }
            maxRunners: 2
            warm: 1

        github:
          - name: work
            serverUrl: https://example.ghe.com
            clientId: Iv23liExampleWorkApp
            privateKeyPath: /k.pem
            organizations: [my-org, other-org]
        """
        let old = try load(before)
        let new = try load(after)
        #expect(Self.warmSummary(old) == ["macos-xcode-warm1 other-org -"])
        #expect(Self.warmSummary(new) == ["macos-xcode-warm1 my-org -", "macos-xcode-warm2 other-org -"])
        #expect(old.routes().map(\.identity) == [
            "work, macos-xcode, organization my-org",
            "work, macos-xcode, organization other-org",
        ])
        #expect(new.routes().map(\.identity) == ["work, macos-xcode, organization my-org, organization other-org"])
        let route = try #require(new.routes().first)
        #expect(route.warm == 2 && route.maxRunners == 2 && !route.isOnDemand)
        #expect(ConfigChange.between(old: old, new: new).summary == "runner types changed macos-xcode. servers changed work.")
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
