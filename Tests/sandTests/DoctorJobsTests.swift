import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct DoctorJobsTests {
    private func run(_ fixture: DemandFixture, auth: (DemandCredential) throws -> GitHubAuthenticating = { _ in MockAuth() }) async -> (lines: [String], issues: [ConfigValidationIssue]) {
        await DoctorJobs.run(config: fixture.config, session: fixture.session, auth: auth, guest: { $0.guestOverride }, clock: fixture.manual.clock)
    }

    private func organization(_ config: String = demandConfig(), permissions: String = #"{"actions":"read","organization_self_hosted_runners":"write"}"#, labels: [String] = ["self-hosted", "macos-27"], job: String? = nil, answeringGroups: Bool = true) throws -> DemandFixture {
        let fixture = try DemandFixture(config)
        fixture.answerInstallation(1234, for: "ios", permissions: permissions)
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/old")], archived: ["ios/old"])
        if answeringGroups {
            fixture.answerGroups("ios")
        }
        fixture.answerRuns("ios/app", "queued", [runJSON(7)])
        fixture.answerRuns("ios/app", "in_progress")
        fixture.answerJobs("ios/app", run: 7, [job ?? jobJSON(456, run: 7, labels: labels)])
        return fixture
    }

    @Test func aHealthyServerPrintsPermissionsTheMatchedJobAndTheLap() async throws {
        let fixture = try organization()

        let (lines, issues) = await run(fixture)

        #expect(lines == [
            "- github jobs:",
            "  github work (https://api.example.ghe.com), App 1",
            "    organization ios: installation 1234, reachable",
            "      permissions: actions read (needs read), organization_self_hosted_runners write (needs write)",
            "      repositories watched: 1 (1 archived left out)",
            "      runner groups in ios: Default (all)",
            "      requests: 5 (5 answered 200, 0 answered 304); no rate limit numbers",
            "      full lap: 1 repository, about 1 poll at 30s",
            "    queued jobs:",
            #"      ios/app job 456 "build" [self-hosted, macos-27], group none shown, 1h old -> macos-27 on work (ios), organization ios"#,
        ])
        #expect(issues.isEmpty)
        let text = (lines + issues.map(\.message)).joined(separator: "\n")
        #expect(!text.contains("ghs_secret") && !text.contains("jwt") && !text.contains("Bearer"))
    }

    @Test func controlCharactersFromGitHubAreEscaped() async throws {
        let job = jobJSON(456, run: 7, labels: ["self-hosted", #"mac\u001b[2J\nnext"#])
            .replacingOccurrences(of: #""name":"build""#, with: #""name":"b\u001b[31mad\u0007\u009b""#)
        let fixture = try organization(job: job)

        let (lines, issues) = await run(fixture)

        let text = (lines + issues.map(\.message)).joined(separator: "\n")
        #expect(text.contains(#""b\x1b[31mad\x07\x9b""#))
        #expect(text.contains(#"mac\x1b[2J\x0anext"#))
        #expect(!text.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\n") || (0x7F...0x9F).contains($0.value) })
        #expect(DoctorJobs.printable("plain text, with spaces") == "plain text, with spaces")
    }

    @Test func onlyGetRequestsAreSentApartFromTheTokenMint() async throws {
        let fixture = try organization()

        _ = await run(fixture)

        let notGet = fixture.session.requests.filter { $0.httpMethod != "GET" }
        #expect(notGet.map { FakeGitHubSession.key(method: $0.httpMethod ?? "", url: $0.url!) } == ["POST /app/installations/1234/access_tokens"])
        #expect(fixture.session.requests.count == 7)
    }

    @Test func aMissingRunnerPermissionIsAnErrorAndAnUnmatchedJobIsNot() async throws {
        let fixture = try organization(permissions: #"{"actions":"read"}"#, labels: ["ubuntu-latest"])

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("      permissions: actions read (needs read), organization_self_hosted_runners none (needs write)"))
        #expect(lines.contains { $0.hasSuffix("[ubuntu-latest], group none shown, 1h old -> none: no route here has all of ubuntu-latest") })
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
        #expect(issues.first?.message.contains("organization_self_hosted_runners") == true)
    }

    @Test func aRepositoryTargetThatIsNotInstalledIsAnErrorNamingIt() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: [], repositories: ["someone/tool"]))
        fixture.session.answer("GET", "/repos/someone/tool/installation", status: 404, body: #"{"message":"Not Found"}"#)

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("    repository someone/tool: the App is not installed on repository someone/tool (404 Not Found)"))
        #expect(lines.contains("    queued jobs: none"))
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
        #expect(issues.first?.message.contains("someone/tool") == true)
    }

    @Test func aRepositoryTargetNeedsAdministrationWrite() async throws {
        let fixture = try DemandFixture(demandConfig(organizations: [], repositories: ["someone/tool"]))
        fixture.answerInstallation(77, for: "someone/tool", permissions: #"{"actions":"write","administration":"read"}"#)
        fixture.answerToken(77)
        fixture.answerRepositories([(5, "someone/tool")])
        fixture.answerNoRuns("someone/tool")

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("      permissions: actions write (needs read), administration read (needs write)"))
        #expect(issues.map(\.message) == ["github work: installation 77 needs the administration permission at write, and the App has read."])
    }

    @Test func aRunnerGroupNoRouteCanFindIsAnError() async throws {
        let fixture = try organization(demandConfig(runnerGroup: "macos"))

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("      runner groups in ios: macos (not found)"))
        #expect(issues.count == 1)
        #expect(issues.map(\.message) == ["github work: there is no runner group macos in ios, so jobs there never match the routes that use it; GitHub lists: Default"])
    }

    private func missingGroupIssues(_ pages: [[String]]) async throws -> (lines: [String], issues: [String]) {
        let fixture = try organization(demandConfig(runnerGroup: "macos"), answeringGroups: false)
        let total = pages.joined().count
        var id = 1
        for (index, names) in pages.enumerated() {
            let groups = names.map { name -> String in
                defer { id += 1 }
                let encoded = String(data: try! JSONEncoder().encode(name), encoding: .utf8)!
                return #"{"id":\#(id),"name":\#(encoded),"visibility":"all","default":\#(id == 1),"inherited":false,"allows_public_repositories":true}"#
            }
            let path = "/orgs/ios/actions/runner-groups?per_page=100" + (index == 0 ? "" : "&page=\(index + 1)")
            let next = index + 1 < pages.count ? ["Link": #"<https://api.example.ghe.com/orgs/ios/actions/runner-groups?per_page=100&page=\#(index + 2)>; rel="next""#] : [:]
            fixture.session.answer("GET", path, status: 200, headers: next, body: #"{"total_count":\#(total),"runner_groups":[\#(groups.joined(separator: ","))]}"#)
        }
        let (lines, issues) = await run(fixture)
        return (lines, issues.map(\.message))
    }

    private let missingPrefix = "github work: there is no runner group macos in ios, so jobs there never match the routes that use it; "

    @Test func aMissingRunnerGroupNamesEveryGroupGitHubListed() async throws {
        let (lines, issues) = try await missingGroupIssues([["Default", "Linux", "macOS runners"]])

        #expect(lines.contains("      runner groups in ios: macos (not found)"))
        #expect(issues == [missingPrefix + "GitHub lists: Default, Linux, macOS runners"])
    }

    @Test func aMissingRunnerGroupSaysWhenGitHubListsNone() async throws {
        let (_, issues) = try await missingGroupIssues([[]])

        #expect(issues == [missingPrefix + "GitHub lists no runner groups"])
    }

    @Test func aMissingRunnerGroupListsAtMostTwentyNames() async throws {
        let names = (1...21).map { "group-\($0)" }
        let (_, issues) = try await missingGroupIssues([names])

        #expect(issues == [missingPrefix + "GitHub lists: " + names.prefix(20).joined(separator: ", ") + " and 1 more"])
    }

    @Test func aMissingRunnerGroupWritesControlCharactersInListedNames() async throws {
        let (_, issues) = try await missingGroupIssues([["Default", "mac\nos\u{7}"]])

        #expect(issues == [missingPrefix + #"GitHub lists: Default, mac\x0aos\x07"#])
    }

    @Test func aMissingRunnerGroupListsNamesFromEveryPage() async throws {
        let (_, issues) = try await missingGroupIssues([["Default", "Linux"], ["macOS runners"]])

        #expect(issues == [missingPrefix + "GitHub lists: Default, Linux, macOS runners"])
    }

    @Test func aLapLongerThanFiveMinutesIsAWarning() async throws {
        let fixture = try organization(demandConfig(pollInterval: "10m"))

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("      full lap: 1 repository, about 1 poll at 10m"))
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .warning)
        #expect(issues.first?.message.contains("10m") == true)
    }

    @Test func aListingThatAnswersAServerErrorIsAnErrorNamingTheRepository() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/web")])
        fixture.answerGroups("ios")
        fixture.session.answer("GET", runsPath("ios/app", "queued"), status: 502, body: #"{"message":"Bad Gateway"}"#)
        fixture.session.answer("GET", runsPath("ios/app", "in_progress"), status: 502, body: #"{"message":"Bad Gateway"}"#)
        fixture.answerNoRuns("ios/web")

        let (lines, issues) = await run(fixture)

        #expect(lines.contains("      not read: ios/app (the run listings of ios/app: 502 Bad Gateway)"))
        #expect(issues.map(\.message) == ["github work: ios/app could not be read: the run listings of ios/app: 502 Bad Gateway"])
    }

    @Test func aHeldInstallationWithoutListsPrintsNoWatchListOrLap() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.session.answer("GET", "/orgs/ios/actions/runner-groups?per_page=100", status: 403, body: #"{"message":"Resource not accessible by integration"}"#)

        let (lines, issues) = await run(fixture)

        #expect(lines.contains { $0.hasPrefix("    organization ios: installation 1234, refused (the runner group list of ios answered 403 Resource not accessible by integration), held until ") })
        #expect(!lines.contains { $0.contains("repositories watched") || $0.contains("full lap") || $0.contains("not reached") })
        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
    }

    @Test func aKeyThatCannotBeReadIsAnErrorAndSendsNothing() async throws {
        let fixture = try DemandFixture(demandConfig())
        struct Unreadable: Error {}

        let (_, issues) = await run(fixture, auth: { _ in throw Unreadable() })

        #expect(issues.count == 1)
        #expect(issues.first?.severity == .error)
        #expect(issues.first?.message.contains("private key") == true)
        #expect(fixture.session.requests.isEmpty)
    }

    @Test func aRunnersEntryRouteIsPrintedUnderItsOwnKey() async throws {
        let fixture = try organization("""
        runners:
          - name: build
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
            warm: 0
            provisioner:
              type: github
              config:
                appId: 42
                serverUrl: https://example.ghe.com
                organization: iOS
                privateKeyPath: /tmp/work.pem
                runnerName: build
                extraLabels: [xcode]
        """, labels: ["self-hosted", "xcode"])
        var given: [DemandCredential] = []

        let (lines, issues) = await run(fixture, auth: { credential in
            given.append(credential)
            return MockAuth()
        })

        #expect(lines.first == "- github jobs:")
        #expect(lines.contains("  github runner build (https://api.example.ghe.com), App 1"))
        #expect(lines.contains("      permissions: actions read (needs read), organization_self_hosted_runners write (needs write)"))
        #expect(lines.contains(#"      ios/app job 456 "build" [self-hosted, xcode], group none shown, 1h old -> build on example.ghe.com (iOS), organization ios"#))
        #expect(issues.isEmpty)
        guard given.count == 1, case .runner(let github) = given[0] else {
            Issue.record("expected the runners entry's credential, got \(given)")
            return
        }
        #expect(github.appId == 42)
    }

    @Test func aConfigWithoutGithubEntriesHasNothingToRead() async throws {
        let fixture = try DemandFixture("""
        runners:
          - name: lint
            vm: { source: { type: oci, image: ghcr.io/cirruslabs/ubuntu:latest } }
            provisioner: { type: script, config: { run: ./lint.sh } }
        """)

        let (lines, issues) = await run(fixture)

        #expect(lines.count == 1)
        #expect(issues.isEmpty)
        #expect(fixture.session.requests.isEmpty)
    }

    @Test func aConfigWithAValidationErrorSkipsTheJobCheckWithOneLine() async throws {
        let directory = try TemporaryFolders.make("doctor")
        let path = directory.appendingPathComponent("sand.yml").path
        let yaml = demandConfig().replacingOccurrences(of: "/tmp/work.pem", with: directory.appendingPathComponent("missing.pem").path)
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        let session = FakeGitHubSession()
        let doctor = try Doctor.parse(["--config", path, "--jobs"])
        let loaded = doctor.loadConfig(.given(path))
        #expect(doctor.jobs)
        #expect(loaded.config != nil)
        #expect(loaded.issues.contains { $0.severity == .error })

        let (lines, issues) = await DoctorJobs.afterConfigCheck(
            config: loaded.config,
            issues: loaded.issues,
            session: session,
            auth: { _ in MockAuth() },
            guest: { $0.guestOverride },
            clock: ManualDemandClock().clock
        )

        #expect(lines == [DoctorJobs.skippedLine])
        #expect(issues.isEmpty)
        #expect(session.requests.isEmpty)
    }

    @Test func doctorWithoutJobsDoesNotAskForThem() throws {
        #expect(try Doctor.parse([]).jobs == false)
    }

    // The state file of a sand run, written under a temporary folder. The manual clock reads 08:00Z.
    private func stateDirectory(_ state: OnDemandState) throws -> URL {
        let directory = TemporaryFolders.path("doctor").appendingPathComponent("sand", isDirectory: true)
        try OnDemandStateStore.open(directory: directory).write(state)
        return directory
    }

    private func at(_ minutes: Double) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60)
    }

    private func pacedState() -> OnDemandState {
        OnDemandState(
            pid: getpid(),
            runners: [OnDemandRecord(
                vm: "macos-27-od1",
                route: "github work: macos-27",
                type: "macos-27",
                guest: "macos",
                apiURL: "https://api.example.ghe.com",
                app: .appId(42),
                scope: .organization("ios"),
                runnerName: "macos-27-1a2b3",
                runnerId: 99,
                phase: "kept",
                registrationGone: false,
                createdAt: at(-10),
                phaseSince: at(-4)
            )],
            bootDelays: [
                RecordedBootDelay(route: "github work: macos-27", labels: ["macos-27", "self-hosted"], wasted: 2, until: at(5)),
                RecordedBootDelay(route: "github work: macos-27", labels: ["macos-27", "self-hosted", "xcode"], wasted: 1, until: at(-1)),
            ],
            backoffs: [
                RecordedBackoff(key: "registration macos-27 https://api.example.ghe.com organization ios", failures: 1, until: at(3), lastError: "422 Validation Failed"),
                RecordedBackoff(key: "type macos-27", failures: 3, until: at(2), lastError: "tart run failed"),
            ]
        )
    }

    private func run(_ fixture: DemandFixture, state directory: URL, running: Bool) async -> (lines: [String], issues: [ConfigValidationIssue]) {
        await DoctorJobs.run(
            config: fixture.config,
            session: fixture.session,
            auth: { _ in MockAuth() },
            guest: { $0.guestOverride },
            clock: fixture.manual.clock,
            stateDirectory: directory,
            isRunning: { _ in running }
        )
    }

    @Test func aRunningSandRunsDelaysAndBackoffsAreAddedToTheMatchedJobAndListed() async throws {
        let fixture = try organization()
        let directory = try stateDirectory(pacedState())
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        let (lines, issues) = await run(fixture, state: directory, running: true)

        #expect(lines.contains(#"      ios/app job 456 "build" [self-hosted, macos-27], group none shown, 1h old -> macos-27 on work (ios), organization ios"#
            + "; boot delayed until 08:05Z (2 wasted boots); type macos-27 backs off until 08:02Z: tart run failed"
            + "; registration at organization ios backs off until 08:03Z: 422 Validation Failed"))
        let block = Array(lines.drop { !$0.hasPrefix("- sand run state") })
        #expect(block == [
            "- sand run state (\(OnDemandStateStore.fileURL(directory: directory).path)), written by sand run pid \(getpid()):",
            "    on-demand runners:",
            "      macos-27-od1: kept since 07:56Z, github work: macos-27, organization ios, runner macos-27-1a2b3 (id 99)",
            "    boot delays:",
            "      github work: macos-27 [macos-27, self-hosted]: until 08:05Z (2 wasted boots)",
            "      github work: macos-27 [macos-27, self-hosted, xcode]: ended 07:59Z (1 wasted boots)",
            "    backoffs:",
            "      registration macos-27 https://api.example.ghe.com organization ios: until 08:03Z after 1 failure: 422 Validation Failed",
            "      type macos-27: until 08:02Z after 3 failures: tart run failed",
        ])
        #expect(issues.isEmpty)
    }

    @Test func aRunningSandRunsMemoryIsListedAndNotedOnAJobWhoseVMDoesNotFit() async throws {
        let fixture = try organization()
        let directory = try stateDirectory(pacedState())
        let tartHome = directory.deletingLastPathComponent().appendingPathComponent("tart")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        for (path, mb) in [("vms/macos-27-od1", 12288), ("cache/OCIs/ghcr.io/cirruslabs/macos-27-xcode/latest", 8192)] {
            let url = tartHome.appendingPathComponent(path).appendingPathComponent("config.json")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"memorySize":\#(UInt64(mb) * 1_048_576)}"#.utf8).write(to: url)
        }
        func lines(memory: (host: HostFacts, detector: GuestOSDetector)?) async -> [String] {
            await DoctorJobs.run(
                config: fixture.config,
                session: fixture.session,
                auth: { _ in MockAuth() },
                guest: { $0.guestOverride },
                clock: fixture.manual.clock,
                stateDirectory: directory,
                isRunning: { _ in true },
                memory: memory
            ).lines
        }

        let found = await lines(memory: (HostFacts(physicalMb: 16384 + 2048), GuestOSDetector(tartHome: tartHome)))

        #expect(found.contains("    memory: sand run holds 12.6 of the 16 GB for guests (warm 0 GB; macos-27-od1 12.6 GB)"))
        #expect(found.contains { $0.contains("-> macos-27 on work (ios), organization ios") && $0.hasSuffix("; needs 8.4 GB, 3.4 GB of 16 GB for guests free now") })

        let roomy = await lines(memory: (HostFacts(physicalMb: 32768 + 2048), GuestOSDetector(tartHome: tartHome)))
        #expect(!roomy.contains { $0.contains("for guests free now") })
        #expect(await lines(memory: nil).allSatisfy { !$0.contains("memory") })
    }

    @Test func endedDelaysAndBackoffsAreNotAddedToAJob() async throws {
        let fixture = try organization()
        var state = pacedState()
        state.bootDelays = [RecordedBootDelay(route: "github work: macos-27", labels: ["macos-27", "self-hosted"], wasted: 2, until: at(-1))]
        state.backoffs = [RecordedBackoff(key: "type macos-27", failures: 3, until: at(0), lastError: "tart run failed")]
        let directory = try stateDirectory(state)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        let (lines, _) = await run(fixture, state: directory, running: true)

        #expect(lines.contains { $0.hasSuffix("-> macos-27 on work (ios), organization ios") })
    }

    @Test func aStateFromASandRunThatNoLongerRunsListsItsRunnersOnly() async throws {
        let fixture = try organization()
        let directory = try stateDirectory(pacedState())
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }

        let (lines, issues) = await run(fixture, state: directory, running: false)

        #expect(lines.contains { $0.hasSuffix("-> macos-27 on work (ios), organization ios") })
        let block = Array(lines.drop { !$0.hasPrefix("- sand run state") })
        #expect(block == [
            "- sand run state (\(OnDemandStateStore.fileURL(directory: directory).path)): from a sand run (pid \(getpid())) that is no longer running, so its boot delays and backoffs are left out",
            "    on-demand runners:",
            "      macos-27-od1: kept since 07:56Z, github work: macos-27, organization ios, runner macos-27-1a2b3 (id 99)",
        ])
        #expect(issues.isEmpty)
    }

    @Test func noStateFileAddsNothing() async throws {
        let directory = TemporaryFolders.path("doctor").appendingPathComponent("sand", isDirectory: true)

        let (lines, issues) = await run(try organization(), state: directory, running: true)
        let (plain, _) = await run(try organization())

        #expect(lines == plain)
        #expect(issues.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().path))
    }

    @Test func anUnreadableStateFileIsAWarning() async throws {
        let directory = TemporaryFolders.path("doctor").appendingPathComponent("sand", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: OnDemandStateStore.fileURL(directory: directory))

        let (lines, issues) = await run(try organization(), state: directory, running: true)

        #expect(lines.last?.hasPrefix("- sand run state: cannot read ") == true)
        #expect(issues.map(\.severity) == [.warning])
    }

    // Read from the park files of the running sand run processes, so the note comes without an on-demand state file.
    @Test func doctorJobsNotesAParkedType() async throws {
        let matched = #"      ios/app job 456 "build" [self-hosted, macos-27], group none shown, 1h old -> macos-27 on work (ios), organization ios"#
        let cases: [(ParkUnit, String)] = [
            (.runnerType(named: "macos-27"), matched + "; type macos-27 is parked by sand run pid 4242 since 07:58Z after 3 failed VMs in a row: install runner: download failed"),
            (.route(typeNamed: "macos-27", server: "work"), matched + "; type macos-27 on work is parked by sand run pid 4242 since 07:58Z after 3 failed VMs in a row: install runner: download failed"),
            (.route(typeNamed: "macos-27", server: "other"), matched),
            (.runnerType(named: "ubuntu"), matched),
        ]
        for (unit, expected) in cases {
            let directory = TemporaryFolders.path("doctor").appendingPathComponent("sand", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
            try ParkFile(stateDirectory: directory, pid: 4242).write([
                unit: Park(failures: 3, lastVM: "macos-27-od2", lastError: "install runner: download failed", since: at(-2), until: nil, untilDate: nil),
            ])

            let (lines, issues) = await run(try organization(), state: directory, running: true)

            #expect(lines.contains(expected), "\(unit): \(lines)")
            #expect(!FileManager.default.fileExists(atPath: OnDemandStateStore.fileURL(directory: directory).path))
            #expect(issues.isEmpty)
        }

        let directory = TemporaryFolders.path("doctor").appendingPathComponent("sand", isDirectory: true)
        try ParkFile(stateDirectory: directory, pid: 4242).write([
            .runnerType(named: "macos-27"): Park(failures: 4, lastVM: "macos-27-od3", lastError: "boot: the VM got no IP address", since: at(-2), until: nil, untilDate: at(28)),
        ])
        let (timed, _) = await run(try organization(), state: directory, running: true)
        #expect(timed.contains(matched + "; type macos-27 is parked by sand run pid 4242 since 07:58Z, until 08:28Z, after 4 failed VMs in a row: boot: the VM got no IP address"))
        let (dead, _) = await run(try organization(), state: directory, running: false)
        #expect(dead.contains(matched))

        try ParkFile(stateDirectory: directory, pid: 4242).write([
            .runnerType(named: "macos-27"): Park(failures: 3, lastVM: "macos-27-od2", lastError: "boot: the VM got no IP address", since: at(-2 - 2 * 24 * 60), until: nil, untilDate: nil),
        ])
        let (old, _) = await run(try organization(), state: directory, running: true)
        #expect(old.contains(matched + "; type macos-27 is parked by sand run pid 4242 since 2027-01-13 07:58Z after 3 failed VMs in a row: boot: the VM got no IP address"))
    }

    @Test func aProcessIsRunningUnlessKillFindsNoSuchProcess() {
        #expect(DoctorJobs.isRunning(getpid()))
        #expect(!DoctorJobs.isRunning(0))
        #expect(!DoctorJobs.isRunning(-1))
    }
}
