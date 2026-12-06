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
        #expect(try issues(yaml) == [.runnersSection])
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
        runners:
          - name: LINT
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """)
        #expect(found.contains("runnerType lint: name is also used by runner LINT; names must be unique across runnerTypes and runners, ignoring case."))
        #expect(found.contains("runnerType big mac: name may only contain letters, digits, '-', '_' and '.', since it becomes a runner label and part of VM names."))
        #expect(found.contains("runnerType team/mac:27: name may only contain letters, digits, '-', '_' and '.', since it becomes a runner label and part of VM names."))
        #expect(!found.contains { $0.hasPrefix("runnerType macos-27_xcode.2: name") })
        #expect(found.contains("runnerType big-mac: name is also used by runnerType BIG-MAC; names must be unique across runnerTypes and runners, ignoring case."))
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
        let bothBoot = "and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm with overrides lines, or list it in one entry."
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
            "github more: organization 'acme' on https://github.com is also listed in github burst, and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm with overrides lines, or list it in one entry.",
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
            "github org: repository 'acme/app' on https://github.com, whose organization this entry lists, is also listed in github repo, and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm with overrides lines, or list it in one entry.",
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

    @Test func warmLinesNeedOneTargetAndRoomUnderEveryCap() throws {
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
        #expect(found.contains("github work: overrides[0] (mac): warm: 1 needs exactly one target, but this line covers ios, platform, ios/app."))
        #expect(found.contains("github work: overrides[1] (mac): ios is already covered by overrides[0]; two lines for one type must not cover the same target."))
        #expect(found.contains("github work: overrides[2] (mac): maxRunners (1) must not be below warm (2)."))
        #expect(found.contains("github work: overrides[3] (capped): runnerGroup needs an organization in this line; repository runners always register in the default group."))
        #expect(found.contains("github work: overrides[4] (capped): covers no target; list some of the server's organizations or repositories, or leave both out."))
        #expect(found.contains("github work: overrides[3] (capped): maxRunners (3) is above the type's maxRunners (2), which still applies."))
        #expect(found.contains("github work: linux: an on-demand Linux route needs a cap, so a burst of jobs cannot boot one VM each; set maxRunners on the type, the server or an overrides line."))
        #expect(found.contains("github work: overrides[1] (mac): idleTimeout has no effect, since this line keeps 1 warm and boots none on demand."))
        #expect(found.contains("github work: overrides[5]: runnerType is required."))
        #expect(found.contains("github work: overrides[6] (linux): warm must be 0 or more."))
        #expect(found.contains("github work: overrides[6] (linux): maxRunners must be greater than 0."))
        #expect(found.contains("github work: overrides[6] (linux): runnerGroup must not be empty when set."))
        #expect(found.contains("runnerType mac: its routes keep 4 VMs warm, above its maxRunners (1)."))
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
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """
        #expect(try messages(githubOnly) == [ConfigValidator.runnersSectionWarning, "github lists servers, but runnerTypes is empty; define the types they offer under runnerTypes."])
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
        #expect(onDemand.contains("github work: registration: token needs every route here to be warm, but macos-27 boots on demand, which needs jit; set registration: token on the overrides lines that keep VMs warm instead, or registration: jit on an overrides line for it."))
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
        #expect(plain.contains("github work: registration: token needs every route here to be warm, but macos-26 boots on demand, which needs jit; set registration: token on the overrides lines that keep VMs warm instead, or registration: jit on an overrides line for it."))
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
        runners:
          - name: mac-warm3
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """
        let found = try messages(yaml)
        #expect(found.contains("runnerType mac-warm1 is named 'mac-warm1', which could clash with the warm VMs of mac (mac-warm<n>); rename one of them."))
        #expect(found.contains("the local vm.source.name of mac is named 'MAC-WARM2', which could clash with the warm VMs of mac (mac-warm<n>); rename one of them."))
        #expect(found.contains("runner mac-warm3 is named 'mac-warm3', which could clash with the warm VMs of mac (mac-warm<n>); rename one of them."))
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
        runners:
          - name: slot
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """)
        #expect(found == [.runnersSection, .init(severity: .warning, message: "defaults applies only to runnerTypes entries, and this file defines none, so nothing reads it.")])
    }

    @Test func runnerNamesMustDifferFromLocalSourcesOfTypes() throws {
        let found = try messages(types + """
        github:
          - { appId: 1, privateKeyPath: KEY, organizations: [acme] }
        runners:
          - name: m27
            vm: { source: { type: local, name: golden } }
            provisioner: { type: script, config: { run: "true" } }
        """)
        #expect(found.contains("runner m27: runner name must differ from every local vm.source.name."))
    }

    @Test func warmMacOSRoutesCountTowardTheSlots() throws {
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let yaml = types.replacingOccurrences(of: "name: m15 } }", with: "name: m15 }, guest: linux }") + """
        github:
          - name: work
            appId: 1
            privateKeyPath: KEY
            organizations: [ios, platform]
            overrides:
              - { runnerType: macos-27, organizations: [ios], warm: 1 }
              - { runnerType: macos-26, organizations: [ios], warm: 1 }
              - { runnerType: macos-15, organizations: [ios], warm: 1 }
        runners:
          - name: mac
            vm: { source: { type: local, name: golden }, guest: macos }
            provisioner: { type: script, config: { run: "true" } }
        """
        let config = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
        let issues = ConfigValidator(detector: detector).validateMacOSGuests(config)
        #expect(issues == [
            .init(severity: .warning, message: "warm VMs that may boot macOS (runner mac, macos-27 on work (ios), macos-26 on work (ios)) add up to 3, but a Mac runs at most 2 macOS VMs at a time. sand cannot tell the guest of macos-27 on work (ios), macos-26 on work (ios) yet. If they boot macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."),
            .init(severity: .warning, message: "warm macOS VMs (runner mac, macos-27 on work (ios), macos-26 on work (ios)) take every macOS slot, so the on-demand macOS runners of macos-27, macos-26 never boot while they run. Lower warm, or make some of them on demand, to leave a slot free."),
        ])
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(config, only: ["mac", "macos-27"]) == [
            .init(severity: .warning, message: "warm macOS VMs (runner mac, macos-27 on work (ios)) take every macOS slot, so the on-demand macOS runners of macos-27 never boot while they run. Lower warm, or make some of them on demand, to leave a slot free."),
        ])

        let stated = try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key).replacingOccurrences(of: "name: m27 } }", with: "name: m27 }, guest: macos }").replacingOccurrences(of: "name: m26 } }", with: "name: m26 }, guest: macos }")).path)
        #expect(ConfigValidator(detector: detector).validateMacOSGuests(stated).first == .init(
            severity: .error,
            message: "warm macOS VMs (runner mac, macos-27 on work (ios), macos-26 on work (ios)) add up to 3, but a Mac runs at most 2 macOS VMs at a time. Lower warm, or make some of them on demand, so that at most 2 are warm."
        ))
    }
}
