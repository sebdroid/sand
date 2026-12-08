import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ScriptEntryConfigTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private let type = """
    runnerTypes:
      - { name: agent, vm: { source: { type: local, name: golden }, guest: linux } }

    """

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml).path)
    }

    private func issues(_ yaml: String, detector: GuestOSDetector? = nil) throws -> [ConfigValidationIssue] {
        ConfigValidator(detector: detector).validate(try load(yaml))
    }

    private func issues(_ config: Config) -> [ConfigValidationIssue] {
        ConfigValidator().validate(config)
    }

    private func errors(_ yaml: String) throws -> [String] {
        try issues(yaml).filter { $0.severity == .error }.map(\.message)
    }

    private func warnings(_ yaml: String) throws -> [String] {
        try issues(yaml).filter { $0.severity == .warning }.map(\.message)
    }

    // MARK: Decoding

    @Test func anEntryDecodesWithOneWarmVMByDefault() throws {
        let config = try load(type + """
        script:
          - { name: pool, runnerType: agent, run: "agent start" }
        """)
        let entry = try #require(config.script.first)
        #expect(entry.name == "pool" && entry.runnerType == "agent" && entry.run == "agent start")
        #expect(entry.warm == nil && entry.resolvedWarm == 1)
        #expect(entry.secrets.isEmpty && entry.drain == nil)
        #expect(entry.vmName(2) == "pool-2")
    }

    @Test func secretsDecodeFromAFileOrACommandAndExpandTheHome() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let config = try load(type + """
        script:
          - name: pool
            runnerType: agent
            run: agent start
            drain: pkill agent
            secrets:
              B_TOKEN: { path: ~/token }
              A_TOKEN: { command: [~/bin/print-token, ~/not-expanded] }
        """)
        let entry = try #require(config.script.first)
        #expect(entry.secrets["B_TOKEN"] == .init(path: "\(home)/token"))
        #expect(entry.secrets["A_TOKEN"] == .init(command: ["\(home)/bin/print-token", "~/not-expanded"]))
        #expect(entry.secretNames == ["A_TOKEN", "B_TOKEN"])
        #expect(entry.drain == "pkill agent")
    }

    @Test func aSecretCommandGivenAsTextFailsWithTheWordsOfPrivateKeyCommand() throws {
        #expect {
            try load(type + """
            script:
              - { name: pool, runnerType: agent, run: x, secrets: { T: { command: "print-token --now" } } }
            """)
        } throws: { error in
            String(describing: error).contains("must be a list (the program, then each argument)")
        }
    }

    @Test func stopAfterOnARunnerTypeIsCarriedThroughExpansion() throws {
        let config = try load("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 5 }
          - { name: other, vm: { source: { type: local, name: golden } } }
        """)
        #expect(config.runnerTypes.map(\.stopAfter) == [5, nil])
        #expect(config.resolvedRunnerTypes.map(\.stopAfter) == [5, nil])
    }

    // MARK: Keys

    @Test func scriptIsATopLevelKeyAndStopAfterIsKnownOnATypeButNotInDefaults() throws {
        let config = try load("""
        defaults:
          stopAfter: 3
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 5 }
        script:
          - { name: pool, runnerType: agent, run: x }
        """)
        #expect(config.keyIssues == [.init(severity: .error, message: "defaults: stopAfter counts the runs of one runner type; write it on the type.")])
    }

    @Test func anUnknownKeyInAnEntryOrASecretIsAnErrorWithASuggestion() throws {
        let config = try load(type + """
        script:
          - name: pool
            runerType: agent
            run: x
            secrets:
              TOKEN: { paht: ~/token }
        """)
        #expect(config.keyIssues == [
            .init(severity: .error, message: "script pool: unknown key 'runerType'; did you mean 'runnerType'?"),
            .init(severity: .error, message: "script pool: unknown key 'secrets.TOKEN.paht'; did you mean 'secrets.TOKEN.path'?"),
        ])
    }

    @Test func secretNamesAreNotCheckedAsKeys() throws {
        let config = try load(type + """
        script:
          - { name: pool, runnerType: agent, run: x, secrets: { ANY_NAME: { path: /dev/null }, OTHER: { command: [/bin/echo] } } }
        """)
        #expect(config.keyIssues.isEmpty)
    }

    // MARK: Validation

    @Test func aWellFormedEntryWithoutGitHubIsValid() throws {
        let token = try writeTempFile(contents: "token")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
        #expect(try issues(type + """
        script:
          - { name: pool, runnerType: agent, run: x, drain: y, secrets: { TOKEN: { path: \(token.path) } } }
        """) == [])
    }

    // As with privateKeyPath, validate reports a secret file it cannot find, and leaves its content to the start.
    @Test func aSecretFileThatIsMissingOrAFolderIsAnError() throws {
        let folder = try TemporaryFolders.make("secret-folder")
        #expect(try errors(type + """
        script:
          - { name: pool, runnerType: agent, run: x, secrets: { TOKEN: { path: /nonexistent/token }, OTHER: { path: \(folder.path) } } }
        """) == [
            "script pool: Secret OTHER at \(folder.path) is a directory.",
            "script pool: Secret TOKEN not found at /nonexistent/token.",
        ])
    }

    @Test func runnerTypesWithoutGitHubStillNeedAServerWhenNoEntryUsesThem() throws {
        #expect(try errors(type) == ["runnerTypes lists types, but github is empty; list the GitHub servers that offer them under github."])
    }

    @Test func theRunnerTypeIsRequiredKnownAndHasAVM() throws {
        let found = try errors("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
          - { name: bare }
        script:
          - { name: a, run: x }
          - { name: b, runnerType: nope, run: x }
          - { name: c, runnerType: BARE, run: x }
          - { name: d, runnerType: AGENT, run: x }
        """)
        #expect(found.contains("script a: runnerType is required."))
        #expect(found.contains("script b: runnerType: unknown runner type 'nope'; known: agent, bare."))
        #expect(found.contains("script c: runner type 'BARE' has no vm.source, here or in defaults.vm, so it has no VM to boot."))
        #expect(!found.contains { $0.hasPrefix("script d:") })
    }

    @Test func runAndDrainMustNotBeEmpty() throws {
        let found = try errors(type + """
        script:
          - { name: a, runnerType: agent, run: "  ", drain: "" }
          - { name: b, runnerType: agent, run: x }
        """)
        #expect(found == ["script a: run must not be empty.", "script a: drain must not be empty when provided."])
    }

    @Test func warmBelowZeroIsAnErrorAndZeroAWarning() throws {
        let yaml = type + """
        script:
          - { name: a, runnerType: agent, run: x, warm: -1 }
          - { name: b, runnerType: agent, run: x, warm: 0 }
          - { name: c, runnerType: agent, run: x, warm: 3 }
        """
        #expect(try errors(yaml) == ["script a: warm must be 0 or more."])
        #expect(try warnings(yaml) == ["script b: warm is 0, so this entry keeps no VM running."])
    }

    @Test func namesAreUniqueAcrossScriptEntriesAndTypes() throws {
        let found = try errors("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - { name: AGENT, runnerType: agent, run: x }
          - { name: pool, runnerType: agent, run: x }
          - { name: POOL, runnerType: agent, run: x }
          - { name: "", runnerType: agent, run: x }
          - { name: "a b", runnerType: agent, run: x }
          - { name: golden, runnerType: agent, run: x }
        """)
        #expect(found.contains("script AGENT: name is also used by runnerType agent; names must be unique across script entries and runnerTypes, ignoring case, so that --only names one of them."))
        #expect(found.contains("script POOL: name is also used by script pool; names must be unique across script entries and runnerTypes, ignoring case, so that --only names one of them."))
        #expect(found.contains("script[3]: name must not be empty."))
        #expect(found.contains("script a b: name may only contain letters, digits, '-', '_' and '.', since it becomes part of VM names."))
        #expect(found.contains("script golden: name must differ from every local vm.source.name."))
        #expect(!found.contains { $0.hasPrefix("script pool:") })
    }

    @Test func aLocalSourceNamedLikeAScriptVMIsRefused() throws {
        let found = try errors("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: pool-7 } } }
          - { name: other, vm: { source: { type: local, name: pool-x } } }
        script:
          - { name: pool, runnerType: agent, run: x, warm: 0 }
        """)
        #expect(found == [
            "the local vm.source.name of agent is named 'pool-7', which could clash with the VMs of script pool (pool-<n>); rename one of them.",
        ])
    }

    @Test func secretNamesAndSourcesAreChecked() throws {
        let found = try errors(type + """
        script:
          - name: pool
            runnerType: agent
            run: x
            secrets:
              1BAD: { path: /dev/null }
              sand_vm: { path: /dev/null }
              HAS-DASH: { path: /dev/null }
              BOTH: { path: /dev/null, command: [/bin/echo] }
              NEITHER: {}
              EMPTY_LIST: { command: [] }
              EMPTY_PROGRAM: { command: [" "] }
              EMPTY_PATH: { path: " " }
              GOOD: { command: [/bin/echo, x] }
        """)
        #expect(found == [
            "script pool: secrets.1BAD: the name must be an environment variable name, letters, digits and '_', not starting with a digit.",
            "script pool: secrets.BOTH sets both path and command; set exactly one.",
            "script pool: secrets.EMPTY_LIST.command must not be empty.",
            "script pool: secrets.EMPTY_PATH.path must not be empty.",
            "script pool: secrets.EMPTY_PROGRAM.command[0] (the program) must not be empty.",
            "script pool: secrets.HAS-DASH: the name must be an environment variable name, letters, digits and '_', not starting with a digit.",
            "script pool: secrets.NEITHER needs one of path or command.",
            "script pool: secrets.sand_vm: names starting with SAND_ are sand's own.",
        ])
    }

    @Test func aSecretFileOthersCanReadGetsTheWarningOfAKeyFile() throws {
        let file = try writeTempFile(contents: "token")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let yaml = type + "script:\n  - { name: pool, runnerType: agent, run: x, secrets: { TOKEN: { path: \(file.path) } } }\n"
        #expect(try warnings(yaml) == ["script pool: secrets.TOKEN.path is accessible by other users (mode 644); run chmod 600 \(file.path)."])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try warnings(yaml).isEmpty)
    }

    @Test func aTypeUsedOnlyByAScriptEntryIsNotSaidToBeOfferedByNoServer() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m }, guest: linux }, maxRunners: 1 }
          - { name: agent, vm: { source: { type: local, name: a }, guest: linux } }
          - { name: idle, vm: { source: { type: local, name: i }, guest: linux } }
        github:
          - { appId: 1, privateKeyPath: \(key.path), organizations: [acme], offers: [mac] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """
        #expect(try warnings(yaml) == ["runnerType idle: no github entry offers it."])
    }

    // MARK: Offers

    private func keyPath() throws -> String {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        return key.path
    }

    @Test func aServerWithoutOffersLeavesOutAScriptEntrysTypeAndOneWithOffersMayListIt() throws {
        let key = try keyPath()
        let config = try load("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m }, guest: macos } }
          - { name: agent, vm: { source: { type: local, name: a }, guest: macos } }
          - { name: spare, vm: { source: { type: local, name: s }, guest: macos } }
        github:
          - { name: plain, appId: 1, privateKeyPath: \(key), organizations: [acme] }
          - { name: listed, appId: 2, privateKeyPath: \(key), organizations: [beta], offers: [mac, agent] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """)

        #expect(config.routes().map { "\($0.server) \($0.name)" } == ["plain mac", "plain spare", "listed mac", "listed agent"])
        #expect(config.runnerTypeIndicesInstallingRunner == [0, 1, 2])
        #expect(issues(config).isEmpty)
    }

    @Test func validateNotesEachScriptTypeThatAServerWithoutOffersLeavesOut() throws {
        let key = try keyPath()
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m }, guest: macos } }
          - { name: agent, vm: { source: { type: local, name: a }, guest: linux } }
          - { name: other, vm: { source: { type: local, name: o }, guest: linux } }
        github:
          - { appId: 1, privateKeyPath: \(key), organizations: [acme] }
        script:
          - { name: pool, runnerType: agent, run: x }
          - { name: more, runnerType: agent, run: x }
          - { name: one, runnerType: other, run: x }
        """

        #expect(Validate.notes(try load(yaml)) == [
            "runnerType agent is kept for script entries pool and more; a github entry offers it only when its offers lists it.",
            "runnerType other is kept for script entry one; a github entry offers it only when its offers lists it.",
        ])
        #expect(Validate.notes(try load(yaml.replacingOccurrences(of: "organizations: [acme] }", with: "organizations: [acme], offers: [mac] }"))).isEmpty)
        #expect(Validate.notes(try load(type + "script:\n  - { name: pool, runnerType: agent, run: x }\n")).isEmpty)
    }

    @Test func anOverridesLineForAScriptTypeNeedsTheTypeInOffers() throws {
        let key = try keyPath()
        let yaml = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: a }, guest: linux } }
        github:
          - { name: work, appId: 1, privateKeyPath: \(key), organizations: [acme], overrides: [{ runnerType: agent, warm: 1 }] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """

        #expect(try errors(yaml) == [
            "github work: overrides[0] (agent): runner type 'agent' is kept for its script entries, so a server offers it only when its offers lists it.",
        ])
        #expect(try errors(yaml.replacingOccurrences(of: "organizations: [acme],", with: "organizations: [acme], offers: [agent],")).isEmpty)
    }

    @Test func aScriptEntrysTypeBootsNothingOnDemandOnATargetTwoEntriesShare() throws {
        let key = try keyPath()
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m }, guest: macos } }
          - { name: agent, vm: { source: { type: local, name: a }, guest: linux } }
        github:
          - { name: one, appId: 1, privateKeyPath: \(key), organizations: [acme], overrides: [{ runnerType: mac, warm: 1 }] }
          - { name: two, appId: 2, privateKeyPath: \(key), organizations: [acme], overrides: [{ runnerType: mac, warm: 1 }] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """
        let config = try load(yaml)

        #expect(try errors(yaml).isEmpty)
        #expect(config.sharedTargets(routes: config.routes()).map(\.onDemand) == [[]])
    }

    @Test func aTypeOnlyScriptEntriesUseIsLeftOutOfTheRunnerCacheChecks() throws {
        let folder = try TemporaryFolders.make("script-runner-cache")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("runner"), withIntermediateDirectories: true)
        let yaml = """
        host: { caches: { runner: \(folder.appendingPathComponent("runner").path) } }
        runnerTypes:
          - name: agent
            vm:
              source: { type: local, name: a }
              guest: linux
              runnerCache: linked
              mounts: [{ host: \(folder.path), mode: rw }]
        script:
          - { name: pool, runnerType: agent, run: x }
        """
        let config = try load(yaml)

        #expect(config.vmsInstallingRunner(types: config.resolvedRunnerTypes).isEmpty)
        #expect(issues(config).isEmpty)
        #expect(Doctor.checkRunnerShare(config, tar: "/nonexistent/tar").isEmpty)
        #expect(Doctor.checkRunnerCacheAssets(config).isEmpty)

        let offered = try load(yaml.replacingOccurrences(of: "script:\n  - { name: pool, runnerType: agent, run: x }", with: """
        github:
          - { appId: 1, privateKeyPath: \(try keyPath()), organizations: [acme], offers: [agent], overrides: [{ runnerType: agent, warm: 1 }] }
        """))
        #expect(offered.vmsInstallingRunner(types: offered.resolvedRunnerTypes).count == 1)
        #expect(issues(offered).contains { $0.severity == .error && $0.message.contains("contains the runner cache") })
        #expect(Doctor.checkRunnerShare(offered, tar: "/nonexistent/tar").count == 1)
        #expect(Doctor.checkRunnerCacheAssets(offered).map(\.message).contains { $0.contains("has no actions-runner-*.tar.gz") })
    }

    // MARK: stopAfter on a type

    @Test func stopAfterMustBeAboveZero() throws {
        let found = try errors("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 0 }
          - { name: other, vm: { source: { type: local, name: golden } }, stopAfter: 1 }
        script:
          - { name: a, runnerType: agent, run: x }
          - { name: b, runnerType: other, run: x }
        """)
        #expect(found == ["runnerType agent: stopAfter must be greater than 0."])
    }

    @Test func stopAfterIsRefusedOnATypeAServerBootsOnDemand() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let yaml = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden }, guest: macos }, stopAfter: 5 }
          - { name: mac, vm: { source: { type: local, name: m }, guest: macos } }
        github:
          - { name: one, appId: 1, privateKeyPath: \(key.path), organizations: [acme], offers: [agent, mac] }
          - { name: two, appId: 2, privateKeyPath: \(key.path), organizations: [beta], offers: [mac] }
          - name: three
            appId: 3
            privateKeyPath: \(key.path)
            organizations: [gamma]
            offers: [agent, mac]
            overrides: [{ runnerType: agent, warm: 1, maxRunners: 1 }]
        script:
          - { name: pool, runnerType: agent, run: x, warm: 0 }
        """
        #expect(try errors(yaml) == [
            "runnerType agent: stopAfter cannot be combined with on-demand VMs, but github one boots this type on demand; leave it out of that entry's offers, or keep every VM warm: leave maxRunners out, or at the number of VMs kept warm, on the type and under overrides."
        ])
        let allowed = yaml.replacingOccurrences(of: "organizations: [acme], offers: [agent, mac] }", with: "organizations: [acme] }")
        #expect(try errors(allowed).isEmpty)
        #expect(!(try warnings(allowed).contains { $0.contains("stopAfter") }))
    }

    // A type keeps every VM warm with its own warm, one for each target, which stopAfter counts.
    @Test func stopAfterTakesATypesOwnWarm() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let yaml = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden }, guest: macos }, stopAfter: 5, warm: 1MAX }
        github:
          - { name: one, appId: 1, privateKeyPath: \(key.path), organizations: [TARGETS] }
        """
        func text(_ max: String, _ targets: String = "acme") -> String {
            yaml.replacingOccurrences(of: "MAX", with: max).replacingOccurrences(of: "TARGETS", with: targets)
        }
        let refusal = "runnerType agent: stopAfter cannot be combined with on-demand VMs, but github one boots this type on demand; leave it out of that entry's offers, or keep every VM warm: leave maxRunners out, or at the number of VMs kept warm, on the type and under overrides."
        #expect(try errors(text("")).isEmpty)
        #expect(!(try warnings(text(""))).contains { $0.contains("stopAfter") })
        #expect(try errors(text(", maxRunners: 2")) == [refusal])
        #expect(try errors(text(", maxRunners: 2", "acme, tools")).isEmpty)
        #expect(try errors(text(", maxRunners: 3", "acme, tools")) == [refusal])
    }

    @Test func aScriptEntryDoesNotTakeItsTypesWarm() throws {
        let config = try load(type.replacingOccurrences(of: "guest: linux } }", with: "guest: linux }, warm: 3 }") + """
        script:
          - { name: pool, runnerType: agent, run: x }
        """)
        #expect(config.runnerTypes.first?.warm == 3)
        #expect(config.script.first?.resolvedWarm == 1)
        #expect(config.scriptRunners().map(\.vmName) == ["pool-1"])
        #expect(issues(config).map(\.message).contains("runnerType agent: warm has no effect, since no github entry offers this type; a script entry keeps its own warm."))
    }

    @Test func stopAfterWithoutAWarmVMOfTheTypeIsAWarning() throws {
        let yaml = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } }, stopAfter: 5 }
        script:
          - { name: pool, runnerType: agent, run: x, warm: 0 }
        """
        #expect(try warnings(yaml).contains("runnerType agent: stopAfter has no effect, since no script entry or route keeps a VM of this type warm."))
        #expect(!(try warnings(yaml.replacingOccurrences(of: "warm: 0", with: "warm: 1"))).contains { $0.contains("stopAfter") })
    }

    // MARK: macOS slots

    @Test func warmScriptVMsCountTowardTheMacOSLimitAndLinuxOnesDoNot() throws {
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: m }, guest: macos } }
          - { name: unknown, vm: { source: { type: local, name: u } } }
          - { name: linux, vm: { source: { type: local, name: l }, guest: linux } }
        script:
          - { name: a, runnerType: mac, run: x, warm: 2 }
          - { name: b, runnerType: linux, run: x, warm: 4 }
          - { name: c, runnerType: unknown, run: x, warm: 1 }
        """
        let config = try load(yaml)
        let validator = ConfigValidator(detector: detector)
        let unknown = validator.validateMacOSGuests(config)
        #expect(unknown.map(\.severity) == [.warning])
        #expect(unknown.first?.message.hasPrefix("warm VMs that may boot macOS (script a, script c) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of script c yet.") == true)
        #expect(validator.validateMacOSGuests(config, only: ["a", "b"]).isEmpty)

        let known = try load(yaml.replacingOccurrences(of: "name: u } } }", with: "name: u }, guest: macos } }"))
        let refused = validator.validateMacOSGuests(known)
        #expect(refused.map(\.severity) == [.error])
        #expect(refused.first?.message.hasPrefix("warm macOS VMs (script a, script c) add up to 3, but a Mac runs at most 2 macOS VMs at a time.") == true)
    }

    // MARK: Fixtures

    @Test(arguments: ["sample_runner_types_full_config.yml", "sample_script_config.yml"])
    func theFixturesWithScriptEntriesLoadAndValidate(_ name: String) throws {
        let config = try Config.load(path: Self.fixtures.appendingPathComponent(name).path)
        #expect(config.keyIssues.isEmpty)
        #expect(!config.script.isEmpty)
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.map(\.message).filter { !$0.contains(".pem") && !$0.contains("Private key") && !$0.contains("Secret ") } == [])
    }

    @Test func theFullFixtureShowsEveryScriptKey() throws {
        let config = try Config.load(path: Self.fixtures.appendingPathComponent("sample_runner_types_full_config.yml").path)
        let entry = try #require(config.script.first)
        #expect(entry.warm != nil && entry.drain != nil)
        #expect(entry.secrets.values.contains { $0.path != nil } && entry.secrets.values.contains { $0.command != nil })
        #expect(config.runnerTypes.contains { $0.stopAfter != nil })
    }
}
