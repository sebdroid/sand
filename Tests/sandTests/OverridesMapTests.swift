import Foundation
import Testing
import Yams
@testable import sand

// overrides keyed by the runner type's name, and the older list form, which is still read with a notice.
@Suite(.removesTemporaryFolders)
struct OverridesMapTests {
    private typealias Place = Config.GitHubServer.Override.Place

    private static let listFixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures/sample_overrides_list_config.yml")

    private static let listNotice = "github work: overrides as a list is deprecated and still read; write overrides: { macos-xcode: [{ organizations: [my-org], warm: 1 }, { organizations: [other-org], repositories: [someone/tool], runnerGroup: macs, idleTimeout: 10m }], ubuntu: { runnerGroup: linux, labels: { add: [big] }, maxRunners: 2 } } in its place."

    private let key: String

    init() throws {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
    }

    private func path(_ yaml: String) throws -> String {
        try writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key).replacingOccurrences(of: "~/.config/sand/work-app.pem", with: key)).path
    }

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: path(yaml))
    }

    private func messages(_ yaml: String) throws -> [String] {
        ConfigValidator().validate(try load(yaml)).map(\.message)
    }

    private static let types = """
    runnerTypes:
      - { name: macos-xcode, vm: { source: { type: local, name: m }, guest: macos } }
      - { name: ubuntu, vm: { source: { type: local, name: u }, guest: linux }, maxRunners: 4 }

    """

    // A github entry named work for my-org and other-org, with what follows "overrides:" written as given.
    private static func config(_ overrides: String, types: String = OverridesMapTests.types) -> String {
        types + """
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 1
            privateKeyPath: KEY
            organizations: [my-org, other-org]
            overrides:\(overrides)

        """
    }

    // What a route serves with, every warm VM and how each on-demand route registers: all but the route's label.
    private static func served(_ config: Config) throws -> [String] {
        let routes = config.routes().map { route in
            [
                route.identity, route.targets.joined(separator: ","), "group \(route.runnerGroup ?? "-")", "labels \(route.resolvedLabels.joined(separator: ","))",
                "warm \(route.warm) each \(route.warmEach)", "max \(route.maxRunners.map(String.init) ?? "-")", "type \(route.typeMaxRunners.map(String.init) ?? "-")",
                "server \(route.serverMaxRunners.map(String.init) ?? "-")", "idle \(route.idleTimeout)", route.isOnDemand ? "on demand" : "warm only",
            ].joined(separator: " | ")
        }
        let warm = config.warmRouteRunners().map { runner in
            let github = runner.config.provisioner.github
            return "\(runner.vmName) route \(runner.routeIndex) \(github?.organization ?? "-") \(github?.repository ?? "-") group \(github?.runnerGroup ?? "-") \(github?.resolvedRegistration.rawValue ?? "-")"
        }
        let onDemand = try ScheduledRoute.routes(config: config).map { route in
            "route \(route.index) \(route.runnerConfig.provisioner.github?.resolvedRegistration.rawValue ?? "-")"
        }
        return routes + warm + onDemand
    }

    // The list's overrides replaced by the map its notice prints.
    private static func written(_ list: String, notice: String) throws -> String {
        let map = try #require(notice.components(separatedBy: "; write overrides: ").last?.components(separatedBy: " in its place.").first)
        let parts = list.components(separatedBy: "    overrides:\n")
        try #require(parts.count == 2)
        let rest = parts[1].components(separatedBy: "\n").drop { $0.hasPrefix("      ") }.joined(separator: "\n")
        return parts[0] + "    overrides: \(map)\n" + rest
    }

    // MARK: The same routes written both ways

    @Test func theListFixtureAndTheMapItsNoticePrintsGiveTheSameRoutes() throws {
        let listText = try String(contentsOf: Self.listFixture, encoding: .utf8)
        let list = try load(listText)
        #expect(list.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(list) == [.init(severity: .warning, message: Self.listNotice)])

        let mapText = try Self.written(listText, notice: Self.listNotice)
        #expect(mapText.contains("    overrides: { macos-xcode: [{ organizations: [my-org], warm: 1 }, "))
        let map = try load(mapText)
        #expect(map.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(map).isEmpty)

        #expect(try Self.served(list) == Self.served(map))
        #expect(list.routes().map(\.label) == ["github work: overrides[0] (macos-xcode)", "github work: overrides[2] (macos-xcode)", "github work: overrides[1] (ubuntu)"])
        #expect(map.routes().map(\.label) == ["github work: overrides.macos-xcode[0]", "github work: overrides.macos-xcode[1]", "github work: overrides.ubuntu"])
        #expect(map.warmRouteRunners().map(\.vmName) == ["macos-xcode-warm1"])
        #expect(map.github[0].overrides.map(\.place) == [Place.map(key: "macos-xcode", position: 0), Place.map(key: "macos-xcode", position: 1), Place.map(key: "ubuntu", position: nil)])
        #expect(list.github[0].overrides.map(\.place) == [Place.list(0), Place.list(1), Place.list(2)])

        let listIssues = ConfigValidator().validate(list)
        #expect(listIssues.filter { $0.severity == .error }.isEmpty, "\(listIssues)")
        #expect(listIssues == ConfigValidator().validate(map))
    }

    @Test func theOwnerExampleGivesTheSameRoutesWrittenEitherWay() throws {
        let list = try load(ownerExampleYAML)
        let notice = try #require(ConfigValidator.deprecationIssues(list).first?.message)
        #expect(notice == "github work: overrides as a list is deprecated and still read; write overrides: { macos-27: { runnerGroup: macos-27, labels: { add: [xcode-27] }, maxRunners: 1 }, macos-15: { organizations: [ios], warm: 1 } } in its place.")
        let map = try load(try Self.written(ownerExampleYAML, notice: notice))
        #expect(try Self.served(list) == Self.served(map))
        #expect(map.routes().filter { $0.source.override != nil }.map(\.label) == ["github work: overrides.macos-27", "github work: overrides.macos-15"])
    }

    // Warm VMs are numbered per type in route order, so entries under one key keep the numbers lines of the list had.
    @Test func severalLinesOfOneTypeKeepTheirWarmVMNamesAsAList() throws {
        let list = try load(Self.config("""

              - { runnerType: macos-xcode, organizations: [my-org], warm: 1 }
              - { runnerType: ubuntu, warm: 1, maxRunners: 2 }
              - { runnerType: macos-xcode, organizations: [other-org], warm: 1 }
        """))
        let map = try load(Self.config("""

              macos-xcode:
                - { organizations: [my-org], warm: 1 }
                - { organizations: [other-org], warm: 1 }
              ubuntu: { warm: 1, maxRunners: 2 }
        """))
        #expect(try Self.served(list) == Self.served(map))
        #expect(map.warmRouteRunners().map { "\($0.vmName) \($0.config.provisioner.github?.organization ?? "-")" } == [
            "macos-xcode-warm1 my-org", "macos-xcode-warm2 other-org", "ubuntu-warm1 my-org", "ubuntu-warm2 other-org",
        ])
    }

    // MARK: The map

    @Test func aListUnderATypeGivesEachOrganizationItsOwnSettings() throws {
        let config = try load(Self.config("""

              macos-xcode:
                - { organizations: [my-org], warm: 2 }
                - { organizations: [other-org], runnerGroup: other-macs }
        """))
        let routes = config.routes().filter { $0.name == "macos-xcode" }
        #expect(routes.map { "\($0.label) \($0.targets.joined(separator: ",")) warm \($0.warm) group \($0.runnerGroup ?? "-")" } == [
            "github work: overrides.macos-xcode[0] my-org warm 2 group -",
            "github work: overrides.macos-xcode[1] other-org warm 0 group other-macs",
        ])
        #expect(routes.map(\.isOnDemand) == [false, true])
        #expect(config.warmRouteRunners().map { "\($0.vmName) \($0.config.provisioner.github?.organization ?? "-")" } == ["macos-xcode-warm1 my-org", "macos-xcode-warm2 my-org"])
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
    }

    @Test func oneMapUnderATypeCoversEveryTargetOfItsEntry() throws {
        let config = try load(Self.config(" { macos-xcode: { warm: 1, labels: { add: [xcode] } } }"))
        let line = try #require(config.github[0].overrides.first)
        #expect(line.runnerType == "macos-xcode" && line.place == Place.map(key: "macos-xcode", position: nil) && !line.isListForm)
        #expect(line.warm == 1 && line.labels == LabelChange(add: ["xcode"]) && line.organizations == nil)
        let route = try #require(config.routes().first { $0.name == "macos-xcode" })
        #expect(route.label == "github work: overrides.macos-xcode")
        #expect(route.targets == ["my-org", "other-org"] && route.warm == 2 && route.warmEach == 1)
        #expect(route.resolvedLabels.contains("xcode"))
    }

    @Test func aQuotedKeyNamesATypeCalledTrue() throws {
        let types = """
        runnerTypes:
          - { name: "true", vm: { source: { type: local, name: m }, guest: linux }, maxRunners: 2 }

        """
        let config = try load(Self.config(" { \"true\": { warm: 1, maxRunners: 2 } }", types: types))
        #expect(config.github[0].overrides.map(\.runnerType) == ["true"])
        #expect(config.routes().map(\.label) == ["github work: overrides.true"])
        #expect(!ConfigValidator().validate(config).contains { $0.message.contains("overrides.true:") })
    }

    @Test func aKeyWithNothingUnderItListsNothing() throws {
        for value in ["", " []"] {
            let config = try load(Self.config("\n      macos-xcode:\(value)\n      ubuntu: { maxRunners: 2 }"))
            #expect(config.github[0].emptyOverrideKeys == ["macos-xcode"], "\(value)")
            #expect(config.github[0].overrides.map(\.runnerType) == ["ubuntu"])
            #expect(ConfigValidator().validate(config).filter { $0.message.contains(": overrides.") }.map(\.message) == [
                "github work: overrides.macos-xcode lists nothing, so it changes nothing.",
            ])
        }
    }

    @Test func theMapsMessagesNameTheEntryByItsKey() throws {
        let found = try messages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m } }, maxRunners: 1 }
          - { name: linux, vm: { source: { type: local, name: l }, guest: linux } }
          - { name: capped, vm: { source: { type: local, name: c }, guest: linux }, maxRunners: 2 }
        github:
          - name: work
            appId: 42
            privateKeyPath: KEY
            organizations: [ios, platform]
            repositories: [ios/app]
            offers: [mac, capped, linux]
            overrides:
              mac:
                - { warm: 1 }
                - { organizations: [ios], warm: 1, idleTimeout: 10m }
                - { organizations: [platform], warm: 2, maxRunners: 1 }
              capped:
                - { repositories: [ios/app], maxRunners: 3, runnerGroup: big }
                - { organizations: [], repositories: [] }
              linux: { organizations: [platform], warm: -1, maxRunners: 0, runnerGroup: " " }
        """)
        #expect(!found.contains { $0.hasPrefix("github work: overrides.mac[0]:") })
        #expect(found.contains("github work: overrides.mac[1]: ios is already covered by overrides.mac[0]; two entries for one type must not cover the same target."))
        #expect(found.contains("github work: overrides.mac[2]: maxRunners (1) must not be below warm (2)."))
        #expect(found.contains("github work: overrides.capped[0]: runnerGroup needs an organization in this entry; repository runners always register in the default group."))
        #expect(found.contains("github work: overrides.capped[1]: covers no target; list some of the server's organizations or repositories, or leave both out."))
        #expect(found.contains("github work: overrides.capped[0]: maxRunners (3) is above the type's maxRunners (2), which still applies."))
        #expect(found.contains("github work: overrides.mac[1]: idleTimeout has no effect, since this entry keeps 1 warm and boots none on demand."))
        #expect(found.contains("github work: overrides.linux: warm must be 0 or more."))
        #expect(found.contains("github work: overrides.linux: maxRunners must be greater than 0."))
        #expect(found.contains("github work: overrides.linux: runnerGroup must not be empty when set."))
        #expect(found.contains("runnerType mac: its routes keep 6 VMs warm, above its maxRunners (1). An overrides entry's warm counts once for each target it covers, so to keep only some targets warm, list only those in the entry."))
    }

    @Test func anEntryForSeveralTargetsNamesItsWarmVMsAndItsTokenRule() throws {
        let yaml = Self.config(" { ubuntu: ENTRY }")
        let entry = { (text: String) in try self.messages(yaml.replacingOccurrences(of: "ENTRY", with: text)).filter { $0.contains(": overrides.") } }
        #expect(try entry("{ warm: 1, maxRunners: 1 }") == [
            "github work: overrides.ubuntu: maxRunners (1) must not be below the 2 VMs this entry keeps warm, 1 for each of my-org and other-org.",
        ])
        #expect(try entry("{ registration: token }") == [
            "github work: overrides.ubuntu: registration: token needs every VM of this entry to be warm; set warm and leave maxRunners out or at warm, or use jit.",
        ])
        #expect(try entry("{ warm: 1, registration: token }") == [
            "github work: overrides.ubuntu: registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config.",
        ])
    }

    @Test func aKeyThatIsNoRunnerTypeSaysWhatToWrite() throws {
        #expect(try messages(Self.config(" { macos-xcdoe: { warm: 1 } }")).contains("github work: overrides.macos-xcdoe: unknown runner type; did you mean macos-xcode?"))
        #expect(try messages(Self.config(" { linux-box: [{ warm: 1 }, { warm: 2 }] }")).filter { $0.contains("unknown runner type") } == [
            "github work: overrides.linux-box: unknown runner type; known: macos-xcode, ubuntu.",
        ])
        #expect(try messages(Self.config(" { warm: null }")).contains(
            "github work: overrides.warm: warm is a setting, but each key under overrides is a runner type's name; write it in a map under the type, such as overrides: { <type>: { warm: ... } }."
        ))
    }

    @Test func twoKeysMustNotNameOneType() throws {
        let found = try messages(Self.config("""

              macos-xcode: { organizations: [my-org], warm: 1 }
              MACOS-XCODE: { organizations: [other-org], warm: 1 }
        """))
        #expect(found.contains("github work: overrides.MACOS-XCODE: names the same runner type as overrides.macos-xcode; keep one key for each type."))
    }

    // MARK: Mistakes the key check names

    @Test func aSettingWrittenStraightUnderOverridesSaysWhatToWrite() throws {
        let one = """
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: m }, guest: macos } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [my-org], overrides: OVERRIDES }
        """
        func found(_ overrides: String, in yaml: String) throws -> (config: Config, messages: [String]) {
            let config = try load(yaml.replacingOccurrences(of: "OVERRIDES", with: overrides))
            return (config, config.keyIssues.map(\.message))
        }
        let warm = try found("{ warm: 1 }", in: one)
        #expect(warm.messages == ["github work: overrides: warm is a setting, but each key under overrides is a runner type's name; write overrides: { macos-xcode: { warm: 1 } }."])
        #expect(warm.config.github[0].overrides.isEmpty && warm.config.keyIssues.allSatisfy { $0.severity == .error })
        #expect(ConfigValidator().validate(warm.config).filter { $0.severity == .error }.map(\.message) == warm.messages)

        #expect(try found("{ organizations: [my-org], warm: 1 }", in: one).messages == [
            "github work: overrides: organizations and warm are settings, but each key under overrides is a runner type's name; write overrides: { macos-xcode: { organizations: [my-org], warm: 1 } }.",
        ])
        #expect(try found("{ warm: 1 }", in: Self.config(" OVERRIDES")).messages == [
            "github work: overrides: warm is a setting, but each key under overrides is a runner type's name; write overrides: { <type>: { warm: 1 } }.",
        ])

        // A setting whose value is a map or a list of maps is no entry for a type of that name either.
        let labels = try found("{ labels: { add: [x] }, warm: 1 }", in: one)
        #expect(labels.messages == [
            "github work: overrides: labels and warm are settings, but each key under overrides is a runner type's name; write overrides: { macos-xcode: { labels: { add: [x] }, warm: 1 } }.",
        ])
        #expect(ConfigValidator().validate(labels.config).filter { $0.severity == .error }.map(\.message) == labels.messages)
        #expect(try found("{ labels: [{ add: [x] }] }", in: one).messages == [
            "github work: overrides: labels is a setting, but each key under overrides is a runner type's name; write overrides: { macos-xcode: { labels: [{ add: [x] }] } }.",
        ])
    }

    @Test func aListLineWrittenWithoutItsDashNamesItsTypeInTheMapToWrite() throws {
        let one = """
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: m }, guest: macos } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [my-org], overrides: { runnerType: macos-xcode, warm: 1 } }
        """
        let config = try load(one)
        #expect(config.keyIssues.map(\.message) == [
            "github work: overrides: warm is a setting, but each key under overrides is a runner type's name, which takes the place of runnerType; write overrides: { macos-xcode: { warm: 1 } }.",
        ])
        #expect(config.github[0].overrides.isEmpty)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message) == config.keyIssues.map(\.message))

        #expect(ConfigKeys.issues(yaml: Self.config("""

              runnerType: UBUNTU
              organizations: [my-org]
              maxRunners: 2
        """)).map(\.message) == [
            "github work: overrides: organizations and maxRunners are settings, but each key under overrides is a runner type's name, which takes the place of runnerType; write overrides: { ubuntu: { organizations: [my-org], maxRunners: 2 } }.",
        ])
        #expect(ConfigKeys.issues(yaml: Self.config(" { runnerType: macos-99 }")).map(\.message) == [
            "github work: overrides: each key under overrides is a runner type's name, which takes the place of runnerType; write overrides: { macos-99: {} }.",
        ])
        #expect(ConfigKeys.issues(yaml: Self.config(" { runnerType: macos-xcode, extraLabels: [big, xcode], warm: 1 }")).map(\.message) == [
            "github work: overrides: extraLabels and warm are settings, but each key under overrides is a runner type's name, which takes the place of runnerType; write overrides: { macos-xcode: { labels: { add: [big, xcode] }, warm: 1 } }.",
        ])
        #expect(ConfigKeys.issues(yaml: Self.config(" { runnerType: macos-xcode, labels: { add: [xcode], remove: [old] }, extraLabels: [big], warm: 1 }")).map(\.message) == [
            "github work: overrides: labels, extraLabels and warm are settings, but each key under overrides is a runner type's name, which takes the place of runnerType; write overrides: { macos-xcode: { labels: { add: [big, xcode], remove: [old] }, warm: 1 } }.",
        ])
    }

    @Test func movingAKeyOfTheMapInTheFileIsNoChange() throws {
        let first = try load(Self.config(" { macos-xcode: { warm: 1 }, ubuntu: [{ organizations: [my-org], maxRunners: 2 }, { organizations: [other-org], maxRunners: 1 }] }"))
        let moved = try load(Self.config(" { ubuntu: [{ organizations: [my-org], maxRunners: 2 }, { organizations: [other-org], maxRunners: 1 }], macos-xcode: { warm: 1 } }"))
        #expect(ConfigChange.between(old: first, new: moved).isEmpty)
        #expect(moved.github[0].overrides.map(\.place) == [Place.map(key: "macos-xcode", position: nil), Place.map(key: "ubuntu", position: 0), Place.map(key: "ubuntu", position: 1)])
    }

    @Test func aValueThatIsNoMapUnderAKeySaysWhatToWrite() throws {
        #expect(ConfigKeys.issues(yaml: Self.config(" { macos-xcode: 2 }")).map(\.message) == [
            "github work: overrides.macos-xcode: each key under overrides is a runner type's name, with a map of its settings under it, such as overrides: { macos-xcode: { warm: 1 } }.",
        ])
        #expect(ConfigKeys.issues(yaml: Self.config(" { macos-xcdoe: [warm, 1] }")).map(\.message) == [
            "github work: overrides.macos-xcdoe: each key under overrides is a runner type's name, with a map of its settings under it, and macos-xcdoe is none; did you mean macos-xcode?",
        ])
        #expect(try load(Self.config(" { macos-xcode: 2 }")).github[0].overrides.isEmpty)
    }

    // A type may be named like a setting: under overrides its name is always read as the type.
    @Test func aTypeNamedLikeASettingIsReadAsTheType() throws {
        let types = """
        runnerTypes:
          - { name: warm, vm: { source: { type: local, name: m }, guest: linux }, maxRunners: 2 }

        """
        #expect(ConfigKeys.issues(yaml: Self.config(" { warm: 1 }", types: types)).map(\.message) == [
            "github work: overrides.warm: each key under overrides is a runner type's name, with a map of its settings under it, so warm here is the runner type warm; write overrides: { warm: { warm: 1 } }.",
        ])
        let config = try load(Self.config(" { warm: { warm: 1, maxRunners: 2 } }", types: types))
        #expect(config.keyIssues.isEmpty)
        #expect(config.routes().map { "\($0.label) warm \($0.warm)" } == ["github work: overrides.warm warm 2"])
        #expect(!ConfigValidator().validate(config).contains { $0.message.contains("overrides.warm:") })
    }

    @Test func aKeyOfAnEntryIsCheckedUnderItsTypesName() throws {
        #expect(ConfigKeys.issues(yaml: Self.config(" { macos-xcode: { warn: 1 } }")).map(\.message) == [
            "github work: overrides.macos-xcode: unknown key 'warn'; did you mean 'warm'?",
        ])
        #expect(ConfigKeys.issues(yaml: Self.config(" { macos-xcode: [{ warm: 1 }, { organizations: [my-org], idleTimout: 2m }] }")).map(\.message) == [
            "github work: overrides.macos-xcode[1]: unknown key 'idleTimout'; did you mean 'idleTimeout'?",
        ])
        let named = ConfigKeys.issues(yaml: Self.config(" { macos-xcode: { runnerType: macos-xcode, warm: 1 } }"))
        #expect(named == [.init(severity: .error, message: "github work: overrides.macos-xcode: runnerType is the key this entry sits under; leave it out")])
        #expect(ConfigKeys.issues(yaml: Self.config(" { macos-xcode: { organizations: [my-org], repositories: [], runnerGroup: g, labels: { add: [y], remove: [z], name: false }, extraLabels: [x], warm: 1, maxRunners: 2, idleTimeout: 2m, registration: jit } }")).isEmpty)
    }

    // MARK: The list form's notice

    @Test func eachListFormEntryWarnsWithTheMapToWriteAndAMapEntryDoesNot() throws {
        let yaml = Self.types + """
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 1
            privateKeyPath: KEY
            organizations: [my-org]
            overrides:
              - { runnerType: MACOS-XCODE, warm: 1, registration: token }
          - name: dotcom
            appId: 2
            privateKeyPath: KEY
            organizations: [my-org]
            overrides:
              macos-xcode: { warm: 1 }
          - name: blank
            serverUrl: https://other.example.ghe.com
            appId: 3
            privateKeyPath: KEY
            organizations: [my-org]
            overrides:
              - { organizations: [my-org], warm: 1 }
          - name: empty
            serverUrl: https://third.example.ghe.com
            appId: 4
            privateKeyPath: KEY
            organizations: [my-org]
            overrides: []

        """
        let config = try load(yaml)
        #expect(ConfigValidator.deprecationIssues(config) == [
            .init(severity: .warning, message: "github work: overrides as a list is deprecated and still read; write overrides: { macos-xcode: { warm: 1, registration: token } } in its place."),
            .init(severity: .warning, message: "github blank: overrides as a list is deprecated and still read; once each line's runnerType names a type in runnerTypes, sand validate prints the map to write in its place."),
        ])
        #expect(config.keyIssues.isEmpty)
        #expect(ConfigValidator().validate(config).contains { $0.message == "github blank: overrides[0]: runnerType is required." })
        #expect(!ConfigValidator().validate(config).contains { $0.message.contains("deprecated") })
    }

    @Test func aListFormFileStillReloadsAndRunLogsOneLine() throws {
        let yaml = Self.config("""

              - { runnerType: macos-xcode, organizations: [my-org], warm: 1 }
          - name: dotcom
            appId: 2
            privateKeyPath: KEY
            organizations: [my-org]
            overrides: [{ runnerType: ubuntu, maxRunners: 2 }]
        """)
        let file = try path(yaml)
        let config = try Config.load(path: file)
        #expect(config.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(config).count == 2)
        #expect(ConfigValidator.deprecationIssues(config).allSatisfy { !ConfigKeys.namesAnUnknownKey($0.message) })

        guard case .valid = ReloadCheck.fileChecks(ConfigSnapshot(path: file, data: try Data(contentsOf: URL(fileURLWithPath: file))), only: [], validator: ConfigValidator()) else {
            Issue.record("a reload refused a config that writes overrides as a list")
            return
        }

        let warnings = try Run.check(config, path: file, only: [], validator: ConfigValidator()).map(\.message)
        #expect(warnings.filter { $0 == ConfigValidator.overridesListSummary }.count == 1)
        #expect(ConfigValidator.overridesListSummary == "the config uses overrides as a list, which is deprecated and still read; sand validate prints what to write in its place.")
        #expect(!warnings.contains { $0.contains("write overrides:") })
        #expect(try Run.check(try load(Self.config(" { macos-xcode: { organizations: [my-org], warm: 1 } }")), path: file, only: [], validator: ConfigValidator())
            .allSatisfy { $0.message != ConfigValidator.overridesListSummary })
    }

    @Test func validateAndDoctorPrintTheNotice() throws {
        let file = try path("host: { memory: unlimited }\n" + (try String(contentsOf: Self.listFixture, encoding: .utf8)))
        let config = try Config.load(path: file)
        let detector = GuestOSDetector(tartHome: try TemporaryFolders.make("tart"))
        let validate = try Validate.parse(["--host-memory-gb", "16", "--host-cores", "8"]).issues(config, path: file, detector: detector, diskReading: FakeDiskReading(freeBytes: 1 << 40))
        #expect(validate.filter { $0.message.contains("deprecated") } == [.init(severity: .warning, message: Self.listNotice)])
        let doctor = try Doctor.parse(["--config", file]).loadConfig(.given(file), facts: nil)
        #expect(doctor.issues.filter { $0.message.contains("deprecated") } == [.init(severity: .warning, message: Self.listNotice)])
    }

    // MARK: Changes between the forms

    @Test func writingAnEntryAsAMapIsAChangeToItsServer() throws {
        let list = try load(Self.config(" [{ runnerType: macos-xcode, warm: 1 }]"))
        let map = try load(Self.config(" { macos-xcode: { warm: 1 } }"))
        #expect(ConfigChange.between(old: list, new: map).summary == "servers changed work.")
        #expect(list.routes().map(\.identity) == map.routes().map(\.identity))
    }
}

struct FlowYAMLTests {
    @Test func wordsNumbersAndOddScalarsAreQuoted() {
        for plain in ["my-org", "macos-xcode", "someone/tool", "10m", "ubuntu-24.04", "Iv23liExampleWorkApp"] {
            #expect(FlowYAML.scalar(plain) == plain, "\(plain)")
        }
        let quoted = ["yes": "\"yes\"", "No": "\"No\"", "y": "\"y\"", "true": "\"true\"", "null": "\"null\"", "1": "\"1\"", "1e3": "\"1e3\"", "0x1F": "\"0x1F\"",
                      "1.5": "\"1.5\"", "2024-01-01": "\"2024-01-01\"", "a b": "\"a b\"", "x\"y": "\"x\\\"y\"", "~": "\"~\"", "": "\"\"", "-x": "\"-x\""]
        for (text, written) in quoted {
            #expect(FlowYAML.scalar(text) == written, "\(text)")
        }
    }

    @Test func listsAndMapsAreWrittenOnOneLine() throws {
        #expect(FlowYAML.map([]) == "{}")
        #expect(FlowYAML.list([]) == "[]")
        #expect(FlowYAML.map([("a", FlowYAML.list(["b", "c"])), ("d", "1")]) == "{ a: [b, c], d: 1 }")
        let node = try #require(try Yams.compose(yaml: "[my-org, 'x y', 1, { warm: 2 }]"))
        #expect(FlowYAML.node(node) == "[my-org, \"x y\", 1, { warm: 2 }]")
    }
}
