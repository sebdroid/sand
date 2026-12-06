import Foundation
import Testing
@testable import sand

private struct NamedAuth: GitHubAuthenticating {
    let app: GitHubApp

    func token(now: Date) throws -> String {
        "jwt"
    }
}

@Suite(.removesTemporaryFolders)
struct GitHubClientIdTests {
    private static let clientId = "Iv23liAbCdEfGhIjKlMn"
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures")

    private let key: String

    init() throws {
        let url = try writeTempFile(contents: testKeyPEM, suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        key = url.path
    }

    private func load(_ yaml: String) throws -> Config {
        try Config.load(path: writeTempFile(contents: yaml.replacingOccurrences(of: "KEY", with: key)).path)
    }

    private func messages(_ yaml: String) throws -> [String] {
        ConfigValidator().validate(try load(yaml)).map(\.message)
    }

    private func warnings(_ yaml: String) throws -> [String] {
        ConfigValidator().validate(try load(yaml)).filter { $0.severity == .warning }.map(\.message)
    }

    private static let types = """
    runnerTypes:
      - { name: macos-27, vm: { source: { type: local, name: m27 } } }

    """

    private static func runner(_ name: String, _ app: String, serverUrl: String? = nil) -> String {
        let server = serverUrl.map { ", serverUrl: \($0)" } ?? ""
        return """
          - name: \(name)
            vm: { source: { type: local, name: golden } }
            provisioner: { type: github, config: { \(app), organization: acme, privateKeyPath: KEY, runnerName: \(name)\(server) } }

        """
    }

    @Test func aClientIdWinsOverAnAppIdAndNeitherNamesNoApp() {
        #expect(GitHubApp(appId: 1, clientId: Self.clientId) == .clientId(Self.clientId))
        #expect(GitHubApp(appId: 1, clientId: nil) == .appId(1))
        #expect(GitHubApp(appId: nil, clientId: nil) == nil)
        #expect(GitHubApp.appId(1) != .clientId("1"))
        #expect(GitHubApp.clientId(Self.clientId).description == Self.clientId)
        #expect(GitHubApp.appId(42).description == "42")
    }

    @Test func theFixtureNamesTheAppByClientIdInBothPlaces() throws {
        let config = try Config.load(path: Self.fixtures.appendingPathComponent("sample_runner_types_client_id_config.yml").path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(config.keyIssues.isEmpty)

        let server = config.github[0]
        #expect(server.clientId == Self.clientId)
        #expect(server.appId == nil)
        #expect(server.app == .clientId(Self.clientId))
        #expect(server.privateKeyPath == "\(home)/.config/sand/work.pem")

        let github = try #require(config.runners[0].provisioner.github)
        #expect(github.clientId == Self.clientId)
        #expect(github.appId == nil)
        #expect(github.app == .clientId(Self.clientId))
        #expect(github.privateKeyPath == "\(home)/.config/sand/work.pem")

        let keys = try GitHubDemandClient.clientKeys(config: config)
        #expect(keys == [DemandClientKey(apiURL: "https://api.example.ghe.com", app: .clientId(Self.clientId), githubEntries: [0], runnerEntries: [0])])
    }

    @Test func theTokenIsSignedForTheClientIdTheConfigGives() async throws {
        let config = try load(Self.types + """
        github:
          - { clientId: \(Self.clientId), privateKeyPath: KEY, organizations: [ios] }
        runners:
        \(Self.runner("mac", "clientId: \(Self.clientId)"))
        """)
        let github = try #require(config.runners[0].provisioner.github)
        let keys = try await GitHubAppKeys.load(GitHubAppKeys.uses(in: config))

        #expect(try DoctorJobs.appAuth(.server(config.github[0]), keys: keys).app == .clientId(Self.clientId))
        #expect(try DoctorJobs.appAuth(.runner(github), keys: keys).app == .clientId(Self.clientId))
    }

    @Test func anEntryThatNamesNoAppGivesNoAppToCleanUpWith() throws {
        let config = try load(Self.types + """
        github:
          - { privateKeyPath: KEY, organizations: [ios] }
        runners:
        \(Self.runner("mac", "repository: tools"))
        """)
        let github = try #require(config.runners[0].provisioner.github)

        #expect(config.github[0].app == nil)
        #expect(github.app == nil)
        #expect(try GitHubDemandClient.clientKeys(config: config).map(\.app) == [nil])
        #expect(RecordCleanup.apps(config: config).isEmpty)
    }

    @Test func aGithubEntrySetsExactlyOneOfAppIdAndClientId() throws {
        let found = try messages(Self.types + """
        github:
          - { name: both, appId: 1, clientId: \(Self.clientId), privateKeyPath: KEY, organizations: [a] }
          - { name: neither, privateKeyPath: KEY, organizations: [b] }
          - { name: empty, clientId: "", privateKeyPath: KEY, organizations: [c] }
          - { name: spaced, clientId: "Iv23 li", privateKeyPath: KEY, organizations: [d] }
          - { name: fine, clientId: \(Self.clientId), privateKeyPath: KEY, organizations: [e] }
        """)

        #expect(found.contains("github both: appId and clientId are both set; set only one of them."))
        #expect(found.contains("github neither: set one of appId and clientId."))
        #expect(found.contains("github empty: clientId must be non-empty text without spaces."))
        #expect(found.contains("github spaced: clientId must be non-empty text without spaces."))
        #expect(!found.contains { $0.hasPrefix("github fine:") })
    }

    @Test func aRunnersEntrySetsExactlyOneOfAppIdAndClientId() throws {
        let found = try messages("runners:\n"
            + Self.runner("both", "appId: 1, clientId: \(Self.clientId)")
            + Self.runner("neither", "registration: jit")
            + Self.runner("spaced", "clientId: \"Iv23\tli\"")
            + Self.runner("fine", "clientId: \(Self.clientId)"))

        #expect(found.contains("runner both: provisioner.config.appId and provisioner.config.clientId are both set; set only one of them."))
        #expect(found.contains("runner neither: set one of provisioner.config.appId and provisioner.config.clientId."))
        #expect(found.contains("runner spaced: provisioner.config.clientId must be non-empty text without spaces."))
        #expect(!found.contains { $0.hasPrefix("runner fine:") })
    }

    @Test func clientIdIsAKnownKeyOfAGithubEntry() {
        let yaml = """
        github:
          - { clientId: \(Self.clientId), privateKeyPath: /k.pem, organizations: [acme] }
        """
        #expect(ConfigKeys.issues(yaml: yaml).isEmpty)
    }

    @Test func mixingBothFormsOnOneServerWarns() throws {
        let found = try warnings(Self.types + """
        github:
          - { name: work, appId: 42, privateKeyPath: KEY, organizations: [ios] }
          - { name: other, clientId: \(Self.clientId), privateKeyPath: KEY, organizations: [web] }
        runners:
        \(Self.runner("mac", "clientId: \(Self.clientId)"))
        """)

        #expect(found == [
            ConfigValidator.runnersSectionWarning,
            "on https://github.com, the App of github work is named by appId and the App of github other, runner mac by clientId. sand cannot tell whether these are the same App, so they share no token and no rate-limit hold; if they are, name it the same way everywhere."
        ])
    }

    @Test func oneFormPerServerDoesNotWarn() throws {
        let found = try warnings(Self.types + """
        github:
          - { name: work, appId: 42, privateKeyPath: KEY, organizations: [ios] }
          - { name: ghe, serverUrl: https://example.ghe.com, clientId: \(Self.clientId), privateKeyPath: KEY, organizations: [web] }
        runners:
        \(Self.runner("mac", "appId: 42"))
        \(Self.runner("ghe-mac", "clientId: \(Self.clientId)", serverUrl: "https://example.ghe.com"))
        """)

        #expect(found == [ConfigValidator.runnersSectionWarning])
    }

    @Test func theRoutesTablePrintsTheClientId() throws {
        let config = try Config.load(path: Self.fixtures.appendingPathComponent("sample_runner_types_client_id_config.yml").path)

        let lines = RouteTable.lines(config, routes: config.routes(guest: { $0.guestOverride }))

        #expect(lines.contains("work  https://example.ghe.com, app \(Self.clientId), polls every 30s"))
    }

    @Test func doctorJobsPrintsTheClientId() async throws {
        let fixture = try DemandFixture(demandConfig().replacingOccurrences(of: "appId: 42", with: "clientId: \(Self.clientId)"))
        fixture.answerInstallation(1234, for: "ios", permissions: #"{"actions":"read","organization_self_hosted_runners":"write"}"#)
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerRuns("ios/app", "queued")
        fixture.answerRuns("ios/app", "in_progress")

        let (lines, _) = await DoctorJobs.run(
            config: fixture.config,
            session: fixture.session,
            auth: { credential in
                guard case let .server(server) = credential, let app = server.app else {
                    throw GitHubAuthError.invalidPrivateKey("no App")
                }
                return NamedAuth(app: app)
            },
            guest: { $0.guestOverride },
            clock: fixture.manual.clock
        )

        #expect(lines.contains("  github work (https://api.example.ghe.com), App \(Self.clientId)"))
    }

    @Test func messagesAboutAnUnknownAppNameTheClientId() async {
        let registrations = GitHubRegistrations(apps: [], session: FakeGitHubSession(), credentials: GitHubCredentialCache(), holds: GitHubHolds())
        let registration = RecordedRegistration(apiURL: "https://api.github.com", app: .clientId(Self.clientId), scope: .organization("ios"), runnerName: "mac-1", runnerId: 7)
        let record = SchedulerFixture.record("macos-27-od1", app: .clientId(Self.clientId))

        #expect(await registrations.delete(registration) == .failed("this config names no App \(Self.clientId) on https://api.github.com"))
        #expect(RecordCleanup.missingApp(record) == "record macos-27-od1 needs App \(Self.clientId) on https://api.github.com, which this config does not name")
    }
}
