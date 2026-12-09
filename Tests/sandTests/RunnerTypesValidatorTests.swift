import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RunnerTypesValidatorTests {
    private let key: String

    init() throws {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
    }

    private func issues(_ yaml: String, detector: GuestOSDetector? = nil) throws -> [ConfigValidationIssue] {
        let config = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
        return ConfigValidator(detector: detector).validate(config)
    }

    private func messages(_ yaml: String) throws -> [String] {
        try issues(yaml).map(\.message)
    }

    private let types = """
    runnerTypes:
      - { name: macos-27, vm: { source: { type: local, name: m27 } } }
      - { name: macos-26, vm: { source: { type: local, name: m26 } } }
      - { name: macos-15, vm: { source: { type: local, name: m15 } } }

    """

    @Test func ownerExampleIsValid() throws {
        let yaml = ownerExampleYAML
            .replacingOccurrences(of: "~/.config/sand/dotcom.pem", with: "KEY")
            .replacingOccurrences(of: "~/.config/sand/work.pem", with: "KEY")
        #expect(try issues(yaml) == [])
    }

    @Test func theRetiredShareKeysAreErrorsOnRunnerTypesAndDefaults() throws {
        let found = try messages("""
        defaults:
          vm: { cache: { shareLayout: copy } }
        runnerTypes:
          - { name: macos-27, vm: { source: { type: local, name: m27 }, guest: macos } }
          - { name: ubuntu, vm: { source: { type: local, name: u }, guest: linux, cache: { share: true } } }
        github:
          - { appId: 42, privateKeyPath: KEY, organizations: [ios], offers: [macos-27, ubuntu] }
        """)
        #expect(found.filter { $0.contains("vm.cache") } == [
            "defaults: vm.cache.shareLayout is gone: links is now vm.runnerCache: linked; mixed and copy were removed",
            "runnerType ubuntu: vm.cache.share is now vm.runnerCache: linked (the default) or copy",
        ])
    }

    @Test func unknownReferencesListTheKnownNames() throws {
        let found = try messages(types + """
        github:
          - name: work
            appId: 42
            privateKeyPath: KEY
            organizations: [ios, platform]
            offers: [macos-27, macos-72, MACOS-27]
            overrides:
              - { runnerType: macos-27, organizations: [iso] }
              - { runnerType: macos-99 }
              - { runnerType: macos-26 }
        """)
        #expect(found.contains("github work: offers[1]: unknown runner type 'macos-72'; known: macos-27, macos-26, macos-15."))
        #expect(found.contains("github work: overrides[0] (macos-27): organization 'iso' is not listed on this server; listed: ios, platform."))
        #expect(found.contains("github work: overrides[1]: unknown runner type 'macos-99'; known: macos-27, macos-26, macos-15."))
        #expect(found.contains("github work: overrides[2] (macos-26): runner type 'macos-26' is not offered here; offers lists macos-27, macos-72, MACOS-27."))
        #expect(found.contains("github work: offers[2]: 'MACOS-27' repeats offers[0]."))
        #expect(found.contains("runnerType macos-15: no github entry offers it."))
    }

    @Test func namesAreUniqueAndUsableAsLabels() throws {
        let found = try messages("""
        runnerTypes:
          - { name: lint, vm: { source: { type: local, name: a } } }
          - { name: "big mac", vm: { source: { type: local, name: b } } }
          - { name: BIG-MAC, vm: { source: { type: local, name: c } } }
          - { name: big-mac, vm: { source: { type: local, name: d } } }
          - { name: MACOS, vm: { source: { type: local, name: e } } }
          - { name: "team/mac:27", vm: { source: { type: local, name: f } } }
          - { name: macos-27_xcode.2, vm: { source: { type: local, name: g } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [a] }
          - { appId: 2, privateKeyPath: KEY, organizations: [b] }
        script:
          - { name: LINT, runnerType: lint, run: "true" }
        """)
        #expect(found.contains("script LINT: name is also used by runnerType lint; names must be unique across script entries and runnerTypes, ignoring case, so that --only names one of them."))
        #expect(found.contains("runnerType big mac: name may only contain letters, digits, '-', '_' and '.', since it becomes a runner label and part of VM names."))
        #expect(found.contains("runnerType team/mac:27: name may only contain letters, digits, '-', '_' and '.', since it becomes a runner label and part of VM names."))
        #expect(!found.contains { $0.hasPrefix("runnerType macos-27_xcode.2: name") })
        #expect(found.contains("runnerType big-mac: name is also used by runnerType BIG-MAC; names must be unique across runnerTypes, ignoring case."))
        #expect(found.contains("runnerType MACOS: name is the label macOS, which sand gives runners itself, so a job cannot ask for this type by its name; rename it."))
        #expect(found.contains("github github.com: name is also used by github[0]; give each github entry its own name, ignoring case. Two entries on one host need a name each."))
    }

    @Test func aRunnerNameTakesTheCharactersOfATypeName() throws {
        let found = try issues("""
        runnerTypes:
          - { name: spaced, runnerName: "my runner", vm: { source: { type: local, name: a } } }
          - { name: quoted, runnerName: "mac;rm", vm: { source: { type: local, name: b } } }
          - { name: empty, runnerName: "", vm: { source: { type: local, name: c } } }
          - { name: plain, runnerName: ec2-1.mac_27, vm: { source: { type: local, name: d } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """)
        let charset = "runnerName may only contain letters, digits, '-', '_' and '.', since it is passed to config.sh on a command line."
        #expect(found.filter { $0.message.contains("runnerName") } == [
            .init(severity: .error, message: "runnerType spaced: \(charset)"),
            .init(severity: .error, message: "runnerType quoted: \(charset)"),
            .init(severity: .error, message: "runnerType empty: runnerName must not be empty when set."),
        ])
    }

    @Test func aRunnerNameOnATypeOnlyScriptEntriesUseIsNoted() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: a } } }
          - { name: agent, runnerName: agent-runner, vm: { source: { type: local, name: b } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [mac] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """
        #expect(try issues(yaml) == [
            .init(severity: .warning, message: "runnerType agent: runnerName names no runner, since no github entry offers this type and its script entries register none."),
        ])
        #expect(try issues(yaml.replacingOccurrences(of: "offers: [mac]", with: "offers: [mac, agent]")).isEmpty)
    }

    @Test func eachServerNeedsAnAppAKeyAndTargets() throws {
        let found = try messages(types + """
        github:
          - name: bare
            privateKeyPath: /does/not/exist.pem
            runnerGroup: macos
          - name: repos
            appId: 3
            privateKeyPath: KEY
            organizations: [acme, "acme/app"]
            repositories: [tool, acme/web, other/web]
          - name: again
            appId: 4
            privateKeyPath: KEY
            organizations: [ACME]
            repositories: [other/web]
          - { name: "", appId: 0, privateKeyPath: KEY, organizations: [zed], runnerGroup: " ", maxRunners: 0, offers: [] }
        """)
        #expect(found.contains("github bare: set one of appId and clientId."))
        #expect(found.contains("github bare: Private key not found at /does/not/exist.pem."))
        #expect(found.contains("github bare: list at least one organization or repository."))
        #expect(found.contains("github bare: runnerGroup needs an organization; repository runners always register in the default group."))
        #expect(found.contains("github repos: organizations[1]: 'acme/app' is not an organization name; list repositories under repositories."))
        #expect(found.contains("github repos: repositories[0]: 'tool' must be owner/name."))
        #expect(found.contains("github repos: repository 'acme/web' belongs to the listed organization acme; its jobs get a repository runner."))
        let bothBoot = "and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm, with warm on the type or under overrides, or list it in one entry."
        #expect(found.contains("github again: organization 'ACME' on https://github.com is also listed in github repos, \(bothBoot)"))
        #expect(found.contains("github again: repository 'other/web' on https://github.com is also listed in github repos, \(bothBoot)"))
        #expect(found.contains("github[3]: name must not be empty when set."))
        #expect(found.contains("github[3]: appId must be greater than 0."))
        #expect(found.contains("github[3]: runnerGroup must not be empty when set."))
        #expect(found.contains("github[3]: maxRunners must be greater than 0."))
        #expect(found.contains("github[3]: offers is empty, so this server offers no runner types; leave it out to offer every type."))
    }

    @Test func aSecondEntryWithTheSameAppMayKeepWarmRunnersOnATargetTheFirstBootsFor() throws {
        let found = try messages(types + """
        github:
          - { name: burst, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - name: steady
            appId: 1
            privateKeyPath: KEY
            organizations: [ACME]
            registration: token
            offers: [macos-27]
            overrides: [{ runnerType: macos-27, warm: 1 }]
        """)
        #expect(found == ["github steady: registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."])
    }

    @Test func entriesWithDifferentAppsMayShareATargetWhereNoneBootsOnDemand() throws {
        let found = try messages(types + """
        github:
          - { name: one, appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [macos-27], overrides: [{ runnerType: macos-27, warm: 1 }] }
          - { name: two, appId: 2, privateKeyPath: KEY, organizations: [acme], offers: [macos-26], overrides: [{ runnerType: macos-26, warm: 1 }] }
        """)
        #expect(found == ["runnerType macos-15: no github entry offers it."])
    }

    @Test func aTargetThatOneEntryBootsForTakesNoWarmRunnersOfAnotherApp() throws {
        let found = try messages(types + """
        github:
          - { name: steady, appId: 2, privateKeyPath: KEY, organizations: [acme], offers: [macos-27], overrides: [{ runnerType: macos-27, warm: 1 }] }
          - { name: burst, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - { name: more, appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [macos-15] }
        """)
        #expect(found == [
            "github more: organization 'acme' on https://github.com is also listed in github burst, and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm, with warm on the type or under overrides, or list it in one entry.",
            "github steady: organization 'acme' on https://github.com is also listed in github burst, which boots VMs on demand for it with another App; sand reads each App's queue on its own and would not count this entry's warm runners for those jobs, so use the same App here, or list the target in one entry.",
        ])
    }

    @Test func anOrganizationOfOneAppSharesItsRepositoriesThatAnotherAppLists() throws {
        let otherAppWarm = try messages(types + """
        github:
          - { name: org, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - { name: repo, appId: 2, privateKeyPath: KEY, repositories: [acme/app], offers: [macos-27], overrides: [{ runnerType: macos-27, warm: 1 }] }
        """)
        #expect(otherAppWarm == [
            "github repo: repository 'acme/app' on https://github.com is also served by github org through its organization, which boots VMs on demand for it with another App; sand reads each App's queue on its own and would not count this entry's warm runners for those jobs, so use the same App here, or list the target in one entry.",
        ])

        let bothBoot = try messages(types + """
        github:
          - { name: repo, appId: 2, privateKeyPath: KEY, repositories: [acme/app], offers: [macos-27] }
          - { name: org, appId: 1, privateKeyPath: KEY, organizations: [ACME], offers: [macos-26, macos-15] }
        """)
        #expect(bothBoot == [
            "github org: repository 'acme/app' on https://github.com, whose organization this entry lists, is also listed in github repo, and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm, with warm on the type or under overrides, or list it in one entry.",
        ])

        let sameApp = try messages(types + """
        github:
          - { name: org, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - { name: repo, appId: 1, privateKeyPath: KEY, repositories: [acme/app], offers: [macos-27] }
        """)
        #expect(sameApp.isEmpty)

        let warmOnly = try messages(types + """
        github:
          - { name: org, appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [macos-26], overrides: [{ runnerType: macos-26, warm: 1 }] }
          - { name: repo, appId: 2, privateKeyPath: KEY, repositories: [acme/app], offers: [macos-27], overrides: [{ runnerType: macos-27, warm: 1 }] }
        """)
        #expect(warmOnly == ["runnerType macos-15: no github entry offers it."])
    }

    @Test func warmLinesNeedRoomUnderEveryCap() throws {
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
              - { runnerType: mac, warm: 1 }
              - { runnerType: mac, organizations: [ios], warm: 1, idleTimeout: 10m }
              - { runnerType: mac, organizations: [platform], warm: 2, maxRunners: 1 }
              - { runnerType: capped, repositories: [ios/app], maxRunners: 3, runnerGroup: big }
              - { runnerType: capped, organizations: [], repositories: [] }
              - { organizations: [ios] }
              - { runnerType: linux, organizations: [platform], warm: -1, maxRunners: 0, runnerGroup: " " }
        """)
        #expect(!found.contains { $0.hasPrefix("github work: overrides[0] (mac):") })
        #expect(found.contains("github work: overrides[1] (mac): ios is already covered by overrides[0]; two lines for one type must not cover the same target."))
        #expect(found.contains("github work: overrides[2] (mac): maxRunners (1) must not be below warm (2)."))
        #expect(found.contains("github work: overrides[3] (capped): runnerGroup needs an organization in this line; repository runners always register in the default group."))
        #expect(found.contains("github work: overrides[4] (capped): covers no target; list some of the server's organizations or repositories, or leave both out."))
        #expect(found.contains("github work: overrides[3] (capped): maxRunners (3) is above the type's maxRunners (2), which still applies."))
        #expect(found.contains("github work: linux: an on-demand Linux route needs a cap, so a burst of jobs cannot boot one VM each; set maxRunners on the type, the server or under overrides."))
        #expect(found.contains("github work: overrides[1] (mac): idleTimeout has no effect, since this line keeps 1 warm and boots none on demand."))
        #expect(found.contains("github work: overrides[5]: runnerType is required."))
        #expect(found.contains("github work: overrides[6] (linux): warm must be 0 or more."))
        #expect(found.contains("github work: overrides[6] (linux): maxRunners must be greater than 0."))
        #expect(found.contains("github work: overrides[6] (linux): runnerGroup must not be empty when set."))
        #expect(found.contains("runnerType mac: its routes keep 6 VMs warm, above its maxRunners (1). \(Self.lineNote)"))
        #expect(!found.contains { $0.contains("capped: an on-demand Linux route") })
    }

    @Test func serverCapLimitsWarmVMsAcrossTypes() throws {
        let found = try messages(types + """
        github:
          - name: work
            appId: 42
            privateKeyPath: KEY
            organizations: [ios]
            maxRunners: 1
            overrides:
              - { runnerType: macos-27, warm: 1 }
              - { runnerType: macos-26, warm: 1 }
        """)
        #expect(found.contains("github work: its routes keep 2 VMs warm, above its maxRunners (1)."))
    }

    @Test func eachSectionNeedsTheOther() throws {
        #expect(try messages(types) == ["runnerTypes lists types, but github is empty; list the GitHub servers that offer them under github."])
        let githubOnly = """
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """
        #expect(try messages(githubOnly) == ["github lists servers, but runnerTypes is empty; define the types they offer under runnerTypes."])
        let mistyped = """
        runnertypes:
          - { name: box, vm: { source: { type: local, name: golden } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """
        #expect(try messages(mistyped) == [
            "unknown key 'runnertypes'; did you mean 'runnerTypes'?",
            "github lists servers, but runnerTypes is empty; define the types they offer under runnerTypes.",
        ])
    }

    @Test func tokenRegistrationIsRefusedWhereARouteBootsOnDemand() throws {
        let onDemand = try messages(types + """
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme], registration: token, offers: [macos-27] }
        """)
        #expect(onDemand.contains("github work: registration: token needs every route here to be warm, but macos-27 boots on demand, which needs jit; set registration: token under overrides for the types that keep every VM warm instead, or registration: jit under overrides.macos-27."))
        let warmOnly = try messages(types + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme]
            registration: token
            offers: [macos-27]
            overrides: [{ runnerType: macos-27, warm: 1 }]
        """)
        #expect(warmOnly.contains("github work: registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."))
    }

    @Test func aWarmLineRegistersWithATokenBesideAnOnDemandTypeOfTheSameEntry() throws {
        let found = try issues(types + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme]
            offers: [macos-27, macos-26]
            overrides: [{ runnerType: macos-27, warm: 1, registration: token }]
        """)
        #expect(found.filter { !$0.message.hasPrefix("runnerType macos-15") } == [
            .init(severity: .warning, message: "github work: overrides[0] (macos-27): registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."),
        ])
    }

    @Test func aLineRegistersWithATokenOnlyWhenEveryVMOfItIsWarm() throws {
        let found = try messages(types + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme, other]
            offers: [macos-27, macos-26]
            overrides:
              - { runnerType: macos-27, organizations: [acme], warm: 1, maxRunners: 2, registration: token }
              - { runnerType: macos-26, organizations: [acme], registration: token }
              - { runnerType: macos-27, organizations: [other], warm: 1, maxRunners: 1, registration: token }
        """)
        let refusal = "registration: token needs every VM of this line to be warm; set warm and leave maxRunners out or at warm, or use jit."
        #expect(found.filter { $0.contains("registration") } == [
            "github work: overrides[0] (macos-27): \(refusal)",
            "github work: overrides[1] (macos-26): \(refusal)",
            "github work: overrides[2] (macos-27): registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config.",
        ])
    }

    @Test func anEntrysTokenCountsOnlyTheRoutesWhoseLineSetsNoRegistration() throws {
        let jitLine = try messages(types + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme]
            registration: token
            offers: [macos-27, macos-26]
            overrides:
              - { runnerType: macos-27, warm: 1 }
              - { runnerType: macos-26, registration: jit }
        """)
        #expect(jitLine.filter { !$0.hasPrefix("runnerType macos-15") } == ["github work: registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."])
        let plain = try messages(types + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [acme]
            registration: token
            offers: [macos-27, macos-26]
            overrides: [{ runnerType: macos-27, warm: 1, registration: token }]
        """)
        #expect(plain.contains("github work: registration: token needs every route here to be warm, but macos-26 boots on demand, which needs jit; set registration: token under overrides for the types that keep every VM warm instead, or registration: jit under overrides.macos-26."))
    }

    // MARK: warm and runnerGroup on a type

    private func typeMessages(_ yaml: String, type: String = "mac") throws -> [String] {
        try messages(yaml).filter { $0.hasPrefix("runnerType \(type):") }
    }

    @Test func aTypesWarmWithOneTargetIsValid() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, maxRunners: 2, runnerGroup: macos }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """
        #expect(try issues(yaml).isEmpty)
        let config = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
        let route = try #require(config.routes().first)
        #expect(route.warm == 1 && route.maxRunners == 2 && route.runnerGroup == "macos")
    }

    @Test func aTypesWarmMustNotBeNegative() throws {
        #expect(try typeMessages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: -1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """) == ["runnerType mac: warm must be 0 or more."])
    }

    private func config(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
    }

    private static let typeNote = "A type's warm counts once for each target it reaches, so to keep only some targets warm, leave warm off the type and set it under overrides for those."
    private static let lineNote = "An overrides entry's warm counts once for each target it covers, so to keep only some targets warm, list only those in the entry."

    @Test func aTypesWarmOnOneEntryWithSeveralTargetsKeepsEachWarm() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1TYPEKEYS }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, TARGETS }
        """
        func route(_ typeKeys: String, _ targets: String = "organizations: [ios, platform]") throws -> RunnerRoute {
            let text = yaml.replacingOccurrences(of: "TYPEKEYS", with: typeKeys).replacingOccurrences(of: "TARGETS", with: targets)
            #expect(try issues(text).isEmpty, "\(typeKeys) \(targets)")
            let routes = try config(text).routes()
            #expect(routes.count == 1)
            return try #require(routes.first)
        }

        let grouped = try route(", runnerGroup: macos")
        #expect(grouped.warm == 2 && grouped.warmEach == 1 && grouped.warmFromType)
        #expect(grouped.organizations == ["ios", "platform"] && grouped.runnerGroup == "macos")
        #expect(grouped.maxRunners == 2 && !grouped.isOnDemand)
        let capped = try route(", maxRunners: 2")
        #expect(capped.maxRunners == 2 && !capped.isOnDemand)
        let onDemand = try route(", maxRunners: 3")
        #expect(onDemand.maxRunners == 3 && onDemand.isOnDemand)
        let repositories = try route("", "repositories: [acme/app, acme/web]")
        #expect(repositories.warm == 2 && repositories.runnerGroup == nil && !repositories.isOnDemand)
        let mixed = try route("", "organizations: [ios], repositories: [acme/app]")
        #expect(mixed.warm == 2 && mixed.warmTargets.map { $0.kind } == [.organization, .repository])
        let repeated = try config(yaml.replacingOccurrences(of: "TYPEKEYS", with: "").replacingOccurrences(of: "TARGETS", with: "organizations: [ios, IOS]"))
        #expect(repeated.routes().map(\.warm) == [1])
        #expect(repeated.warmRouteRunners().map(\.config.name) == ["mac-warm1"])
    }

    @Test func aTypesWarmOnSeveralEntriesKeepsEachTargetWarm() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, maxRunners: 4 }
        github:
          - { name: one, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: KEY, organizations: [ios] }
        """
        #expect(try issues(yaml).isEmpty)
        let two = try config(yaml).routes()
        #expect(two.map(\.warm) == [1, 1])
        #expect(two.map(\.maxRunners) == [3, 3] && two.allSatisfy(\.isOnDemand))

        let three = yaml + """

          - { name: three, serverUrl: https://other.ghe.com, appId: 3, privateKeyPath: KEY, repositories: [team/app] }
        """
        #expect(try issues(three).isEmpty)
        let routes = try config(three).routes()
        #expect(routes.map(\.warm) == [1, 1, 1])
        #expect(routes.map(\.maxRunners) == [2, 2, 2])
        #expect(routes[2].repositories == ["team/app"] && routes[2].runnerGroup == nil)
    }

    @Test func aLineSetsWarmForOneTargetWhileTheTypeSetsItForTheRest() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, maxRunners: 4 }
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [ios, platform, tools]
            overrides: [{ runnerType: mac, organizations: [ios], warm: LINE }]
        """
        func routes(_ line: String) throws -> [String] {
            let text = yaml.replacingOccurrences(of: "LINE", with: line)
            #expect(try issues(text).isEmpty, "\(line)")
            return try config(text).routes().map { route in
                "\(route.targets.joined(separator: ",")) warm=\(route.warm) max=\(route.maxRunners.map(String.init) ?? "-") \(route.isOnDemand ? "on demand" : "warm only")"
            }
        }
        #expect(try routes("2") == ["platform,tools warm=2 max=2 warm only", "ios warm=2 max=2 warm only"])
        #expect(try routes("0") == ["platform,tools warm=2 max=4 on demand", "ios warm=0 max=- on demand"])
    }

    @Test func aLinesWarmOverSeveralTargetsKeepsEachWarm() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }TYPEKEYS }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [ios, platform], overrides: [LINE] }
        """
        func text(_ typeKeys: String, _ line: String) -> String {
            yaml.replacingOccurrences(of: "TYPEKEYS", with: typeKeys).replacingOccurrences(of: "LINE", with: line)
        }
        let plain = text("", "{ runnerType: mac, warm: 1 }")
        #expect(try issues(plain).isEmpty)
        let route = try #require(try config(plain).routes().first)
        #expect(route.label == "github work: overrides[0] (mac)")
        #expect(route.warm == 2 && route.warmEach == 1 && !route.warmFromType && route.maxRunners == 2 && !route.isOnDemand)
        let onDemand = try #require(try config(text("", "{ runnerType: mac, warm: 1, maxRunners: 3 }")).routes().first)
        #expect(onDemand.maxRunners == 3 && onDemand.isOnDemand)

        #expect(try messages(text("", "{ runnerType: mac, warm: 1, maxRunners: 1 }")) == [
            "github work: overrides[0] (mac): maxRunners (1) must not be below the 2 VMs this line keeps warm, 1 for each of ios and platform.",
        ])
        #expect(try messages(text(", warm: 2", "{ runnerType: mac, maxRunners: 3 }")) == [
            "github work: overrides[0] (mac): maxRunners (3) must not be below the 4 VMs this line keeps warm, 2 for each of ios and platform.",
        ])
        #expect(try messages(text("", "{ runnerType: mac, organizations: [ios], warm: 2, maxRunners: 1 }")) == [
            "github work: overrides[0] (mac): maxRunners (1) must not be below warm (2).",
        ])
    }

    @Test func aTypesWarmThatNoEntryOffersHasNoEffect() throws {
        let found = try issues("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } } }
          - { name: agent, vm: { source: { type: local, name: other } }, warm: 3, runnerGroup: agents }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        script:
          - { name: pool, runnerType: agent, run: x }
        """)
        #expect(found.filter { $0.message.hasPrefix("runnerType agent:") } == [
            .init(severity: .warning, message: "runnerType agent: warm has no effect, since no github entry offers this type; a script entry keeps its own warm."),
            .init(severity: .warning, message: "runnerType agent: runnerGroup has no effect, since no github entry offers this type."),
        ])
    }

    @Test func aTypesWarmThatLinesSetForEveryTargetHasNoEffect() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, tools], overrides: [LINES] }
        """
        #expect(try issues(yaml.replacingOccurrences(of: "LINES", with: "{ runnerType: mac, warm: 2 }")) == [
            .init(severity: .warning, message: "runnerType mac: warm has no effect, since overrides set warm for every target it reaches; remove it here or there."),
        ])
        #expect(try issues(yaml.replacingOccurrences(of: "LINES", with: "{ runnerType: mac, organizations: [acme], warm: 2 }, { runnerType: mac, organizations: [tools], warm: 0 }")).count == 1)
        #expect(try issues(yaml.replacingOccurrences(of: "LINES", with: "{ runnerType: mac, organizations: [acme], warm: 2 }")).isEmpty)
        #expect(try issues(yaml.replacingOccurrences(of: "LINES", with: "{ runnerType: mac, maxRunners: 3 }")).isEmpty)
    }

    @Test func aTypesMaxRunnersBelowItsWarmIsTodaysError() throws {
        #expect(try typeMessages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 2, maxRunners: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """) == ["runnerType mac: its routes keep 2 VMs warm, above its maxRunners (1)."])
    }

    // A type's maxRunners is one cap over all its VMs, so warm on each target can pass it.
    @Test func theCapMessagesSayThatATypesWarmCountsForEachTarget() throws {
        #expect(try typeMessages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, maxRunners: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [ios, platform] }
        """) == ["runnerType mac: its routes keep 2 VMs warm, above its maxRunners (1). \(Self.typeNote)"])

        #expect(try typeMessages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1, maxRunners: 1 }
        github:
          - { name: one, appId: 1, privateKeyPath: KEY, organizations: [acme] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: KEY, organizations: [ios] }
        """) == ["runnerType mac: its routes keep 2 VMs warm, above its maxRunners (1). \(Self.typeNote)"])

        #expect(try messages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [ios, platform], maxRunners: 1 }
        """) == ["github work: its routes keep 2 VMs warm, above its maxRunners (1). \(Self.typeNote)"])
    }

    @Test func anOnDemandRouteWhoseCapTheWarmVMsFillIsAWarning() throws {
        let yaml = """
        runnerTypes:
          - { name: lin, vm: { source: { type: local, name: golden }, guest: linux }, maxRunners: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, tools], overrides: { lin: [{ organizations: [acme], warm: 1 }, { organizations: [tools], warm: 0 }] } }
        """
        #expect(try issues(yaml).filter { $0.message.hasPrefix("runnerType lin:") } == [.init(
            severity: .warning,
            message: "runnerType lin: its routes keep 1 VM warm, as many as its maxRunners (1), so the on-demand runners of lin on work (tools) never boot. Raise maxRunners on the type, or keep fewer VMs warm."
        )])
        #expect(try typeMessages(yaml.replacingOccurrences(of: "maxRunners: 1", with: "maxRunners: 2"), type: "lin").isEmpty)
        #expect(try typeMessages(yaml.replacingOccurrences(of: ", { organizations: [tools], warm: 0 }", with: ", { organizations: [tools], warm: 1 }").replacingOccurrences(of: "maxRunners: 1", with: "maxRunners: 2"), type: "lin").isEmpty)

        let server = """
        runnerTypes:
          - { name: lin, vm: { source: { type: local, name: golden }, guest: linux }, maxRunners: 4 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, tools], maxRunners: 1, overrides: { lin: { organizations: [acme], warm: 1 } } }
        """
        #expect(try issues(server).filter { $0.message.hasPrefix("github work: its routes") } == [.init(
            severity: .warning,
            message: "github work: its routes keep 1 VM warm, as many as its maxRunners (1), so the on-demand runners of lin on work (tools) never boot. Raise maxRunners on this entry, or keep fewer VMs warm."
        )])
        #expect(try messages(server.replacingOccurrences(of: "maxRunners: 1, ", with: "")).filter { $0.hasPrefix("github work: its routes") }.isEmpty)
    }

    // The warning about the macOS slots already names these routes, so the cap does not name them again.
    @Test func anOnDemandMacOSRouteThatTheWarmVMsLeaveNoSlotIsNamedOnce() throws {
        let config = try config("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, warm: 1, maxRunners: 2 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, tools, apps], overrides: { mac: { organizations: [apps], warm: 0 } } }
        """)
        let validator = ConfigValidator()
        #expect(!validator.validate(config).contains { $0.message.contains("never boot") })
        #expect(validator.validateMacOSGuests(config).contains { $0.message.contains("the on-demand macOS runners of mac never boot") })
    }

    @Test func withOnlyTheCapNamesTheRoutesTheSlotsNoLongerDo() throws {
        let config = try config("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
          - { name: app, vm: { source: { type: local, name: golden }, guest: macos }, maxRunners: 1 }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme, tools], overrides: { mac: { organizations: [acme], warm: 1 }, app: [{ organizations: [acme], warm: 1 }, { organizations: [tools], warm: 0 }] } }
        """)
        let validator = ConfigValidator()
        let cap = "runnerType app: its routes keep 1 VM warm, as many as its maxRunners (1), so the on-demand runners of app on work (tools) never boot. Raise maxRunners on the type, or keep fewer VMs warm."
        #expect(!validator.validate(config).contains { $0.message == cap })
        #expect(validator.validate(config, only: ["app"]).contains { $0.message == cap })
        #expect(!validator.validateMacOSGuests(config, only: ["app"]).contains { $0.message.contains("never boot") })
    }

    @Test func aTypesRunnerGroupMustNotBeEmpty() throws {
        #expect(try typeMessages("""
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, runnerGroup: " " }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """) == ["runnerType mac: runnerGroup must not be empty when set."])
    }

    // Repository runners always join the default group, so only the organizations take the type's group.
    @Test func aTypesRunnerGroupAppliesInEveryEntryWithOrganizations() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, runnerGroup: macos }
        github:
          - { name: repos, appId: 1, privateKeyPath: KEY, repositories: [someone/tool] }
          - { name: two, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: KEY, organizations: [ios, platform] }
          - { name: three, serverUrl: https://other.ghe.com, appId: 3, privateKeyPath: KEY, organizations: [acme], repositories: [team/app] }
        """
        #expect(try issues(yaml).isEmpty)
        #expect(try config(yaml).routes().map { "\($0.server) \($0.targetsText)" } == [
            "repos someone/tool",
            "two ios, platform (group macos)",
            "three acme (group macos), team/app",
        ])
    }

    @Test func aTypesRunnerGroupOnlyForRepositoriesIsRefused() throws {
        let one = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, runnerGroup: macos }
        github:
          - { name: repos, appId: 1, privateKeyPath: KEY, repositories: [someone/tool, someone/app] }

        """
        let refusal = "runnerType mac: runnerGroup needs an organization, but this type is offered only to repositories, whose runners always register in the default group; remove it."
        #expect(try typeMessages(one) == [refusal])
        #expect(try typeMessages(one + """
          - { name: more, serverUrl: https://example.ghe.com, appId: 2, privateKeyPath: KEY, repositories: [team/app] }
        """) == [refusal])
    }

    @Test func aLineReadsTheTypesWarmForItsTokenAndIdleTimeoutChecks() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } }, warm: 1TYPEKEYS }
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme], overrides: [LINE] }
        """
        func found(_ typeKeys: String, _ line: String) throws -> [String] {
            try messages(yaml.replacingOccurrences(of: "TYPEKEYS", with: typeKeys).replacingOccurrences(of: "LINE", with: line))
        }
        #expect(try found("", "{ runnerType: mac, registration: token }") == [
            "github work: overrides[0] (mac): registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config.",
        ])
        #expect(try found(", maxRunners: 2", "{ runnerType: mac, registration: token }") == [
            "github work: overrides[0] (mac): registration: token needs every VM of this line to be warm; set warm and leave maxRunners out or at warm, or use jit.",
        ])
        #expect(try found("", "{ runnerType: mac, idleTimeout: 10m }") == [
            "github work: overrides[0] (mac): idleTimeout has no effect, since this line keeps 1 warm and boots none on demand.",
        ])
        #expect(try found(", maxRunners: 2", "{ runnerType: mac, idleTimeout: 10m }").isEmpty)
        #expect(try found("", "{ runnerType: mac, maxRunners: 1 }").isEmpty)
    }

    @Test func namesThatLookLikeOnDemandVMsAreRefused() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: MAC-OD2 } } }
          - { name: mac-od1, vm: { source: { type: local, name: other } } }
          - { name: mac-odd, vm: { source: { type: local, name: third } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [mac] }
        """
        let found = try messages(yaml)
        #expect(found.contains("runnerType mac-od1 is named 'mac-od1', which could clash with the on-demand VMs of mac (mac-od<n>); rename one of them."))
        #expect(found.contains("the local vm.source.name of mac is named 'MAC-OD2', which could clash with the on-demand VMs of mac (mac-od<n>); rename one of them."))
        #expect(!found.contains { $0.contains("'mac-odd'") })

        let warm = yaml.replacingOccurrences(of: "offers: [mac] }", with: "offers: [mac], overrides: [{ runnerType: mac, warm: 1 }] }")
        #expect(!(try messages(warm)).contains { $0.contains("could clash") })
    }

    @Test func namesThatLookLikeWarmVMsOfATypeAreRefused() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: MAC-WARM2 } } }
          - { name: mac-warm1, vm: { source: { type: local, name: other } } }
          - { name: mac-warmer, vm: { source: { type: local, name: third } } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme], offers: [mac], overrides: [{ runnerType: mac, warm: 1 }] }
        """
        let found = try messages(yaml)
        #expect(found.contains("runnerType mac-warm1 is named 'mac-warm1', which could clash with the warm VMs of mac (mac-warm<n>); rename one of them."))
        #expect(found.contains("the local vm.source.name of mac is named 'MAC-WARM2', which could clash with the warm VMs of mac (mac-warm<n>); rename one of them."))
        #expect(!found.contains { $0.contains("'mac-warmer'") || $0.contains("on-demand VMs") })

        let onDemand = yaml.replacingOccurrences(of: ", overrides: [{ runnerType: mac, warm: 1 }]", with: "")
        #expect(!(try messages(onDemand)).contains { $0.contains("warm VMs") })
    }

    @Test func todaysChecksRunOnTheResolvedTypes() throws {
        let found = try messages("""
        pollInterval: soon
        defaults:
          vm:
            hardware: { ramGb: 0 }
          preRun: " "
          idleTimeout: 0m
        runnerTypes:
          - { name: nosource }
          - { name: small, vm: { source: { type: oci, image: ghcr.io/acme/vm:1, refresh: 1h } }, maxRunners: 0 }
          - { name: big, vm: { source: { type: oci, image: ghcr.io/acme/vm:1, refresh: 1d }, hardware: { ramGb: 16 } }, idleTimeout: later }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme], pollInterval: 0s, overrides: [{ runnerType: small, maxRunners: 2 }] }
        """)
        let interval = ConfigDuration.acceptedForms
        #expect(found.contains("pollInterval must be an interval, not 'soon'. An interval is \(interval)"))
        #expect(found.contains("defaults: idleTimeout must be an interval, not '0m'. An interval is \(interval)"))
        #expect(found.contains("runnerType nosource: vm.source is required, here or in defaults.vm."))
        #expect(found.contains("runnerType small: vm.hardware.ramGb must be greater than 0."))
        #expect(found.contains("runnerType small: maxRunners must be greater than 0."))
        #expect(found.contains("runnerType small: preRun must not be empty when provided."))
        #expect(!found.contains("runnerType big: vm.hardware.ramGb must be greater than 0."))
        #expect(found.contains("runnerType big: idleTimeout must be an interval, not 'later'. An interval is \(interval)"))
        #expect(found.contains("github github.com: pollInterval must be an interval, not '0s'. An interval is \(interval)"))
        #expect(!found.contains { $0.contains("above the type's maxRunners") })
        #expect(found.contains("runners sharing image ghcr.io/acme/vm:1 set different vm.source.refresh values (small: 1h, big: 1d); they share one schedule, so the most frequent one applies to all of them."))
    }

    @Test func privateKeyReadableByOthersWarns() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key)
        let found = try messages(types + """
        github:
          - { name: work, appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """)
        #expect(found.contains("github work: privateKeyPath is accessible by other users (mode 644); run chmod 600 \(key)."))
    }

    @Test func defaultsWithoutRunnerTypesWarns() throws {
        let found = try issues("""
        defaults:
          vm: { hardware: { ramGb: 0 } }
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        """)
        #expect(found == [
            .init(severity: .error, message: "github lists servers, but runnerTypes is empty; define the types they offer under runnerTypes."),
            .init(severity: .warning, message: "defaults applies only to runnerTypes entries, and this file defines none, so nothing reads it."),
        ])
    }

    @Test func scriptNamesMustDifferFromLocalSourcesOfTypes() throws {
        let found = try messages(types + """
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        script:
          - { name: m27, runnerType: macos-26, run: "true" }
        """)
        #expect(found.contains("script m27: name must differ from every local vm.source.name."))
    }

    @Test func warmMacOSRoutesCountTowardTheSlots() throws {
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let yaml = types.replacingOccurrences(of: "name: m15 } }", with: "name: m15 }, guest: linux }") + """
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [ios, platform]
            offers: [macos-27, macos-26, macos-15]
            overrides:
              - { runnerType: macos-27, organizations: [ios], warm: 1 }
              - { runnerType: macos-26, organizations: [ios], warm: 1 }
              - { runnerType: macos-15, organizations: [ios], warm: 1 }
        script:
          - { name: one-mac, runnerType: mac, run: "true" }
        """
        let config = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
        let issues = ConfigValidator(detector: detector).validateMacOSGuests(config)
        #expect(issues == [
            .init(severity: .warning, message: "warm VMs that may boot macOS (macos-27 on work (ios), macos-26 on work (ios), script one-mac) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of macos-27 on work (ios), macos-26 on work (ios) yet. If they boot macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."),
            .init(severity: .warning, message: "warm macOS VMs (macos-27 on work (ios), macos-26 on work (ios), script one-mac) take every macOS slot, so the on-demand macOS runners of macos-27, macos-26 never boot while they run. Lower warm, or make some of them on demand, to leave a slot free."),
        ])
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(config, only: ["one-mac", "macos-27"]) == [
            .init(severity: .warning, message: "warm macOS VMs (macos-27 on work (ios), script one-mac) take every macOS slot, so the on-demand macOS runners of macos-27 never boot while they run. Lower warm, or make some of them on demand, to leave a slot free."),
        ])

        let stated = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key).replacingOccurrences(of: "name: m27 } }", with: "name: m27 }, guest: macos }").replacingOccurrences(of: "name: m26 } }", with: "name: m26 }, guest: macos }")).path)
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(stated).first == .init(
            severity: .error,
            message: "warm macOS VMs (macos-27 on work (ios), macos-26 on work (ios), script one-mac) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."
        ))
    }

    // A Mac runs two macOS VMs, so a type's warm on three organizations is refused, with the way to keep only some warm.
    @Test func threeWarmMacOSTargetsAreRefused() throws {
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let yaml = """
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: golden }GUEST }, warm: 1TYPEKEYS }
        github:
          - { name: work, serverUrl: https://example.ghe.com, appId: 1, privateKeyPath: KEY, organizations: [TARGETS] }
        """
        func found(guest: String = ", guest: macos", _ typeKeys: String = "", _ targets: String = "my-org, other-org, app-team") throws -> [ConfigValidationIssue] {
            let text = yaml.replacingOccurrences(of: "GUEST", with: guest).replacingOccurrences(of: "TYPEKEYS", with: typeKeys).replacingOccurrences(of: "TARGETS", with: targets)
            return ConfigValidator(detector: detector).validateMacOSGuests(try config(text))
        }

        #expect(try found() == [.init(
            severity: .error,
            message: "warm macOS VMs (macos-xcode on work (1 each for my-org, other-org, app-team)) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm. \(Self.typeNote)"
        )])
        #expect(try found(guest: "") == [.init(
            severity: .warning,
            message: "warm VMs that may boot macOS (macos-xcode on work (1 each for my-org, other-org, app-team)) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of macos-xcode on work (1 each for my-org, other-org, app-team) yet. If it boots macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it. \(Self.typeNote)"
        )])
        #expect(try found(", maxRunners: 3", "my-org, other-org") == [.init(
            severity: .warning,
            message: "warm macOS VMs (macos-xcode on work (1 each for my-org, other-org)) take every macOS slot, so the on-demand macOS runners of macos-xcode never boot while they run. Lower warm, or make some of them on demand, to leave a slot free. \(Self.typeNote)"
        )])
        #expect(try found("", "my-org, other-org").isEmpty)
        #expect(try found(", maxRunners: 2", "my-org, other-org").isEmpty)

        let someWarm = try config("""
        runnerTypes:
          - { name: macos-xcode, vm: { source: { type: local, name: golden }, guest: macos } }
        github:
          - name: work
            serverUrl: https://example.ghe.com
            appId: 1
            privateKeyPath: KEY
            organizations: [my-org, other-org, app-team]
            overrides: [{ runnerType: macos-xcode, organizations: [my-org], warm: 1 }]
        """)
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(someWarm).isEmpty)
    }
}
