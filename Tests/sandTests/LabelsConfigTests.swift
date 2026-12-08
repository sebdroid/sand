import Foundation
import Testing
@testable import sand

// labels as sand validate, sand doctor and sand run check them, and extraLabels, which is still read with a notice.
@Suite(.removesTemporaryFolders)
struct LabelsConfigTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private static let extraLabelsNotices = [
        "defaults: extraLabels is deprecated and still read; write labels: { add: [office] } in its place.",
        "runnerType macos-xcode: extraLabels is deprecated and still read; write labels: { add: [xcode, big, fast] } in its place.",
        "github work: extraLabels is deprecated and still read; write labels: { add: [work] } in its place.",
        "github work: overrides.macos-xcode: extraLabels is deprecated and still read; write labels: { add: [release] } in its place.",
    ]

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

    private static func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
    }

    // The extra labels fixture with each extraLabels line written as its notice says, in file order.
    private static func followingTheNotices(_ text: String) throws -> String {
        var lines = text.components(separatedBy: "\n")
        let written = lines.indices.filter { lines[$0].contains("extraLabels: [") }
        #expect(written.count == extraLabelsNotices.count)
        for (index, notice) in zip(written, extraLabelsNotices) {
            let value = try #require(notice.components(separatedBy: "write labels: ").last?.components(separatedBy: " in its place.").first)
            lines[index] = lines[index].components(separatedBy: "extraLabels:")[0] + "labels: \(value)"
        }
        return lines.joined(separator: "\n")
    }

    // One type named mac on an entry named work for acme, with what is given written on the type.
    private static func oneType(_ keys: String, guest: String = ", guest: macos") -> String {
        """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }\(guest) }, \(keys) }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }

        """
    }

    // MARK: sand validate

    @Test func aRouteLeftWithNoLabelIsRefused() throws {
        let message = "github work: mac: every label is removed, but GitHub needs at least one; keep one, or add one with labels.add."
        #expect(try messages(Self.oneType("labels: { remove: [self-hosted, macOS, ARM64, sand], name: false }")).contains(message))
        #expect(try !messages(Self.oneType("labels: { remove: [self-hosted, macOS, ARM64, sand] }")).contains(message))
        #expect(try !messages(Self.oneType("labels: { remove: [self-hosted, macOS, ARM64, sand], name: false, add: [fast] }")).contains(message))
        // A guest sand cannot tell counts as macOS, but the VM may register as Linux.
        #expect(try messages(Self.oneType("labels: { remove: [self-hosted, ARM64, sand, Linux], name: false }", guest: "")).contains(message))
        #expect(try !messages(Self.oneType("labels: { remove: [self-hosted, ARM64, sand], name: false }", guest: "")).contains(message))
    }

    @Test func aRouteWithMoreThanAHundredLabelsIsRefused() throws {
        let added = (1...97).map { "l\($0)" }.joined(separator: ", ")
        #expect(try messages(Self.oneType("labels: { add: [\(added)] }")).contains("github work: mac: 102 labels, but GitHub takes at most 100; remove some."))
        #expect(try !messages(Self.oneType("labels: { add: [\(added)], name: false, remove: [sand] }")).contains { $0.contains("GitHub takes at most") })
    }

    // A route that fits today keeps working: its runners leave out the version label rather than ask GitHub for 101.
    @Test func aRouteWithAHundredLabelsLeavesOutTheVersionLabelAndSaysSo() throws {
        let added = (1...97).map { "l\($0)" }.joined(separator: ", ")
        let full = Self.oneType("labels: { add: [\(added)], name: false, remove: [sand] }")
        let config = try load(full)
        let issues = ConfigValidator().validate(config)
        #expect(issues.filter { $0.message.contains("version label") } == [
            .init(severity: .warning, message: "github work: mac: 100 labels, so its runners leave out the version label; write labels: { version: false } to say so."),
        ])
        let labels = try #require(config.routes().first).labels
        #expect(labels.versionOn && !labels.keepsVersion)
        #expect(labels.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1")).count == 100)
        #expect(!labels.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1")).contains("macos-27"))
        #expect(try !messages(Self.oneType("labels: { add: [\(added)], name: false, remove: [sand], version: false }")).contains { $0.contains("version label") })
        let roomy = try #require(try load(Self.oneType("labels: { add: [\(added)], name: false, remove: [sand, ARM64] }")).routes().first).labels
        #expect(roomy.resolved(RunnerFacts(platform: "osx-arm64", system: "27.1")).contains("macos-27"))
    }

    @Test func addAndRemoveAreChecked() throws {
        let found = try messages(Self.oneType(#"labels: { add: ["", " x", "a,b", fast, FAST], remove: ["", "macos-*", sand, SAND, fast] }"#))
        #expect(found.filter { $0.hasPrefix("runnerType mac: labels") } == [
            "runnerType mac: labels.add: a label must not be empty.",
            "runnerType mac: labels.add: ' x' starts or ends with a space.",
            "runnerType mac: labels.add: 'a,b' holds a comma, which config.sh reads as two labels; list each label on its own.",
            "runnerType mac: labels.add lists FAST twice, ignoring case.",
            "runnerType mac: labels.remove: an entry must not be empty.",
            "runnerType mac: labels.remove: 'macos-*' holds *, but remove takes whole labels; list each one, write name: false to leave out the type's name, or version: false to leave out the version label whatever the version is.",
            "runnerType mac: labels.remove lists SAND twice, ignoring case.",
            "runnerType mac: labels lists fast in both add and remove; it stays, since a level removes before it adds.",
        ])
        let issues = ConfigValidator().validate(try load(Self.oneType(#"labels: { add: [" x"], remove: [sand, sand] }"#)))
        #expect(issues.filter { $0.message.hasPrefix("runnerType mac: labels") }.map(\.severity) == [.error, .warning])
    }

    @Test func eachLevelIsCheckedUnderItsOwnPlace() throws {
        let found = try messages("""
        defaults: { labels: { add: [" d"] } }
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme, other]
            labels: { add: [" e"] }
            overrides:
              mac: { organizations: [acme], labels: { add: [" o"] } }
          - name: list
            serverUrl: https://example.ghe.com
            appId: 2
            privateKeyPath: KEY
            organizations: [acme]
            overrides:
              - { runnerType: mac, labels: { add: [" l"] } }
        """)
        #expect(found.filter { $0.contains("starts or ends with a space") } == [
            "defaults: labels.add: ' d' starts or ends with a space.",
            "github work: labels.add: ' e' starts or ends with a space.",
            "github work: overrides.mac: labels.add: ' o' starts or ends with a space.",
            "github list: overrides[0] (mac): labels.add: ' l' starts or ends with a space.",
        ])
    }

    @Test func extraLabelsThatLabelsAddWouldRefuseAreOnlyWarned() throws {
        let issues = ConfigValidator().validate(try load(Self.oneType(#"extraLabels: [a, "c, d"]"#)))
        #expect(issues.filter { $0.message.contains("extraLabels") } == [
            .init(severity: .warning, message: "runnerType mac: extraLabels: ' d' starts or ends with a space, which labels.add refuses."),
        ])
        #expect(ConfigValidator.deprecationIssues(try load(Self.oneType(#"extraLabels: [a, "c, d"]"#))).map(\.message) == [
            #"runnerType mac: extraLabels is deprecated and still read; write labels: { add: [a, c, " d"] } in its place."#,
        ])
    }

    @Test func bothKeysAtOneLevelIsAnErrorWithTheLabelsToKeep() throws {
        let yaml = Self.oneType(#"extraLabels: ["a,b"], labels: { add: [fast], remove: [sand], name: false }"#)
        let issues = ConfigValidator().validate(try load(yaml))
        #expect(issues.filter { $0.message.contains("both set") } == [
            .init(severity: .error, message: "runnerType mac: extraLabels and labels are both set; keep one: write labels: { add: [a, b, fast], remove: [sand], name: false } in place of both."),
        ])
        #expect(ConfigValidator.deprecationIssues(try load(yaml)).isEmpty)
        let line = try messages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme], overrides: { mac: { extraLabels: [a], labels: { add: [b] } } } }
        """)
        #expect(line.contains("github work: overrides.mac: extraLabels and labels are both set; keep one: write labels: { add: [a, b] } in place of both."))
    }

    @Test func twoTypesWithTheSameLabelsForATargetAreWarned() throws {
        let found = try messages("""
        runnerTypes:
          - { name: a, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: false } }
          - { name: b, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: false, add: [x] } }
          - { name: c, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: false } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, other], overrides: { c: { organizations: [other] } } }
        """)
        #expect(found.filter { $0.contains("carry the same labels") } == [
            "github work: a and c carry the same labels for acme and other, so a job cannot ask for c alone, and sand counts such jobs as a's when it decides what to boot; keep a type's name, or add a label to one of them.",
        ])
    }

    @Test func aRemoveEntryNoRunnerCouldCarryIsWarned() throws {
        let found = try messages("""
        defaults: { labels: { add: [office] } }
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, labels: { remove: [self-hosed, Office, MAC, linux, zzz] } }
          - { name: other, vm: { source: { type: local, name: golden }, guest: macos }, extraLabels: ["big,fast"] }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme], labels: { remove: [other, fast, xcode] } }
        """)
        #expect(found.filter { $0.contains("removes nothing") } == [
            "runnerType mac: labels.remove: 'self-hosed' is not a label that sand or this config gives any runner, so it removes nothing; did you mean self-hosted?",
            "runnerType mac: labels.remove: 'zzz' is not a label that sand or this config gives any runner, so it removes nothing.",
            "github work: labels.remove: 'xcode' is not a label that sand or this config gives any runner, so it removes nothing.",
        ])
        let issues = ConfigValidator().validate(try load(Self.oneType("labels: { remove: [self-hosed] }")))
        #expect(issues.filter { $0.message.contains("removes nothing") }.map(\.severity) == [.warning])
    }

    // A github entry or an overrides entry that follows the notice changes no label, so a reload has nothing to drain,
    // as for a type or defaults.
    @Test func followingTheNoticeIsNoChangeAtAnyLevel() throws {
        let old = try load(try Self.fixture("sample_extra_labels_config.yml"))
        let text = try Self.followingTheNotices(try Self.fixture("sample_extra_labels_config.yml"))
        let new = try load(text)
        #expect(ConfigValidator.deprecationIssues(new).isEmpty)
        #expect(ConfigChange.between(old: old, new: new).isEmpty, "\(ConfigChange.between(old: old, new: new).summary)")

        let changed = try load(text.replacingOccurrences(of: "labels: { add: [work] }", with: "labels: { add: [work], name: false }"))
        #expect(ConfigChange.between(old: old, new: changed).summary == "servers changed work.")
    }

    @Test func versionUnderLabelsIsAKeyAtEveryLevel() throws {
        let config = try load("""
        defaults: { labels: { version: true } }
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, labels: { add: [x], version: false } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, other], labels: { version: false }, overrides: { mac: { organizations: [acme], labels: { version: true } } } }
          - { name: list, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: KEY, organizations: [acme], overrides: [{ runnerType: mac, labels: { version: false } }] }
        """)
        #expect(config.keyIssues.isEmpty)
        #expect(config.routes().map(\.labels.keepsVersion) == [false, true, false])
        #expect(try load(Self.oneType("labels: { versions: false }")).keyIssues == [
            .init(severity: .error, message: "runnerType mac: unknown key 'labels.versions'; did you mean 'labels.version'?"),
        ])
    }

    @Test func labelsMustBeAMapAndNameTrueOrFalse() throws {
        for (keys, expected) in [
            ("labels: [fast]", "runnerTypes[0].labels: takes a map of add, remove, name and version, such as labels: { add: [fast] }"),
            ("labels: { name: maybe }", "runnerTypes[0].labels.name"),
            ("labels: { version: maybe }", "runnerTypes[0].labels.version"),
        ] {
            do {
                _ = try load(Self.oneType(keys))
                Issue.record("\(keys) loaded")
            } catch {
                #expect(Config.describeLoadError(error).hasPrefix(expected), "\(Config.describeLoadError(error))")
            }
        }
    }

    // MARK: extraLabels, still read

    @Test func theFixturesNoticesPrintTheLabelsThatGiveTheSameRoutes() throws {
        let text = try Self.fixture("sample_extra_labels_config.yml")
        let old = try load(text)
        #expect(old.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(old) == Self.extraLabelsNotices.map { .init(severity: .warning, message: $0) })
        #expect(old.routes().map(\.resolvedLabels) == [
            ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "office", "work", "xcode", "big", "fast"],
            ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "office", "work", "xcode", "big", "fast", "release"],
        ])

        let new = try load(try Self.followingTheNotices(text))
        #expect(new.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(new).isEmpty)
        #expect(new.routes().map(\.resolvedLabels) == old.routes().map(\.resolvedLabels))
        #expect(new.routes().map(\.identity) == old.routes().map(\.identity))
        #expect(new.routes().map(\.label) == old.routes().map(\.label))
        #expect(ConfigValidator().validate(new) == ConfigValidator().validate(old))
        #expect(ConfigValidator().validate(old).filter { $0.severity == .error }.isEmpty, "\(ConfigValidator().validate(old))")
    }

    @Test func aConfigWithExtraLabelsStillReloadsAndRunLogsOneLine() throws {
        let file = try path(try Self.fixture("sample_extra_labels_config.yml"))
        let config = try Config.load(path: file)
        #expect(config.keyIssues.isEmpty)
        #expect(ConfigValidator.deprecationIssues(config).allSatisfy { !ConfigKeys.namesAnUnknownKey($0.message) })
        guard case .valid = ReloadCheck.fileChecks(ConfigSnapshot(path: file, data: try Data(contentsOf: URL(fileURLWithPath: file))), only: [], validator: ConfigValidator()) else {
            Issue.record("a reload refused a config that writes extraLabels")
            return
        }

        let warnings = try Run.check(config, path: file, only: [], validator: ConfigValidator()).map(\.message)
        #expect(warnings.filter { $0 == ConfigValidator.extraLabelsSummary }.count == 1)
        #expect(ConfigValidator.extraLabelsSummary == "the config uses extraLabels, which is deprecated and still read; sand validate prints what to write in its place.")
        #expect(!warnings.contains { $0.contains("write labels:") })
    }

    @Test func runLogsOneLineForExtraLabelsAndAnOverridesList() throws {
        let yaml = Self.oneType("extraLabels: [fast]").replacingOccurrences(of: "organizations: [acme] }", with: "organizations: [acme], overrides: [{ runnerType: mac, extraLabels: [big] }] }")
        let file = try path(yaml)
        let config = try Config.load(path: file)
        #expect(ConfigValidator.deprecationIssues(config).map(\.message) == [
            "runnerType mac: extraLabels is deprecated and still read; write labels: { add: [fast] } in its place.",
            "github work: overrides as a list is deprecated and still read; write overrides: { mac: { labels: { add: [big] } } } in its place.",
        ])
        let warnings = try Run.check(config, path: file, only: [], validator: ConfigValidator()).map(\.message)
        #expect(warnings.filter { $0.contains("deprecated") } == [ConfigValidator.deprecationsSummary])
        #expect(ConfigValidator.deprecationsSummary == "the config uses extraLabels and overrides as a list, which are deprecated and still read; sand validate prints what to write in their place.")

        let listOnly = try Config.load(path: try path(yaml.replacingOccurrences(of: ", extraLabels: [fast]", with: "")))
        #expect(ConfigValidator.deprecationSummary(listOnly).map(\.message) == [ConfigValidator.overridesListSummary])
        let neither = try Config.load(path: try path(Self.oneType("labels: { add: [fast] }")))
        #expect(ConfigValidator.deprecationSummary(neither).isEmpty)
    }

    @Test func validateAndDoctorPrintTheNotices() throws {
        let file = try path("host: { memory: unlimited }\n" + (try Self.fixture("sample_extra_labels_config.yml")))
        let config = try Config.load(path: file)
        let detector = GuestOSDetector(tartHome: try TemporaryFolders.make("tart"))
        let validate = try Validate.parse(["--host-memory-gb", "16", "--host-cores", "8"]).issues(config, path: file, detector: detector, diskReading: FakeDiskReading(freeBytes: 1 << 40))
        #expect(validate.filter { $0.message.contains("deprecated") }.map(\.message) == Self.extraLabelsNotices)
        let doctor = try Doctor.parse(["--config", file]).loadConfig(.given(file), facts: nil)
        #expect(doctor.issues.filter { $0.message.contains("deprecated") }.map(\.message) == Self.extraLabelsNotices)
    }

    // MARK: The README's example

    @Test func theREADMEsLabelsExampleIsValidAndCarriesWhatItSays() throws {
        let config = try load(try Self.fixture("sample_labels_config.yml"))
        #expect(ConfigValidator().validate(config).isEmpty, "\(ConfigValidator().validate(config))")
        #expect(config.routes().map(\.resolvedLabels) == [["self-hosted", "macOS", "ARM64", "xcode"]])
        #expect(config.routes().map(\.name) == ["macos-xcode"])
    }

    // MARK: Which route a job gets

    // The route with the fewest labels wins a job that fits several, so a type that takes its name away wins jobs that
    // ask only for built-in labels. A config that removes nothing keeps today's routes and today's order.
    @Test func aTypeThatRemovesItsNameWinsAJobThatAsksOnlyForBuiltInLabels() throws {
        let yaml = """
        runnerTypes:
          - { name: mac-a, vm: { source: { type: local, name: golden }, guest: macos } }
          - { name: mac-b, vm: { source: { type: local, name: golden }, guest: macos }, labels: { name: false } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [ios] }
        """
        func route(_ yaml: String, _ labels: [String]) throws -> RouteMatch {
            let config = try load(yaml)
            let context = DemandContext(
                routes: DemandRoute.routes(config: config, entries: [0], guest: { $0.guestOverride }),
                listedRepositories: [],
                repositories: ["ios/app": repositoryInfo("ios/app", id: 10)],
                groups: ["ios": OrganizationGroups(groups: [runnerGroup(1, "Default", isDefault: true)], selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
            )
            return JobRouting.match(queuedJob(labels), context: context)
        }
        let today = yaml.replacingOccurrences(of: ", labels: { name: false }", with: "")
        #expect(try route(today, ["self-hosted", "macOS"]) == .matched(routeIndex: 0, scope: .organization("ios")))
        #expect(try route(yaml, ["self-hosted", "macOS"]) == .matched(routeIndex: 1, scope: .organization("ios")))
        #expect(try route(yaml, ["self-hosted", "mac-a"]) == .matched(routeIndex: 0, scope: .organization("ios")))
        #expect(try route(yaml, ["self-hosted", "mac-b"]) == .unmatched(.noRouteWithLabels(["self-hosted", "mac-b"])))
    }

    // Preference counts the labels the config decides and never the OS label, so a type that removes its own OS label
    // ties with the others and the type listed first keeps a job that asks only for self-hosted.
    @Test func aTypeThatRemovesItsOSLabelDoesNotWinAJobOverAnEarlierType() throws {
        let config = try load("""
        runnerTypes:
          - { name: mac-a, vm: { source: { type: local, name: golden }, guest: macos } }
          - { name: mac-b, vm: { source: { type: local, name: golden }, guest: macos }, labels: { remove: [macOS] } }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [ios] }
        """)
        let routes = DemandRoute.routes(config: config, entries: [0], guest: { $0.guestOverride })
        #expect(routes.map(\.labels.count) == [5, 4])
        #expect(routes.map(\.preference) == [4, 4])
        let context = DemandContext(
            routes: routes,
            listedRepositories: [],
            repositories: ["ios/app": repositoryInfo("ios/app", id: 10)],
            groups: ["ios": OrganizationGroups(groups: [runnerGroup(1, "Default", isDefault: true)], selectedRepositories: [:], unreadable: [:], visibleGroups: [:])]
        )
        #expect(JobRouting.match(queuedJob(["self-hosted"]), context: context) == .matched(routeIndex: 0, scope: .organization("ios")))
    }
}
