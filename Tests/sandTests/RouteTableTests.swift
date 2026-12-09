import ArgumentParser
import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RouteTableTests {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private func fixture(_ name: String) throws -> Config {
        try Config.load(path: Self.fixtures.appendingPathComponent(name).path)
    }

    // The README's runner types example with a script entry next to its routes, so the table and --only cover both.
    private func runnerTypesWithLint() throws -> Config {
        let fixture = try String(contentsOf: Self.fixtures.appendingPathComponent("sample_runner_types_config.yml"), encoding: .utf8)
        let yaml = fixture.replacingOccurrences(
            of: "\ngithub:",
            with: "  - { name: linter, vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest } } }\n\ngithub:"
        ) + """

            script:
              - { name: lint, runnerType: linter, run: ./lint.sh }

            """
        return try Config.load(path: writeTempFile(contents: yaml).path)
    }

    @Test func fullFixtureKeepsEveryNewKey() throws {
        let config = try fixture("sample_runner_types_full_config.yml")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(config.keyIssues.isEmpty)
        #expect(config.pollInterval == "1m")

        let defaults = try #require(config.defaults)
        #expect(defaults.vm?.hardware?.cpuCores == 4)
        #expect(defaults.vm?.runnerCache == .linked)
        #expect(defaults.vm?.runnerCacheFolder == "\(home)/.cache/sand/actions-runner")
        #expect(config.host?.caches?.runner == "\(home)/.cache/sand/actions-runner")
        #expect(defaults.vm?.ssh?.user == "admin")
        #expect(defaults.preRun == "echo \"before every VM\"")
        #expect(defaults.postRun == "echo \"after every VM\"")
        #expect(defaults.healthCheck?.delay == 60)
        #expect(defaults.labels == LabelChange(add: ["office"]))
        #expect(defaults.idleTimeout == "5m")

        let mac = config.runnerTypes[0]
        #expect(mac.name == "macos-26")
        #expect(mac.runnerName == "mac-1-macos-26")
        #expect(mac.vm?.guest == "macos")
        #expect(mac.vm?.mounts?.first?.hostPath == "\(home)/.cache/sand/gha-cache")
        #expect(mac.vm?.source?.refresh == "1d")
        #expect(mac.vm?.hardware?.display == Config.Display(width: 1920, height: 1200, unit: .px, refit: true))
        #expect(mac.vm?.hardware?.audio == false)
        #expect(mac.vm?.run == Config.RunOptions(noGraphics: true, noClipboard: true, nested: false, rootDiskOpts: "caching=cached"))
        #expect(mac.vm?.diskSizeGb == 120)
        #expect(mac.preRun == "echo \"macos-26 only\"")
        #expect(mac.postRun == "echo \"macos-26 done\"")
        #expect(mac.healthCheck?.delay == 360)
        #expect(mac.labels == LabelChange(add: ["xcode"], remove: ["office"]))
        #expect(mac.maxRunners == 2)
        #expect(mac.idleTimeout == "10m")

        let server = config.github[0]
        #expect(server.resolvedName == "dotcom")
        #expect(server.appId == 111111)
        #expect(server.privateKeyPath == "\(home)/.config/sand/dotcom.pem")
        #expect(server.organizations == ["my-org"])
        #expect(server.repositories == ["someone/tool"])
        #expect(server.runnerGroup == "macos")
        #expect(server.labels == LabelChange(add: ["dotcom"]))
        #expect(server.maxRunners == 3)
        #expect(server.pollInterval == "30s")
        #expect(server.registration == .jit)
        #expect(server.offers == ["macos-26", "ubuntu"])
        #expect(config.github[1].serverUrl == "https://example.ghe.com")

        let line = try #require(server.overrides.first)
        #expect(line.runnerType == "macos-26")
        #expect(line.organizations == ["my-org"])
        #expect(line.repositories == [])
        #expect(line.runnerGroup == "macos-26")
        #expect(line.labels == LabelChange(add: ["release"], name: false))
        #expect(line.warm == 1)
        #expect(line.maxRunners == 2)
        #expect(line.idleTimeout == "15m")
        #expect(line.registration == .jit)

        let ubuntu = config.runnerTypes[1]
        #expect(ubuntu.vm?.run == Config.RunOptions(
            noGraphics: true, noClipboard: false, nested: false,
            softnet: true, softnetAllow: ["out proto tcp @host port 8080"], softnetBlock: ["10.0.0.0/8"], softnetBlockHost: false
        ))
        #expect(config.runnerTypes[2].vm?.ssh == Config.SSH(user: "admin", password: "admin", port: 22, connectMaxRetries: 60, verify: .required, agentTimeout: "3m"))
    }

    @Test func ownerExampleTable() throws {
        let config = try runnerTypesWithLint()
        #expect(RouteTable.lines(config, routes: config.routes()) == [
            "Routes:",
            "",
            "github.com  https://github.com, app Iv23liExampleClient0, polls every 30s",
            "  macos-27  my-org, someone/tool  warm 0  max -       idle 5m",
            "            labels self-hosted, macOS, ARM64, sand, macos-27",
            "  macos-26  my-org, someone/tool  warm 0  max -       idle 5m",
            "            labels self-hosted, macOS, ARM64, sand, macos-26",
            "  ubuntu    my-org, someone/tool  warm 0  max type 4  idle 5m",
            "            labels self-hosted, Linux, ARM64, sand, ubuntu",
            "",
            "work  https://example.ghe.com, app Iv23liExampleWorkApp, polls every 15s",
            "  macos-27  ios, platform (group macos-27)  warm 0  max 1       idle 5m",
            "            labels self-hosted, macOS, ARM64, sand, macos-27, xcode",
            "  macos-26  ios, platform (group macos)     warm 0  max -       idle 5m",
            "            labels self-hosted, macOS, ARM64, sand, macos-26",
            "  macos-15  platform (group macos)          warm 0  max -       idle 5m",
            "            labels self-hosted, macOS, ARM64, sand, macos-15",
            "  macos-15  ios (group macos)               warm 1  max 1",
            "            labels self-hosted, macOS, ARM64, sand, macos-15",
            "  ubuntu    ios, platform (group macos)     warm 0  max type 4  idle 5m",
            "            labels self-hosted, Linux, ARM64, sand, ubuntu",
            "",
            "script",
            "  lint  linter  warm 1",
        ])
    }

    // On a Mac that has pulled none of its images, the same table shows the labels as sand knows them then.
    @Test func ownerExampleTableBeforeAnyPull() throws {
        let config = try runnerTypesWithLint()
        let detector = GuestOSDetector(tartHome: try TemporaryFolders.make("tart"))
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:), notPulled: detector.notPulled))
        #expect(Array(lines.prefix(6)) == [
            "Routes:",
            "",
            "github.com  https://github.com, app Iv23liExampleClient0, polls every 30s",
            "  macos-27  my-org, someone/tool  warm 0  max -       idle 5m",
            "            labels self-hosted, ARM64, sand, macos-27",
            "  macos-26  my-org, someone/tool  warm 0  max -       idle 5m",
        ])
        #expect(lines.contains("            labels self-hosted, Linux, ARM64, sand, ubuntu"))
        #expect(Array(lines.suffix(4)) == [
            "",
            "The images of macos-27, macos-26, macos-15 are not pulled yet, so their labels",
            "leave out the OS until sand run pulls them, and until then they count as macOS",
            "VMs for the limit of two. Set vm.guest to have the OS label at once.",
        ])
    }

    // sand validate's warning names a guest sand cannot read for any other reason, so the table adds no note for it.
    @Test func aGuestSandCannotReadForAnotherReasonGetsNoNote() throws {
        let tart = try TemporaryFolders.make("tart")
        let config = try Config.load(path: writeTempFile(contents: """
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden } }
            github:
              - serverUrl: https://example.ghe.com
                clientId: Iv23liExampleWorkApp
                privateKeyPath: /tmp/work.pem
                organizations: [my-org]
            """).path)
        let detector = GuestOSDetector(tartHome: tart)
        let lines = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:), notPulled: detector.notPulled))
        #expect(lines.last?.hasSuffix(" labels self-hosted, macOS, ARM64, sand, mac") == true)
        #expect(!lines.contains { $0.contains("guest") })
    }

    // A type that keeps its own warm has one route, whose cap is the type's, so the cap is shown once.
    @Test func aTypesWarmShowsItsCapOnce() throws {
        let config = try fixture("sample_runner_types_one_target.yml")
        #expect(RouteTable.lines(config, routes: config.routes()) == [
            "Routes:",
            "",
            "example.ghe.com  https://example.ghe.com, app Iv23liExampleWorkApp, polls every 30s",
            "  macos-xcode  my-org (group macos)  warm 1  max 2  idle 5m",
            "               labels self-hosted, macOS, ARM64, sand, macos-xcode",
        ])

        let lineCap = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos }, warm: 1, maxRunners: 3 }
        github:
          - { name: work, appId: 1, privateKeyPath: /k.pem, organizations: [acme], overrides: [{ runnerType: mac, maxRunners: 2 }] }
        """).path)
        #expect(RouteTable.lines(lineCap, routes: lineCap.routes()).dropFirst(3).first == "  mac  acme  warm 1  max 2, type 3  idle 5m")
    }

    // The setup script reads "warm <n>" followed by "  max", so what each target keeps goes at the end of the row.
    @Test func aWarmRouteOverSeveralTargetsShowsEach() throws {
        let config = try fixture("sample_runner_types_type_warm.yml")
        #expect(RouteTable.lines(config, routes: config.routes()) == [
            "Routes:",
            "",
            "example.ghe.com  https://example.ghe.com, app Iv23liExampleWorkApp, polls every 30s",
            "  macos-xcode  my-org, other-org (group macos)  warm 2  max 2  (warm 1 for each target)",
            "               labels self-hosted, macOS, ARM64, sand, macos-xcode",
        ])

        let type = """
        runnerTypes:
          - { name: ubuntu, vm: { source: { type: local, name: golden }, guest: linux }, warm: 1, maxRunners: 4 }
        github:

        """
        func row(_ entries: String) throws -> [String] {
            let config = try Config.load(path: writeTempFile(contents: type + entries).path)
            return RouteTable.lines(config, routes: config.routes()).filter { $0.hasPrefix("  ubuntu") }
        }
        #expect(try row("""
          - { name: work, serverUrl: https://example.ghe.com, clientId: Iv23liExampleWorkApp, privateKeyPath: /k.pem, organizations: [my-org, other-org] }
        """) == ["  ubuntu  my-org, other-org  warm 2  max 4  idle 5m  (warm 1 for each target)"])
        #expect(try row("""
          - { name: work, serverUrl: https://example.ghe.com, clientId: Iv23liExampleWorkApp, privateKeyPath: /k.pem, repositories: [my-org/app, my-org/web] }
        """) == ["  ubuntu  my-org/app, my-org/web  warm 2  max 4  idle 5m  (warm 1 for each target)"])
        #expect(try row("""
          - { name: dotcom, clientId: Iv23liExampleDotcom, privateKeyPath: /k.pem, organizations: [my-org] }
          - { name: work, serverUrl: https://example.ghe.com, clientId: Iv23liExampleWorkApp, privateKeyPath: /k.pem, organizations: [app-team] }
        """) == [
            "  ubuntu  my-org  warm 1  max 3, type 4  idle 5m",
            "  ubuntu  app-team  warm 1  max 3, type 4  idle 5m",
        ])
    }

    @Test func onlyLimitsTheTableToTheNamedTypesAndEntries() throws {
        let config = try fixture("sample_runner_types_full_config.yml")
        #expect(RouteTable.lines(config, routes: config.routes(), only: ["UBUNTU"]) == [
            "Routes:",
            "",
            "dotcom  https://github.com, app 111111, polls every 30s",
            "  ubuntu  my-org (group macos), someone/tool  warm 0  max type 4, server 3  idle 5m",
            "          labels self-hosted, Linux, ARM64, sand, ubuntu, office, dotcom",
            "",
            "work  https://example.ghe.com, app 42, polls every 1m",
            "  ubuntu  ios, platform  warm 0  max type 4  idle 5m",
            "          labels self-hosted, Linux, ARM64, sand, ubuntu, office",
        ])
    }

    @Test func theFullFixturesTableEndsWithItsScriptEntryAndKeepsItsOtherRows() throws {
        let config = try fixture("sample_runner_types_full_config.yml")
        let text = try String(contentsOf: Self.fixtures.appendingPathComponent("sample_runner_types_full_config.yml"), encoding: .utf8)
        let start = try #require(text.range(of: "\n# One entry per pool of agents"))
        let without = String(text[..<start.lowerBound]) + "\n"
        let plain = try Config.load(path: writeTempFile(contents: without).path)
        let rows = ["", "script", "  buildkite  ubuntu-agent  warm 1", "", "stopAfter", "  ubuntu-agent  50 runs, counted across buildkite"]

        #expect(plain.script.isEmpty && !RouteTable.lines(plain, routes: plain.routes()).isEmpty)
        #expect(RouteTable.lines(config, routes: config.routes()) == RouteTable.lines(plain, routes: plain.routes()) + rows)
        #expect(RouteTable.lines(config, routes: config.routes(), only: ["buildkite"]) == ["Routes:"] + rows)
    }

    // One count serves all of a type's warm loops, so it is shown once with every loop that draws on it.
    @Test func aTypesStopAfterIsShownOnceWithTheScriptEntriesAndWarmRoutesThatShareIt() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        let config = try Config.load(data: Data("""
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden }, guest: linux }, stopAfter: 7 }
        github:
          - { name: work, appId: 1, privateKeyPath: \(key.path), organizations: [acme], offers: [agent], overrides: [{ runnerType: agent, warm: 1, maxRunners: 1 }] }
        script:
          - { name: pool, runnerType: agent, run: x, warm: 2 }
          - { name: other, runnerType: agent, run: y }
          - { name: idle, runnerType: agent, run: z, warm: 0 }
        """.utf8))
        let lines = RouteTable.lines(config, routes: config.routes())

        #expect(Array(lines.suffix(7)) == [
            "script",
            "  pool   agent  warm 2",
            "  other  agent  warm 1",
            "  idle   agent  warm 0",
            "",
            "stopAfter",
            "  agent  7 runs, counted across pool, other, agent on work",
        ])
        #expect(ConfigValidator().validate(config).filter { $0.severity == .error }.isEmpty)
    }

    // Entries on one server with one App share one read of the queue, at the shortest pollInterval among them.
    @Test func entriesThatShareAReadOfTheQueueShowTheIntervalTheyArePolledAt() throws {
        let key = try writeTempFile(contents: "key", suffix: ".pem")
        func config(fast: String, slow: String, server: String = "https://example.ghe.com", app: Int = 1) throws -> Config {
            try Config.load(data: Data("""
            runnerTypes:
              - { name: macos-xcode, vm: { source: { type: local, name: golden }, guest: macos } }
            github:
              - { name: fast, serverUrl: https://example.ghe.com, appId: 1, privateKeyPath: \(key.path), organizations: [my-org]\(fast) }
              - { name: slow, serverUrl: \(server), appId: \(app), privateKeyPath: \(key.path), organizations: [other-org]\(slow) }
            """.utf8))
        }
        func headers(_ config: Config) -> [String] {
            RouteTable.lines(config, routes: config.routes()).filter { $0.hasPrefix("fast ") || $0.hasPrefix("slow ") }
        }
        func warnings(_ config: Config) -> [String] {
            ConfigValidator().validate(config).map(\.message).filter { $0.contains("is not used") }
        }

        let shared = try config(fast: ", pollInterval: 15s", slow: ", pollInterval: 5m")
        #expect(headers(shared) == [
            "fast  https://example.ghe.com, app 1, polls every 15s",
            "slow  https://example.ghe.com, app 1, polls every 15s",
        ])
        #expect(warnings(shared) == [
            "github slow: pollInterval 5m is not used, since github fast is on the same server with the same App and they share one read of the queue, every 15s; set one pollInterval for both.",
        ])
        let inherited = try config(fast: ", pollInterval: 15s", slow: "")
        #expect(headers(inherited).last == "slow  https://example.ghe.com, app 1, polls every 15s")
        #expect(warnings(inherited) == [
            "github slow: pollInterval 30s is not used, since github fast is on the same server with the same App and they share one read of the queue, every 15s; set one pollInterval for both.",
        ])

        let agreeing = try config(fast: ", pollInterval: 1m", slow: ", pollInterval: 60s")
        #expect(headers(agreeing) == [
            "fast  https://example.ghe.com, app 1, polls every 1m",
            "slow  https://example.ghe.com, app 1, polls every 60s",
        ])
        #expect(warnings(agreeing).isEmpty)
        let otherServer = try config(fast: ", pollInterval: 15s", slow: ", pollInterval: 5m", server: "https://github.com")
        #expect(headers(otherServer).last == "slow  https://github.com, app 1, polls every 5m")
        #expect(warnings(otherServer).isEmpty)
        let otherApp = try config(fast: ", pollInterval: 15s", slow: ", pollInterval: 5m", app: 2)
        #expect(headers(otherApp).last == "slow  https://example.ghe.com, app 2, polls every 5m")
        #expect(warnings(otherApp).isEmpty)
    }

    @Test func aConfigWithOnlyScriptEntriesShowsThemAlone() throws {
        let config = try fixture("sample_script_config.yml")
        #expect(RouteTable.lines(config, routes: config.routes()) == ["Routes:", "", "script", "  buildkite  buildkite-mac  warm 2"])
    }

    @Test func onlyNamesMustExist() throws {
        let config = try runnerTypesWithLint()
        #expect(ConfigValidator().validateOnly(["ubuntu", "LINT", "macos-72"], config: config) == [
            .init(severity: .error, message: "--only: unknown runner type or script entry 'macos-72'; known: macos-27, macos-26, macos-15, ubuntu, linter, lint."),
        ])
        let command = try Validate.parse(["--config", Self.fixtures.appendingPathComponent("sample_script_config.yml").path, "--only", "nope", "--only", "buildkite"])
        #expect(command.only == ["nope", "buildkite"])
        #expect(throws: ExitCode(1)) { try command.run() }
    }

    @Test func onlyLimitsWhatSandRunStarts() throws {
        let config = try runnerTypesWithLint()
        let lint = RunPlan(config: config, only: ["lint"], guest: { $0.guestOverride })
        #expect(!lint.servesOnDemand)
        #expect(lint.warm.map(\.config.name) == ["lint-1"])
        let ubuntu = RunPlan(config: config, only: ["ubuntu", "lint"], guest: { $0.guestOverride })
        #expect(ubuntu.servesOnDemand)
        #expect(ubuntu.warm.map(\.config.name) == ["lint-1"])
        let mac = RunPlan(config: config, only: ["macos-15"], guest: { $0.guestOverride })
        #expect(mac.warm.map(\.config.name) == ["macos-15-warm1"])
    }

    @Test func typesNoServerOffersLeaveNothingToServe() throws {
        let config = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: box, vm: { source: { type: local, name: golden } } }
        github:
          - { appId: 1, privateKeyPath: /k.pem, organizations: [acme], offers: [] }
        """).path)
        #expect(RouteTable.lines(config, routes: config.routes()).isEmpty)
        #expect(Run.nothingToServe(config) == "Nothing to serve: no github entry offers box. sand validate shows how the config resolves.")
        #expect(Run.nothingToServe(try runnerTypesWithLint(), only: ["lint"]) == nil)
    }

    @Test func onlyCountsServedRoutesInTheSlotCheck() throws {
        let yaml = """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: g }, guest: macos } }
        script:
          - { name: a, runnerType: mac, run: "true" }
          - { name: b, runnerType: mac, run: "true" }
          - { name: c, runnerType: mac, run: "true" }
        """
        let config = try Config.load(path: writeTempFile(contents: yaml).path)
        let detector = GuestOSDetector(tartHome: TemporaryFolders.path("tart"))
        let validator = ConfigValidator(detector: detector)
        #expect(validator.validateMacOSGuests(config).map(\.severity) == [.error])
        #expect(validator.validateMacOSGuests(config, only: ["a", "b"]).isEmpty)
        #expect(StartCheck(config, only: ["a", "b"], validator: validator).errors.isEmpty)
    }

    @Test func aWarmTypeRouteRunsAsTypeWarmOneWithTheRoutesExactLabels() throws {
        let config = try fixture("sample_runner_types_full_config.yml")
        let routes = config.routes()

        let warm = config.warmRouteRunners()

        #expect(warm.map(\.vmName) == ["macos-26-warm1"])
        let runner = try #require(warm.first)
        #expect(runner.route == routes[runner.routeIndex])
        #expect(runner.route.label == "github dotcom: overrides.macos-26")
        let github = try #require(runner.config.provisioner.github)
        #expect(runner.config.provisioner.type == .github)
        #expect(github.labels == runner.route.labels)
        #expect(runner.route.resolvedLabels == ["self-hosted", "macOS", "ARM64", "sand", "dotcom", "xcode", "release"])
        #expect(github.appId == 111111)
        #expect(github.organization == "my-org" && github.repository == nil)
        #expect(github.runnerGroup == "macos-26")
        #expect(github.runnerName == "mac-1-macos-26")
        #expect(github.registration == .jit)
        #expect(github.privateKeyPath?.hasSuffix("/.config/sand/dotcom.pem") == true)
        #expect(runner.config.vm.source.image == "ghcr.io/cirruslabs/macos-tahoe-xcode:latest")
        #expect(runner.config.vm.hardware?.cpuCores == 6)
        #expect(runner.config.preRun == "echo \"macos-26 only\"")
        #expect(runner.config.postRun == "echo \"macos-26 done\"")
        #expect(runner.config.healthCheck?.delay == 360)
        #expect(runner.config.stopAfter == nil)
    }

    @Test func aTargetSeveralEntriesListIsShownWithTheEntryThatBootsForIt() throws {
        let config = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden }, guest: macos } }
          - { name: box, vm: { source: { type: local, name: other }, guest: macos } }
        github:
          - { name: burst, appId: 1, privateKeyPath: /k.pem, organizations: [ios, platform], offers: [box] }
          - { name: steady, appId: 1, privateKeyPath: /k.pem, organizations: [IOS], offers: [mac], overrides: [{ runnerType: mac, warm: 1 }] }
          - { name: other, appId: 1, privateKeyPath: /k.pem, organizations: [platform], offers: [mac], overrides: [{ runnerType: mac, warm: 1 }] }
          - { name: night, appId: 3, privateKeyPath: /k3.pem, organizations: [tools], offers: [mac], overrides: [{ runnerType: mac, warm: 1 }] }
          - { name: day, appId: 4, privateKeyPath: /k4.pem, organizations: [tools], offers: [box], overrides: [{ runnerType: box, warm: 1 }] }
        """).path)

        let lines = RouteTable.lines(config, routes: config.routes())
        let start = try #require(lines.firstIndex(of: "shared targets"))
        #expect(Array(lines[start...].prefix(4)) == [
            "shared targets",
            "  ios on github.com       burst boots VMs for its jobs; steady keeps warm runners only",
            "  platform on github.com  burst boots VMs for its jobs; other keeps warm runners only",
            "  tools on github.com     no entry boots VMs for its jobs; night and day keep warm runners only",
        ])
    }

    @Test func warmTypeVMsAreNumberedPerTypeOverTheWholeFile() throws {
        let config = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: mac, vm: { source: { type: local, name: golden } } }
          - { name: box, vm: { source: { type: local, name: other }, guest: linux } }
        github:
          - name: one
            appId: 1
            privateKeyPath: /k.pem
            organizations: [ios]
            repositories: [someone/tool]
            overrides:
              - { runnerType: mac, organizations: [], repositories: [someone/tool], warm: 2 }
              - { runnerType: box, organizations: [ios], warm: 1, maxRunners: 3 }
          - name: two
            serverUrl: https://example.ghe.com
            appId: 2
            privateKeyPath: /k2.pem
            organizations: [platform]
            overrides: [{ runnerType: mac, warm: 1 }]
        """).path)

        let warm = config.warmRouteRunners()

        #expect(warm.map(\.vmName) == ["mac-warm1", "mac-warm2", "box-warm1", "mac-warm3"])
        let repository = try #require(warm.first?.config.provisioner.github)
        #expect(repository.organization == "someone" && repository.repository == "tool")
        #expect(repository.runnerGroup == nil)
        let other = try #require(warm.last?.config.provisioner.github)
        #expect(other.appId == 2 && other.serverUrl == "https://example.ghe.com" && other.organization == "platform")
        #expect(config.warmRouteRunners().map(\.vmName) == warm.map(\.vmName))
    }
}

