import Foundation
import Security
import Synchronization
import Testing
@testable import sand

private final class ReloadingAuth: GitHubAuthenticating {
    let app: GitHubApp = .appId(42)
    let outcome: GitHubAppKeyReload
    private let reloads = Mutex(0)

    init(outcome: GitHubAppKeyReload) {
        self.outcome = outcome
    }

    var reloadCount: Int {
        reloads.withLock { $0 }
    }

    func token(now: Date) throws -> String {
        "jwt"
    }

    func reloadKey(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult? {
        reloads.withLock { $0 += 1 }
        return GitHubAppKeyReloadResult(outcome: outcome, ranHere: true, setting: "privateKeyCommand")
    }
}

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])

    var all: [String] {
        lines.withLock { $0 }
    }

    func append(_ line: String) {
        lines.withLock { $0.append(line) }
    }
}

@Suite(.removesTemporaryFolders)
struct OnDemandKeyTests {
    private let root = TemporaryFolders.path("on-demand-keys")

    // A command that counts its runs in a file and prints the test key.
    private func countingCommand() throws -> (yaml: String, list: [String], counter: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pem = root.appendingPathComponent("app.pem")
        let counter = root.appendingPathComponent("runs")
        try Data(testKeyPEM.utf8).write(to: pem)
        FileManager.default.createFile(atPath: counter.path, contents: nil)
        let script = #"echo run >> "$1"; /bin/cat "$2""#
        return ("[/bin/sh, -c, '\(script)', sh, \(counter.path), \(pem.path)]", ["/bin/sh", "-c", script, "sh", counter.path, pem.path], counter)
    }

    private func runs(_ counter: URL) throws -> Int {
        try String(contentsOf: counter, encoding: .utf8).split(separator: "\n").count
    }

    @Test func anOnDemandSetupLoadsAKeyFromItsCommandOnceForEveryClient() async throws {
        let (command, _, counter) = try countingCommand()
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                maxRunners: 2
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyCommand: \(command), runnerName: mac } }
              - name: burst
                vm: { source: { type: local, name: golden } }
                warm: 0
                provisioner: { type: github, config: { appId: 2, organization: acme, privateKeyCommand: \(command), runnerName: burst } }
            """).path)
        let detector = GuestOSDetector(tartHome: root.appendingPathComponent("tart"))
        let uses = try RunSetup.keyUses(config: config, only: [], guest: { detector.guest(for: $0) })
        #expect(uses.map(\.names) == [["mac", "burst"]])

        let keys = try await RunSetup.loadKeys(uses)
        let setup = try await RunSetup.make(
            config: config,
            only: [],
            level: .critical,
            logSink: nil,
            processRunner: FakeVMHost(vmName: "unused"),
            guestDetector: detector,
            stateDirectory: root.appendingPathComponent("state/sand"),
            keys: keys,
            demandSession: FakeGitHubSession(),
            logger: Logger(label: "test", minimumLevel: .critical)
        )

        #expect(setup.scheduler != nil)
        #expect(setup.runners.map(\.vmName) == ["mac"])
        #expect(try runs(counter) == 1)
        let github = try #require(config.runners.first?.provisioner.github)
        let holder = try #require(keys.holder(for: github))
        #expect(setup.appKeys.holder(for: github) === holder)
        let auth = try #require(try DoctorJobs.appAuth(.runner(github), keys: setup.appKeys) as? GitHubAuth)
        #expect(auth.key === holder)
        setup.close()
    }

    @Test func onlyTheServedEntriesKeysAreLoaded() throws {
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: one
                vm: { source: { type: local, name: golden } }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyCommand: [/bin/echo, one], runnerName: one } }
              - name: two
                vm: { source: { type: local, name: golden } }
                warm: 0
                provisioner: { type: github, config: { appId: 2, organization: acme, privateKeyCommand: [/bin/echo, two], runnerName: two } }
            """).path)
        let guest: @Sendable (Config.VM) -> GuestOS? = { $0.guestOverride }
        #expect(try RunSetup.keyUses(config: config, only: ["one"], guest: guest).map(\.source) == [.command(["/bin/echo", "one"])])
        #expect(try RunSetup.keyUses(config: config, only: ["two"], guest: guest).map(\.source) == [.command(["/bin/echo", "two"])])
    }

    @Test func theDemandAuthSignsWithTheLoadedKey() async throws {
        let (_, command, counter) = try countingCommand()
        let runner = githubRunner(name: "burst", privateKeyCommand: command)
        let github = try #require(runner.provisioner.github)
        let keys = try await loadAppKeys([runner])
        let auth = try #require(try DoctorJobs.appAuth(.runner(github), keys: keys) as? GitHubAuth)
        #expect(auth.key === keys.holder(for: github))
        #expect(try jwtVerifies(try auth.token(now: Date()), with: try #require(SecKeyCopyPublicKey(auth.key.current))))
        #expect(try runs(counter) == 1)
        #expect(throws: GitHubAppKeys.NotLoaded.self) {
            _ = try DoctorJobs.appAuth(.runner(github), keys: GitHubAppKeys())
        }
    }

    @Test func anAppNothingServesGetsItsKeyForTheRunnersRecordedForIt() async throws {
        let (command, _, counter) = try countingCommand()
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyPath: \(root.appendingPathComponent("app.pem").path), runnerName: mac } }
              - name: burst
                vm: { source: { type: local, name: golden } }
                warm: 0
                provisioner: { type: github, config: { appId: 2, organization: acme, privateKeyCommand: \(command), runnerName: burst } }
            """).path)
        let keys = try await RunSetup.loadKeys(try RunSetup.keyUses(config: config, only: ["mac"], guest: { $0.guestOverride }))
        #expect(try runs(counter) == 0)

        let apps = await RecordCleanup.registrationApps(config: config, loaded: keys, logger: Logger(label: "test", minimumLevel: .critical))

        #expect(Set(apps.map(\.auth.app)) == [.appId(1), .appId(2)])
        #expect(try runs(counter) == 1)
    }

    @Test func onlyTheKeysOfTheAppsAskedForAreLoaded() async throws {
        let (command, _, counter) = try countingCommand()
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: mac
                vm: { source: { type: local, name: golden } }
                provisioner: { type: github, config: { appId: 1, organization: acme, privateKeyPath: \(root.appendingPathComponent("app.pem").path), runnerName: mac } }
              - name: burst
                vm: { source: { type: local, name: golden } }
                warm: 0
                provisioner: { type: github, config: { appId: 2, organization: acme, privateKeyCommand: \(command), runnerName: burst } }
            """).path)

        let apps = await RecordCleanup.registrationApps(config: config, loaded: GitHubAppKeys(), only: [AppIdentity(apiURL: "https://api.github.com", app: .appId(1))], logger: Logger(label: "test", minimumLevel: .critical))

        #expect(apps.map(\.auth.app) == [.appId(1)])
        #expect(try runs(counter) == 0)
    }

    @Test func theJobCheckSignsWithTheKeysTheKeyCheckLoaded() async throws {
        let (command, _, counter) = try countingCommand()
        let path = root.appendingPathComponent("sand.yml")
        // The memory check reads this Mac's images and memory, which this test leaves alone.
        try Data("""
            host: { memory: unlimited }
            runners:
              - name: mac
                vm: { source: { type: oci, image: ghcr.io/cirruslabs/macos-27-xcode:latest } }
                provisioner: { type: github, config: { serverUrl: https://example.ghe.com, appId: 1, organization: ios, privateKeyCommand: \(command), runnerName: mac } }
            """.utf8).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        let fixture = try DemandFixture(demandConfig())
        fixture.answerInstallation(1234, for: "ios")
        fixture.answerToken(1234)
        fixture.answerRepositories([(10, "ios/app")])
        fixture.answerGroups("ios")
        fixture.answerNoRuns("ios/app")
        let lines = Lines()

        let issues = try await Doctor.parse(["--jobs", "--config", path.path]).checkConfig(
            .given(path.path),
            jobs: Doctor.JobCheck(session: fixture.session, clock: fixture.manual.clock, stateDirectory: nil),
            report: { lines.append($0) }
        )

        #expect(issues == [.runnersSection])
        #expect(lines.all.contains("    organization ios: installation 1234, reachable"))
        #expect(fixture.sent("POST /app/installations/1234/access_tokens").count == 1)
        #expect(try runs(counter) == 1)
    }

    private func demandClient(_ fixture: DemandFixture, auth: GitHubAuthenticating, lines: Lines) throws -> GitHubDemandClient {
        try GitHubDemandClient(
            config: fixture.config,
            entries: [0],
            session: fixture.session,
            auth: auth,
            guest: { $0.guestOverride },
            credentials: fixture.credentials,
            holds: fixture.holds,
            clock: fixture.manual.clock,
            log: { _, message in lines.append(message) }
        )
    }

    @Test func aRejectedAppTokenOnTheDemandSideLoadsTheKeyAgainAndRetriesOnce() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.session.answer("GET", "/orgs/ios/installation", status: 401, body: #"{"message":"bad credentials"}"#)
        fixture.answerInstallation(7, for: "ios")
        let auth = ReloadingAuth(outcome: .replaced)
        let lines = Lines()

        _ = try await demandClient(fixture, auth: auth, lines: lines).poll(pollsLeft: 1)

        #expect(auth.reloadCount == 1)
        #expect(fixture.sent("GET /orgs/ios/installation").count == 2)
        #expect(lines.all == ["GitHub rejected the App token (401); loaded a new key from privateKeyCommand"])
    }

    @Test func theSameKeyOnTheDemandSideKeepsTheRejection() async throws {
        let fixture = try DemandFixture(demandConfig())
        fixture.session.answer("GET", "/orgs/ios/installation", status: 401, body: #"{"message":"bad credentials"}"#)
        let auth = ReloadingAuth(outcome: .unchanged)
        let lines = Lines()

        let snapshot = try await demandClient(fixture, auth: auth, lines: lines).poll(pollsLeft: 1)

        #expect(auth.reloadCount == 1)
        #expect(fixture.sent("GET /orgs/ios/installation").count == 1)
        #expect(snapshot.installations.allSatisfy { $0.state != .ok })
    }
}
