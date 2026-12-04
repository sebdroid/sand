import Foundation
import Testing
@testable import sand

struct DoctorJobsTests {
    private func run(_ fixture: DemandFixture, auth: (DemandCredential) throws -> GitHubAuthenticating = { _ in MockAuth() }) async -> (lines: [String], issues: [ConfigValidationIssue]) {
        await DoctorJobs.run(config: fixture.config, session: fixture.session, auth: auth, guest: { $0.guestOverride }, clock: fixture.manual.clock)
    }

    private func organization(_ config: String = demandConfig(), permissions: String = #"{"actions":"read","organization_self_hosted_runners":"write"}"#, labels: [String] = ["self-hosted", "macos-27"], job: String? = nil) throws -> DemandFixture {
        let fixture = try DemandFixture(config)
        fixture.answerInstallation(1234, for: "ios", permissions: permissions)
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app"), (11, "ios/old")], archived: ["ios/old"])
        fixture.answerGroups("ios")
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
        #expect(issues.first?.message.contains("no runner group macos in ios") == true)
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("sand.yml").path
        let yaml = demandConfig().replacingOccurrences(of: "/tmp/work.pem", with: directory.appendingPathComponent("missing.pem").path)
        try yaml.write(toFile: path, atomically: true, encoding: .utf8)
        let session = FakeGitHubSession()
        let doctor = try Doctor.parse(["--config", path, "--jobs"])
        let loaded = doctor.loadConfig(at: path, explicit: true)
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
}
