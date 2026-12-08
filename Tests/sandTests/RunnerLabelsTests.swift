import Foundation
import Testing
@testable import sand

@Suite struct RunnerLabelsTests {
    @Test func labelsStartWithWhatConfigShAddedForMacOS() {
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand"])
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "osx-x64")) == ["self-hosted", "macOS", "X64", "sand"])
    }

    @Test func labelsStartWithWhatConfigShAddedForLinux() {
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "linux-x64")) == ["self-hosted", "Linux", "X64", "sand"])
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "Linux", "ARM64", "sand"])
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "linux-arm")) == ["self-hosted", "Linux", "ARM", "sand"])
    }

    @Test func aPlatformPartItDoesNotKnowGivesNoLabel() {
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "win-x64")) == ["self-hosted", "X64", "sand"])
        #expect(RunnerLabels().resolved(RunnerFacts(platform: "osx")) == ["self-hosted", "macOS", "sand"])
    }

    @Test func extraLabelsFollowInOrder() {
        #expect(RunnerLabels(extraLabels: ["fast", "gpu"]).resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "fast", "gpu"])
    }

    @Test func extraLabelsAreSplitAndDeduplicatedLikeConfigShDid() {
        let labels = RunnerLabels(extraLabels: ["macos", "", "fast,,xl", "SAND", "Fast", "self-hosted"]).resolved(RunnerFacts(platform: "osx-arm64"))
        #expect(labels == ["self-hosted", "macOS", "ARM64", "sand", "fast", "xl"])
    }

    @Test func aMacOSRouteCarriesTheBuiltInsThenTheTypeThenItsExtras() {
        let labels = RunnerLabels(typeName: "mac", extraLabels: ["xcode", "office"])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office"])
    }

    @Test func aLinuxRouteCarriesTheBuiltInsThenTheTypeThenItsExtras() {
        let labels = RunnerLabels(typeName: "box", extraLabels: ["docker"])
        #expect(labels.resolved(.route(guest: .linux)) == ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"])
    }

    @Test func aRouteWhoseGuestSandCannotTellCountsAsMacOS() {
        let labels = RunnerLabels(typeName: "box", extraLabels: ["docker"])
        #expect(labels.resolved(.route(guest: nil)) == labels.resolved(.route(guest: .macos)))
        #expect(RunnerFacts.route(guest: nil) == RunnerFacts(os: .macos, architecture: "ARM64"))
    }

    @Test func aLabelThatRepeatsAnEarlierOneIgnoringCaseIsDroppedAndTheFirstSpellingStays() {
        let labels = RunnerLabels(typeName: "Fast", extraLabels: ["FAST", "Sand", "arm64", "MACOS", "linux", "Self-Hosted", "fast"])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "sand", "Fast", "linux"])
        #expect(labels.resolved(.route(guest: .linux)) == ["self-hosted", "Linux", "ARM64", "sand", "Fast", "MACOS"])
    }

    @Test func anExtraLabelsEntryWithCommasIsSeveralLabelsUntrimmed() {
        let labels = RunnerLabels(typeName: "mac", extraLabels: ["a,b", "c, d", ",", "e,"])
        #expect(labels.added == ["mac", "a", "b", "c", " d", "e"])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "a", "b", "c", " d", "e"])
    }

    @Test func builtInNamesAreEveryLabelARouteGetsWithoutConfig() {
        #expect(Set(RunnerLabels.builtInNames) == ["self-hosted", "macOS", "Linux", "ARM64", "sand"])
    }

    @Test func configShIsGivenSandThenTheAddedLabels() {
        let labels = RunnerLabels(typeName: "mac", extraLabels: ["fast", "SAND", "Fast"])
        #expect(labels.configShLabels == ["sand", "mac", "fast"])
        #expect(RunnerLabels().configShLabels == ["sand"])
    }

    @Test func anAddedLabelNamingTheRoutesOwnLabelsStaysOutWhenTheVMRunsAnotherSystem() {
        let labels = RunnerLabels(typeName: "box", extraLabels: ["macOS", "arm64", "self-hosted", "docker"], routeFacts: .route(guest: nil))
        #expect(labels.added == ["box", "docker"])
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"])
        #expect(labels.configShLabels == ["sand", "box", "docker"])
    }

    @Test func anAddedLabelNamingTheVMsSystemStaysInConfigShsListWhenTheRouteHadAnother() {
        let labels = RunnerLabels(typeName: "box", extraLabels: ["Linux"], routeFacts: .route(guest: .macos))
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "Linux", "ARM64", "sand", "box"])
        #expect(labels.configShLabels == ["sand", "box", "Linux"])
    }

    @Test func aTypeWhoseGuestSandCannotTellRegistersTodaysLabelsOnALinuxVM() throws {
        let config = try ConfigYAML.load("""
        runnerTypes:
          - name: box
            vm: { source: { type: local, name: box } }
            extraLabels: [macOS, docker]
          - name: macOS
            vm: { source: { type: local, name: other } }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [acme]
            overrides:
              - { runnerType: box, warm: 1 }
              - { runnerType: macOS, warm: 1 }
        """)
        let routes = config.routes()
        #expect(routes.map(\.resolvedLabels) == [
            ["self-hosted", "macOS", "ARM64", "sand", "box", "docker"],
            ["self-hosted", "macOS", "ARM64", "sand"],
        ])
        let github = try config.warmRouteRunners().map { try #require($0.config.provisioner.github) }
        #expect(github.map { $0.labels.resolved(RunnerFacts(platform: "linux-arm64")) } == [
            ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"],
            ["self-hosted", "Linux", "ARM64", "sand"],
        ])
        #expect(github.map { GitHubProvisioner().configureCommand(config: $0, host: .dotCom, runnerName: "r").components(separatedBy: "--labels ").last } == ["sand,box,docker", "sand"])
        let scheduled = try ScheduledRoute.routes(config: config)
        #expect(scheduled.map { $0.labels.resolved(RunnerFacts(platform: "linux-arm64")) } == [
            ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"],
            ["self-hosted", "Linux", "ARM64", "sand"],
        ])
    }

    @Test func aRoutesRegistrationConfigGivesTheRoutesLabels() throws {
        let config = try ConfigYAML.load("""
        defaults:
          extraLabels: [xcode, SAND]
        runnerTypes:
          - name: mac
            vm: { source: { type: local, name: golden } }
            extraLabels: ["big,Xcode", macOS]
          - name: box
            vm: { source: { type: local, name: box }, guest: linux }
            extraLabels: [linux, "a,b"]
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [acme]
            repositories: [acme/app]
            extraLabels: [MAC, office]
            overrides:
              - { runnerType: mac, repositories: [acme/app], extraLabels: [release], warm: 1 }
              - { runnerType: box, repositories: [acme/app], warm: 1, maxRunners: 2 }
        """)
        let routes = config.routes()
        #expect(routes.map(\.resolvedLabels) == [
            ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "big", "office"],
            ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "big", "office", "release"],
            ["self-hosted", "Linux", "ARM64", "sand", "box", "xcode", "a", "b", "MAC", "office"],
            ["self-hosted", "Linux", "ARM64", "sand", "box", "xcode", "a", "b", "MAC", "office"],
        ])

        let warm = config.warmRouteRunners()
        #expect(warm.map(\.routeIndex) == [1, 3])
        for runner in warm {
            let github = try #require(runner.config.provisioner.github)
            let platform = RunnerRoute.platform(runner.route.guest)
            #expect(github.labels.resolved(RunnerFacts(platform: platform)) == routes[runner.routeIndex].resolvedLabels)
            #expect(github.labels.configShLabels == ["sand"] + routes[runner.routeIndex].resolvedLabels.dropFirst(4))
        }

        let scheduled = try ScheduledRoute.routes(config: config)
        #expect(scheduled.map(\.index) == [0, 1, 2, 3])
        for route in scheduled {
            let github = try #require(route.runnerConfig.provisioner.github)
            let platform = RunnerRoute.platform(routes[route.index].guest)
            #expect(github.labels.resolved(RunnerFacts(platform: platform)) == routes[route.index].resolvedLabels)
            #expect(route.labels.resolved(RunnerFacts(platform: platform)) == routes[route.index].resolvedLabels)
        }
    }
}
