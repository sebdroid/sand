import Foundation
import Testing
@testable import sand

@Suite struct RunnerLabelsTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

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

    @Test func addedLabelsFollowInOrder() {
        #expect(RunnerLabels(changes: [LabelChange(add: ["fast", "gpu"])]).resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "fast", "gpu"])
    }

    @Test func extraLabelsAreSplitAndDeduplicatedLikeConfigShDid() {
        let change = LabelChange.level(extraLabels: ["macos", "", "fast,,xl", "SAND", "Fast", "self-hosted"], labels: nil)
        let labels = RunnerLabels(changes: [change].compactMap { $0 }).resolved(RunnerFacts(platform: "osx-arm64"))
        #expect(labels == ["self-hosted", "macOS", "ARM64", "sand", "fast", "xl"])
    }

    @Test func anExtraLabelsEntryWithCommasIsSeveralLabelsUntrimmed() {
        #expect(LabelChange.level(extraLabels: ["a,b", "c, d", ",", "e,"], labels: nil) == LabelChange(add: ["a", "b", "c", " d", "e"]))
        #expect(LabelChange.level(extraLabels: ["a"], labels: LabelChange(add: ["b"], remove: ["sand"], name: false)) == LabelChange(add: ["a", "b"], remove: ["sand"], name: false))
        #expect(LabelChange.level(extraLabels: nil, labels: LabelChange(add: ["b"])) == LabelChange(add: ["b"]))
        #expect(LabelChange.level(extraLabels: nil, labels: nil) == nil)
    }

    @Test func aMacOSRouteCarriesTheBuiltInsThenTheTypeThenItsAdds() {
        let labels = RunnerLabels(typeName: "mac", changes: [LabelChange(add: ["xcode", "office"])])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office"])
    }

    @Test func aLinuxRouteCarriesTheBuiltInsThenTheTypeThenItsAdds() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(add: ["docker"])])
        #expect(labels.resolved(.route(guest: .linux)) == ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"])
    }

    @Test func aRouteWhoseGuestSandCannotTellCountsAsMacOS() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(add: ["docker"])])
        #expect(labels.resolved(.route(guest: nil)) == labels.resolved(.route(guest: .macos)))
        #expect(RunnerFacts.route(guest: nil) == RunnerFacts(os: .macos, architecture: "ARM64"))
    }

    @Test func aRouteWaitingForItsPullCarriesEveryLabelButTheOS() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(add: ["docker", "macOS"])], routeFacts: .route(guest: nil))
        #expect(labels.resolved(.withoutOS) == ["self-hosted", "ARM64", "sand", "box", "docker"])
        #expect(RunnerFacts.withoutOS == RunnerFacts(os: nil, architecture: "ARM64"))
    }

    // Route preference counts what the config decides, so it is the same whatever the guest turns out to be, and one
    // less than the route's labels unless a level removes the OS label.
    @Test func theConfiguredCountLeavesOutTheOSLabel() {
        let guests: [GuestOS?] = [.macos, .linux, nil]
        for guest in guests {
            let labels = RunnerLabels(typeName: "mac", changes: [LabelChange(add: ["xcode"])], routeFacts: .route(guest: guest))
            #expect(labels.configuredCount == 5)
            #expect(labels.resolved(.route(guest: guest)).count == 6)
        }
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(name: false)], routeFacts: .route(guest: .macos)).configuredCount == 3)
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(remove: ["sand"])], routeFacts: .route(guest: .macos)).configuredCount == 3)
        let osRemoved = RunnerLabels(typeName: "mac", changes: [LabelChange(remove: ["macOS"])], routeFacts: .route(guest: .macos))
        #expect(osRemoved.configuredCount == 4)
        #expect(osRemoved.resolved(.route(guest: .macos)).count == 4)
    }

    @Test func aLabelThatRepeatsAnEarlierOneIgnoringCaseIsDroppedAndTheFirstSpellingStays() {
        let labels = RunnerLabels(typeName: "Fast", changes: [LabelChange(add: ["FAST", "Sand", "arm64", "MACOS", "linux", "Self-Hosted", "fast"])])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "sand", "Fast", "linux"])
        #expect(labels.resolved(.route(guest: .linux)) == ["self-hosted", "Linux", "ARM64", "sand", "Fast", "MACOS"])
    }

    @Test func builtInNamesAreEveryLabelARouteGetsWithoutConfig() {
        #expect(Set(RunnerLabels.builtInNames) == ["self-hosted", "macOS", "Linux", "ARM64", "sand"])
    }

    @Test func eachLevelRemovesBeforeItAddsAndALaterLevelAddsBack() {
        let labels = RunnerLabels(typeName: "mac", changes: [
            LabelChange(add: ["office"], remove: ["sand", "mac"]),
            LabelChange(add: ["dotcom"], remove: ["office"]),
            LabelChange(add: ["sand"]),
            LabelChange(add: ["mac", "office"]),
        ])
        #expect(labels.resolved(.route(guest: .macos)) == ["self-hosted", "macOS", "ARM64", "dotcom", "sand", "mac", "office"])
        #expect(RunnerLabels(changes: [LabelChange(add: ["fast"], remove: ["fast"])]).resolved(.route(guest: .macos)).last == "fast")
    }

    @Test func removeTakesWholeLabelsIgnoringCase() {
        let labels = RunnerLabels(typeName: "macos-xcode", changes: [LabelChange(add: ["xcode"], remove: ["SELF-HOSTED", "macos", "Mac", "xcode"])])
        #expect(labels.resolved(.route(guest: .macos)) == ["ARM64", "sand", "macos-xcode", "xcode"])
    }

    @Test func everyBuiltInLabelCanBeRemoved() {
        let labels = RunnerLabels(typeName: "mac", changes: [LabelChange(add: ["fast"], remove: ["self-hosted", "macOS", "Linux", "ARM64", "sand", "mac"])])
        #expect(labels.resolved(.route(guest: .macos)) == ["fast"])
        #expect(labels.resolved(.route(guest: .linux)) == ["fast"])
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(remove: ["self-hosted", "macOS", "ARM64", "sand"], name: false)]).resolved(.route(guest: .macos)).isEmpty)
    }

    @Test func theMostSpecificLevelThatSetsNameWins() {
        func labels(_ names: Bool?...) -> [String] {
            RunnerLabels(typeName: "mac", changes: names.map { LabelChange(name: $0) }).resolved(.route(guest: .macos))
        }
        let named = ["self-hosted", "macOS", "ARM64", "sand", "mac"]
        let unnamed = ["self-hosted", "macOS", "ARM64", "sand"]
        #expect(labels() == named)
        #expect(labels(false) == unnamed)
        #expect(labels(false, nil, nil) == unnamed)
        #expect(labels(false, true) == named)
        #expect(labels(true, false) == unnamed)
        #expect(labels(false, nil, true, nil) == named)
        #expect(labels(nil, nil, nil, false) == unnamed)
        #expect(RunnerLabels(typeName: "mac", changes: [LabelChange(name: false), LabelChange(add: ["mac"])]).resolved(.route(guest: .macos)) == named)
    }

    @Test func anAddedLabelNamingTheRoutesOwnLabelsStandsForTheVMsWhenTheVMRunsAnotherSystem() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(add: ["macOS", "arm64", "self-hosted", "docker"])], routeFacts: .route(guest: nil))
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"])
        #expect(labels.resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "box", "docker"])
    }

    @Test func anAddedLabelThatPutsBackTheRoutesOSGivesTheVMsOwn() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(remove: ["macOS"]), LabelChange(add: ["macOS"])], routeFacts: .route(guest: nil))
        #expect(labels.resolved(.route(guest: nil)) == ["self-hosted", "ARM64", "sand", "box", "macOS"])
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "ARM64", "sand", "box", "Linux"])
    }

    // A route whose guest sand cannot tell shows no OS label once remove takes it, and its VM registers with none either.
    @Test func removingTheRoutesOSLabelRemovesTheVMsOwn() {
        let removed = RunnerLabels(typeName: "box", changes: [LabelChange(remove: ["MACOS", "arm64"])], routeFacts: .route(guest: nil))
        #expect(removed.resolved(.route(guest: nil)) == ["self-hosted", "sand", "box"])
        #expect(removed.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "sand", "box"])
        #expect(removed.resolved(RunnerFacts(platform: "linux-x64")) == ["self-hosted", "sand", "box"])
        let linux = RunnerLabels(typeName: "box", changes: [LabelChange(remove: ["Linux"])], routeFacts: .route(guest: nil))
        #expect(linux.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "ARM64", "sand", "box"])
        #expect(linux.resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "box"])
    }

    @Test func anAddedLabelNamingTheVMsSystemStaysWhenTheRouteHadAnother() {
        let labels = RunnerLabels(typeName: "box", changes: [LabelChange(add: ["Linux"])], routeFacts: .route(guest: .macos))
        #expect(labels.resolved(RunnerFacts(platform: "linux-arm64")) == ["self-hosted", "Linux", "ARM64", "sand", "box"])
        #expect(labels.resolved(RunnerFacts(platform: "osx-arm64")) == ["self-hosted", "macOS", "ARM64", "sand", "box", "Linux"])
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
        let linux = github.map { $0.labels.resolved(RunnerFacts(platform: "linux-arm64")) }
        #expect(linux == [
            ["self-hosted", "Linux", "ARM64", "sand", "box", "docker"],
            ["self-hosted", "Linux", "ARM64", "sand"],
        ])
        #expect(zip(github, linux).map { GitHubProvisioner().configureCommand(config: $0, host: .dotCom, runnerName: "r", labels: $1).components(separatedBy: " --replace ").last } == [
            "--no-default-labels --labels 'self-hosted,Linux,ARM64,sand,box,docker'",
            "--no-default-labels --labels 'self-hosted,Linux,ARM64,sand'",
        ])
        let scheduled = try ScheduledRoute.routes(config: config)
        #expect(scheduled.map { $0.labels.resolved(RunnerFacts(platform: "linux-arm64")) } == linux)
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
            labels: { add: [linux, a, b], remove: [office], name: false }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [acme]
            repositories: [acme/app]
            extraLabels: [MAC, office]
            overrides:
              - { runnerType: mac, repositories: [acme/app], extraLabels: [release], warm: 1 }
              - { runnerType: box, repositories: [acme/app], labels: { add: [box] }, warm: 1, maxRunners: 2 }
        """)
        let routes = config.routes()
        #expect(routes.map(\.resolvedLabels) == [
            ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office", "big"],
            ["self-hosted", "macOS", "ARM64", "sand", "mac", "xcode", "office", "big", "release"],
            ["self-hosted", "Linux", "ARM64", "sand", "xcode", "MAC", "a", "b"],
            ["self-hosted", "Linux", "ARM64", "sand", "xcode", "MAC", "a", "b", "box"],
        ])

        let warm = config.warmRouteRunners()
        #expect(warm.map(\.routeIndex) == [1, 3])
        for runner in warm {
            let github = try #require(runner.config.provisioner.github)
            let labels = github.labels.resolved(RunnerFacts(platform: RunnerRoute.platform(runner.route.guest)))
            #expect(labels == routes[runner.routeIndex].resolvedLabels)
            #expect(GitHubProvisioner().configureCommand(config: github, host: .dotCom, runnerName: "r", labels: labels).hasSuffix(" --no-default-labels --labels '\(labels.joined(separator: ","))'"))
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

    // The type is more specific than its github entry, so its name: true keeps the name that the entry's remove takes
    // from the entry's other types.
    @Test func aTypesNameTrueOutweighsItsEntrysRemoveForTheRouteAndBothRegistrations() throws {
        let config = try ConfigYAML.load("""
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: true } }
          - { name: macos-plain, vm: { source: { type: local, name: plain }, guest: macos } }
        github:
          - appId: 1
            privateKeyPath: /k.pem
            organizations: [my-org]
            labels: { add: [office], remove: [macos-xcode, macos-plain] }
            overrides:
              - { runnerType: macos-xcode, warm: 1 }
        """)
        let xcode = ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27", "office"]
        let plain = ["self-hosted", "macOS", "ARM64", "sand", "macos-27", "office"]
        let booted = RunnerFacts(platform: "osx-arm64", system: "27.1")
        #expect(config.routes().map(\.resolvedLabels) == [xcode.filter { $0 != "macos-27" }, plain.filter { $0 != "macos-27" }])
        #expect(config.routes().map(\.labels.configuredCount) == [5, 4])
        #expect(try config.warmRouteRunners().map { try #require($0.config.provisioner.github).labels.resolved(booted) } == [xcode])
        #expect(try ScheduledRoute.routes(config: config).map { $0.labels.resolved(booted) } == [xcode, plain])
    }

    // The labels as sand worked them out before a switch outweighed a less specific level's remove.
    private static func earlier(_ labels: RunnerLabels, _ facts: RunnerFacts) -> [String] {
        func forVM(_ label: String, _ facts: RunnerFacts) -> String? {
            guard let route = labels.routeFacts else {
                return label
            }
            if route.osLabel?.lowercased() == label.lowercased() {
                return facts.osLabel
            }
            if route.architecture?.lowercased() == label.lowercased() {
                return facts.architecture
            }
            return label
        }
        func resolve(_ facts: RunnerFacts, version: Bool) -> [String] {
            let keepsName = labels.changes.last { $0.name != nil }?.name ?? true
            var list = facts.defaultLabels + ["sand"] + (keepsName ? [labels.typeName].compactMap { $0.flatMap { forVM($0, facts) } } : [])
            list += version ? [facts.version].compactMap { $0 } : []
            for change in labels.changes {
                let removed = Set((change.remove ?? []).flatMap { [$0, forVM($0, facts)].compactMap { $0?.lowercased() } })
                list.removeAll { removed.contains($0.lowercased()) }
                list += (change.add ?? []).compactMap { forVM($0, facts) }
            }
            var seen = Set<String>()
            return list.filter { seen.insert($0.lowercased()).inserted }
        }
        let versionOn = labels.changes.last { $0.version != nil }?.version ?? true
        let room = GuestOS.allCases.allSatisfy { resolve(.route(guest: $0), version: false).count < ConfigValidator.maxLabels }
        return resolve(facts, version: versionOn && room)
    }

    // No fixture removes the name or the version at or below a level that switches it on, so every route and both kinds
    // of registration get the labels they got before, in the same order.
    @Test func everyFixtureGetsTheLabelsItGotBefore() throws {
        let manager = FileManager.default
        let top = try manager.contentsOfDirectory(at: Self.fixtures, includingPropertiesForKeys: nil)
        let moving = try manager.contentsOfDirectory(at: Self.fixtures.appendingPathComponent("moving-from-runners"), includingPropertiesForKeys: nil)
        let facts: [RunnerFacts] = [
            .withoutOS, .route(guest: nil), .route(guest: .linux),
            RunnerFacts(platform: "osx-arm64", system: "27.1"), RunnerFacts(platform: "linux-arm64", system: "ubuntu 24.04"),
        ]
        var compared = 0
        for file in (top + moving).filter({ $0.pathExtension == "yml" }).sorted(by: { $0.path < $1.path }) {
            guard let config = try? Config.load(path: file.path) else {
                continue
            }
            let routes = config.routes().map(\.labels)
            let guests = routes.flatMap { labels in GuestOS.allCases.map { labels.forRoute(guest: $0) } }
            let warm = config.warmRouteRunners().compactMap { $0.config.provisioner.github?.labels }
            let scheduled = ((try? ScheduledRoute.routes(config: config)) ?? []).map(\.labels)
            for labels in routes + guests + warm + scheduled {
                for fact in facts {
                    #expect(labels.resolved(fact) == Self.earlier(labels, fact), "\(file.lastPathComponent) \(labels.typeName ?? "-") \(fact)")
                    compared += 1
                }
            }
        }
        #expect(compared > 100)
    }
}

// labels at each level of a config: defaults, a github entry, a runner type and an overrides entry.
@Suite struct LabelLevelsTests {
    // One type on one entry for acme and other, with an overrides entry for acme; the labels of the route for other,
    // then of the overrides entry's route for acme.
    private static func labels(defaults: String = "", entry: String = "", type: String = "", line: String = "") throws -> [[String]] {
        let config = try ConfigYAML.load(
            (defaults.isEmpty ? "" : "defaults: { \(defaults) }\n") + """
            runnerTypes:
              - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }\(type.isEmpty ? "" : ", \(type)") }
            github:
              - { appId: 1, privateKeyPath: /k.pem, organizations: [acme, other]\(entry.isEmpty ? "" : ", \(entry)"), overrides: { mac: { organizations: [acme]\(line.isEmpty ? "" : ", \(line)") } } }
            """
        )
        #expect(config.routes().map(\.targets) == [["other"], ["acme"]])
        return config.routes().map(\.resolvedLabels)
    }

    private static let base = ["self-hosted", "macOS", "ARM64", "sand", "mac"]

    @Test func eachLevelAlone() throws {
        #expect(try Self.labels() == [Self.base, Self.base])
        let defaults = ["self-hosted", "macOS", "ARM64", "mac", "d"]
        #expect(try Self.labels(defaults: "labels: { add: [d], remove: [sand] }") == [defaults, defaults])
        let entry = ["macOS", "ARM64", "sand", "mac", "e"]
        #expect(try Self.labels(entry: "labels: { add: [e], remove: [self-hosted] }") == [entry, entry])
        let type = ["self-hosted", "macOS", "sand", "mac", "t"]
        #expect(try Self.labels(type: "labels: { add: [t], remove: [ARM64] }") == [type, type])
        #expect(try Self.labels(line: "labels: { add: [o], remove: [macOS] }") == [Self.base, ["self-hosted", "ARM64", "sand", "mac", "o"]])
    }

    @Test func allFourTogetherInTheOrderDefaultsEntryTypeOverride() throws {
        let labels = try Self.labels(
            defaults: "labels: { add: [d], remove: [sand] }",
            entry: "labels: { add: [e], remove: [d] }",
            type: "labels: { add: [t, sand] }",
            line: "labels: { add: [o], remove: [e] }"
        )
        #expect(labels == [
            ["self-hosted", "macOS", "ARM64", "mac", "e", "t", "sand"],
            ["self-hosted", "macOS", "ARM64", "mac", "t", "sand", "o"],
        ])
    }

    @Test func aLaterLevelAddsBackWhatAnEarlierOneRemoved() throws {
        #expect(try Self.labels(defaults: "labels: { remove: [self-hosted, mac] }", line: "labels: { add: [self-hosted, mac] }") == [
            ["macOS", "ARM64", "sand"],
            ["macOS", "ARM64", "sand", "self-hosted", "mac"],
        ])
        #expect(try Self.labels(entry: "labels: { add: [fast] }", type: "labels: { remove: [FAST] }", line: "labels: { add: [Fast] }") == [
            Self.base,
            Self.base + ["Fast"],
        ])
    }

    @Test func nameFalseAtEachLevel() throws {
        let off = ["self-hosted", "macOS", "ARM64", "sand"]
        #expect(try Self.labels(defaults: "labels: { name: false }") == [off, off])
        #expect(try Self.labels(entry: "labels: { name: false }") == [off, off])
        #expect(try Self.labels(type: "labels: { name: false }") == [off, off])
        #expect(try Self.labels(line: "labels: { name: false }") == [Self.base, off])
    }

    @Test func theMostSpecificNameWins() throws {
        let off = ["self-hosted", "macOS", "ARM64", "sand"]
        #expect(try Self.labels(defaults: "labels: { name: false }", type: "labels: { name: true }") == [Self.base, Self.base])
        #expect(try Self.labels(entry: "labels: { name: true }", type: "labels: { name: false }") == [off, off])
        #expect(try Self.labels(defaults: "labels: { name: true }", entry: "labels: { name: false }") == [off, off])
        #expect(try Self.labels(type: "labels: { name: false }", line: "labels: { name: true }") == [off, Self.base])
        #expect(try Self.labels(type: "labels: { name: false }", line: "labels: { add: [mac] }") == [off, Self.base])
    }

    // A switch is its level's own word on the name, so it outweighs a less specific level's remove, and the name comes
    // back in its place after sand.
    @Test func aNameSwitchOutweighsALessSpecificLevelsRemove() throws {
        let off = ["self-hosted", "macOS", "ARM64", "sand"]
        #expect(try Self.labels(entry: "labels: { add: [e], remove: [mac] }", type: "labels: { name: true }") == [Self.base + ["e"], Self.base + ["e"]])
        #expect(try Self.labels(type: "labels: { name: true }", line: "labels: { remove: [mac] }") == [Self.base, off])
        #expect(try Self.labels(entry: "labels: { name: false }", type: "labels: { add: [mac] }") == [Self.base, Self.base])
        #expect(try Self.labels(entry: "labels: { add: [mac] }", type: "labels: { name: false }") == [Self.base, Self.base])
        #expect(try Self.labels(type: "labels: { remove: [mac], name: true }") == [Self.base, Self.base])
    }

    @Test func extraLabelsIsStillReadAtEachLevelAsItsAdd() throws {
        #expect(try Self.labels(defaults: "extraLabels: [d]", entry: "extraLabels: [e]", type: "extraLabels: [\"t,u\", \" v\"]", line: "extraLabels: [o]") == [
            Self.base + ["d", "e", "t", "u", " v"],
            Self.base + ["d", "e", "t", "u", " v", "o"],
        ])
    }

    // Before labels, a type's extraLabels came before its github entry's; the levels now take the order of every
    // other setting, so the same labels are printed in another order and the first spelling of two can change.
    @Test func theEntrysLabelsNowComeBeforeTheTypes() throws {
        #expect(try Self.labels(entry: "extraLabels: [office, FAST]", type: "extraLabels: [fast, xcode]") == [
            Self.base + ["office", "FAST", "xcode"],
            Self.base + ["office", "FAST", "xcode"],
        ])
    }

    @Test func theNameSwitchChangesNoNameOtherThanTheLabel() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: false }, maxRunners: 2 }
          - { name: mac2, vm: { source: { type: local, name: golden }, guest: macos }, maxRunners: 2 }
        github:
          - { name: work, appId: 1, privateKeyPath: /k.pem, organizations: [acme], overrides: { mac: { warm: 1 } } }
        """
        let named = try ConfigYAML.load(yaml.replacingOccurrences(of: ", labels: { name: false }", with: ""))
        let unnamed = try ConfigYAML.load(yaml)
        #expect(unnamed.routes()[0].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand"])
        #expect(named.routes()[0].resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "mac"])
        for config in [named, unnamed] {
            #expect(config.routes().map(\.name) == ["mac", "mac2"])
            #expect(config.routes().map(\.identity) == ["work, mac, organization acme", "work, mac2, organization acme"])
            #expect(config.routes().map(\.label) == ["github work: overrides.mac", "github work: mac2"])
            #expect(config.warmRouteRunners().map(\.vmName) == ["mac-warm1"])
            #expect(config.warmRouteRunners().map { $0.config.provisioner.github?.runnerName } == ["mac"])
            let scheduled = try ScheduledRoute.routes(config: config, only: ["mac"])
            #expect(scheduled.map(\.served) == [true, false])
            #expect(scheduled.map(\.typeName) == ["mac", "mac2"])
            #expect(scheduled.map(\.parkUnit) == [.runnerType(named: "mac"), .runnerType(named: "mac2")])
            #expect(scheduled.map(\.listenUnit) == [.route(typeNamed: "mac", server: "work"), .route(typeNamed: "mac2", server: "work")])
        }
    }
}
