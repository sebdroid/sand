import Foundation
import Testing
@testable import sand

/// Answers GitHub API calls by method and full URL, and records every request it gets.
private final class RecordingGitHubAPI: URLSessionProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (status: Int, body: String)

    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var recorded: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { recorded } }
    var urls: [String] { requests.map { $0.url?.absoluteString ?? "" } }
    var methods: [String] { requests.map { $0.httpMethod ?? "" } }

    func on(_ method: String, _ url: String, status: Int = 200, body: String) {
        on(method, url) { _ in (status, body) }
    }

    func on(_ method: String, _ url: String, _ handler: @escaping Handler) {
        lock.withLock { handlers["\(method) \(url)"] = handler }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url?.absoluteString ?? ""
        let handler = lock.withLock { () -> Handler? in
            recorded.append(request)
            return handlers["\(request.httpMethod ?? "GET") \(url)"]
        }
        guard let handler, let requestURL = request.url else {
            throw URLError(.badURL)
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: requestURL, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

struct JITHostCase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let serverUrl: String?
    let apiURL: String
}

let jitHostCases: [JITHostCase] = [
    .init(testDescription: "github.com", serverUrl: nil, apiURL: "https://api.github.com"),
    .init(testDescription: "GitHub Enterprise Server", serverUrl: "https://ghes.example.com", apiURL: "https://ghes.example.com/api/v3"),
    .init(testDescription: "GHE.com", serverUrl: "https://octocorp.ghe.com", apiURL: "https://api.octocorp.ghe.com")
]

private let groupsPage1 = #"{"total_count":2,"runner_groups":[{"id":1,"name":"Default","default":true},{"id":4,"name":"Mac Fleet","default":false}]}"#

private func makeService(
    api: RecordingGitHubAPI,
    repository: String? = nil,
    serverUrl: String? = nil
) throws -> GitHubService {
    GitHubService(
        auth: MockAuth(),
        session: api,
        organization: "org",
        repository: repository,
        host: try GitHubHost(serverUrl: serverUrl)
    )
}

private func answerTokenExchange(_ api: RecordingGitHubAPI, apiURL: String = "https://api.github.com", repository: String? = nil) {
    let installation = repository.map { "\(apiURL)/repos/org/\($0)/installation" } ?? "\(apiURL)/orgs/org/installation"
    api.on("GET", installation, body: #"{"id":1}"#)
    api.on("POST", "\(apiURL)/app/installations/1/access_tokens", body: #"{"token":"access"}"#)
}

private func jitConfigBody(_ request: URLRequest?) throws -> [String: Any] {
    let data = try #require(request?.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite(.removesTemporaryFolders) struct GitHubJITConfigServiceTests {
    @Test(arguments: jitHostCases)
    func organizationRunnerRequestsUseTheHost(_ host: JITHostCase) async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api, apiURL: host.apiURL)
        api.on("GET", "\(host.apiURL)/orgs/org/actions/runner-groups?per_page=100&page=1", body: groupsPage1)
        api.on("POST", "\(host.apiURL)/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"runner":{"id":23},"encoded_jit_config":"ZW5jb2RlZA=="}"#)
        let service = try makeService(api: api, serverUrl: host.serverUrl)

        let config = try await service.jitRunnerConfig(name: "runner-1-0a1b2", labels: ["self-hosted", "macOS", "ARM64", "sand"], runnerGroup: "mac fleet")

        #expect(config == "ZW5jb2RlZA==")
        #expect(api.urls == [
            "\(host.apiURL)/orgs/org/installation",
            "\(host.apiURL)/app/installations/1/access_tokens",
            "\(host.apiURL)/orgs/org/actions/runner-groups?per_page=100&page=1",
            "\(host.apiURL)/orgs/org/actions/runners/generate-jitconfig"
        ])
        #expect(api.methods == ["GET", "POST", "GET", "POST"])
    }

    @Test(arguments: jitHostCases)
    func repositoryRunnerRequestsUseTheHostAndGroupOne(_ host: JITHostCase) async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api, apiURL: host.apiURL, repository: "repo")
        api.on("POST", "\(host.apiURL)/repos/org/repo/actions/runners/generate-jitconfig", status: 201, body: #"{"encoded_jit_config":"cmVwbw=="}"#)
        let service = try makeService(api: api, repository: "repo", serverUrl: host.serverUrl)

        let config = try await service.jitRunnerConfig(name: "runner-1-0a1b2", labels: ["self-hosted"], runnerGroup: nil)

        #expect(config == "cmVwbw==")
        #expect(api.urls == [
            "\(host.apiURL)/repos/org/repo/installation",
            "\(host.apiURL)/app/installations/1/access_tokens",
            "\(host.apiURL)/repos/org/repo/actions/runners/generate-jitconfig"
        ])
        #expect(try jitConfigBody(api.requests.last)["runner_group_id"] as? Int == 1)
    }

    @Test func requestBodyCarriesNameGroupIdAndLabelsInOrder() async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: groupsPage1)
        api.on("POST", "https://api.github.com/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"encoded_jit_config":"x"}"#)
        let service = try makeService(api: api)

        _ = try await service.jitRunnerConfig(name: "runner-1-0a1b2", labels: ["self-hosted", "macOS", "ARM64", "sand", "fast"], runnerGroup: "MAC FLEET")

        let request = try #require(api.requests.last)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access")
        let body = try jitConfigBody(request)
        #expect(Set(body.keys) == ["name", "runner_group_id", "labels"])
        #expect(body["name"] as? String == "runner-1-0a1b2")
        #expect(body["runner_group_id"] as? Int == 4)
        #expect(body["labels"] as? [String] == ["self-hosted", "macOS", "ARM64", "sand", "fast"])
    }

    @Test func withoutRunnerGroupTheDefaultGroupIsUsed() async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: #"{"total_count":2,"runner_groups":[{"id":4,"name":"Mac Fleet","default":false},{"id":9,"name":"Everyone","default":true}]}"#)
        api.on("POST", "https://api.github.com/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"encoded_jit_config":"x"}"#)
        let service = try makeService(api: api)

        _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: nil)

        #expect(try jitConfigBody(api.requests.last)["runner_group_id"] as? Int == 9)
    }

    @Test func runnerGroupLookupFollowsPages() async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        let firstPage = (1...100).map { #"{"id":\#($0 + 100),"name":"group-\#($0)","default":\#($0 == 1)}"# }.joined(separator: ",")
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: #"{"total_count":101,"runner_groups":[\#(firstPage)]}"#)
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=2", body: #"{"total_count":101,"runner_groups":[{"id":777,"name":"Mac Fleet","default":false}]}"#)
        api.on("POST", "https://api.github.com/orgs/org/actions/runners/generate-jitconfig", status: 201, body: #"{"encoded_jit_config":"x"}"#)
        let service = try makeService(api: api)

        _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: "Mac Fleet")

        #expect(try jitConfigBody(api.requests.last)["runner_group_id"] as? Int == 777)
    }

    @Test func unknownRunnerGroupFailsBeforeAnyRunnerIsRegistered() async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: groupsPage1)
        let service = try makeService(api: api)

        let error = await #expect(throws: GitHubRunnerGroupError.self) {
            _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: "linux fleet")
        }

        #expect(error?.description == "no runner group named 'linux fleet' in organization org; GitHub lists: Default, Mac Fleet")
        #expect(!api.urls.contains { $0.hasSuffix("/generate-jitconfig") })
    }

    private func missingGroupMessage(pages: [String], runnerGroup: String? = "linux fleet") async throws -> String? {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        for (index, body) in pages.enumerated() {
            api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=\(index + 1)", body: body)
        }
        let service = try makeService(api: api)
        let error = await #expect(throws: GitHubRunnerGroupError.self) {
            _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: runnerGroup)
        }
        return error?.description
    }

    private func groupsPage(total: Int, _ names: [String], firstID: Int = 1) -> String {
        let groups = names.enumerated().map { index, name in
            let encoded = String(data: try! JSONEncoder().encode(name), encoding: .utf8)!
            return #"{"id":\#(firstID + index),"name":\#(encoded),"default":false}"#
        }
        return #"{"total_count":\#(total),"runner_groups":[\#(groups.joined(separator: ","))]}"#
    }

    @Test func aMissingGroupSaysWhenGitHubListsNone() async throws {
        let message = try await missingGroupMessage(pages: [groupsPage(total: 0, [])])

        #expect(message == "no runner group named 'linux fleet' in organization org; GitHub lists no runner groups")
    }

    @Test func aMissingDefaultGroupNamesTheListedGroups() async throws {
        let message = try await missingGroupMessage(pages: [groupsPage(total: 2, ["Mac Fleet", "Linux"])], runnerGroup: nil)

        #expect(message == "no default runner group in organization org; GitHub lists: Mac Fleet, Linux")
    }

    @Test func aMissingGroupListsAtMostTwentyNames() async throws {
        let names = (1...23).map { "group-\($0)" }
        let message = try await missingGroupMessage(pages: [groupsPage(total: 23, names)])

        let shown = names.prefix(20).joined(separator: ", ")
        #expect(message == "no runner group named 'linux fleet' in organization org; GitHub lists: \(shown) and 3 more")
    }

    @Test func aMissingGroupWritesControlCharactersInListedNames() async throws {
        let message = try await missingGroupMessage(pages: [groupsPage(total: 2, ["Default", "mac\nos\u{1B}[31m"])])

        #expect(message == #"no runner group named 'linux fleet' in organization org; GitHub lists: Default, mac\x0aos\x1b[31m"#)
    }

    @Test func aMissingGroupListsNamesFromEveryPage() async throws {
        let message = try await missingGroupMessage(pages: [
            groupsPage(total: 3, ["Default", "Mac Fleet"]),
            groupsPage(total: 3, ["Linux"], firstID: 3)
        ])

        #expect(message == "no runner group named 'linux fleet' in organization org; GitHub lists: Default, Mac Fleet, Linux")
    }

    @Test func runnerGroupLookupStopsAtAnEmptyPage() async throws {
        let api = RecordingGitHubAPI()
        answerTokenExchange(api)
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: groupsPage1.replacingOccurrences(of: #""total_count":2"#, with: #""total_count":500"#))
        api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=2", body: #"{"total_count":500,"runner_groups":[]}"#)
        let service = try makeService(api: api)

        await #expect(throws: GitHubRunnerGroupError.self) {
            _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: "linux fleet")
        }

        #expect(api.urls.filter { $0.contains("/runner-groups") }.count == 2)
    }
}

@Suite(.removesTemporaryFolders) struct GitHubJITConfigRegistrationKeyTests {
    private func load(registration: String?) throws -> GitHubProvisionerConfig? {
        let yaml = ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest } }",
            key: "privateKeyPath: ~/key.pem",
            serverKeys: registration.map { ["registration: \($0)"] } ?? []
        )
        return try ConfigYAML.load(yaml).warmRouteRunners().first?.config.provisioner.github
    }

    private func issues(registration: GitHubProvisionerConfig.Registration?) throws -> [ConfigValidationIssue] {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        let yaml = ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest } }",
            key: "privateKeyPath: \(keyURL.path)",
            serverKeys: registration.map { ["registration: \($0.rawValue)"] } ?? []
        )
        return ConfigValidator().validate(try ConfigYAML.load(yaml))
    }

    @Test func registrationDefaultsToJIT() throws {
        let github = try #require(try load(registration: nil))
        #expect(github.registration == nil)
        #expect(github.resolvedRegistration == .jit)
    }

    @Test(arguments: [("jit", GitHubProvisionerConfig.Registration.jit), ("token", .token)])
    func registrationSurvivesConfigLoad(_ value: String, _ expected: GitHubProvisionerConfig.Registration) throws {
        let github = try #require(try load(registration: value))
        #expect(github.resolvedRegistration == expected)
        #expect(github.privateKeyPath == ("~/key.pem" as NSString).expandingTildeInPath)
    }

    @Test func unknownRegistrationFailsToLoad() {
        let error = #expect(throws: DecodingError.self) {
            _ = try load(registration: "pat")
        }
        #expect(String(describing: error).contains("pat"))
    }

    @Test func fullFixtureSetsRegistration() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/sample_runner_types_full_config.yml")
        let config = try Config.load(path: fixture.path)
        #expect(config.github.map(\.registration) == [.jit, nil])
        #expect(config.github[0].overrides.map(\.registration) == [.jit])
    }

    @Test(arguments: [nil, GitHubProvisionerConfig.Registration.jit])
    func jitRegistrationHasNoIssues(_ registration: GitHubProvisionerConfig.Registration?) throws {
        #expect(try issues(registration: registration).isEmpty)
    }

    @Test func tokenRegistrationWarns() throws {
        #expect(try issues(registration: .token) == [
            ConfigValidationIssue(
                severity: .warning,
                message: "github github.com: registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."
            )
        ])
    }
}

/// Fails every request, so the runner version lookup falls back to the verified tarball in the cache.
private final class OfflineURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

/// Records the remote command of every provisioner command a runner starts over ssh.
private final class StartedCommands: ProcessRunning, @unchecked Sendable {
    let host: FakeVMHost
    private let lock = NSLock()
    private var started: [String] = []

    init(host: FakeVMHost) {
        self.host = host
    }

    var commands: [String] { lock.withLock { started } }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        try await host.run(executable: executable, arguments: arguments, wait: wait)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil, standardInput: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?, standardInput: StandardInput?) throws -> ProcessHandle {
        if executable == "ssh", let remote = arguments.last {
            let command = remote
                .dropFirst("/bin/bash -lc '".count)
                .dropLast()
                .replacingOccurrences(of: #"'"'"'"#, with: "'")
            lock.withLock { started.append(command) }
        }
        return try host.start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines, standardInput: standardInput)
    }
}

private struct RunnerFixture {
    let runner: Runner
    let commands: StartedCommands
    let logPath: String
}

private func makeGitHubRunner(
    host: FakeVMHost,
    api: RecordingGitHubAPI,
    registration: GitHubProvisionerConfig.Registration?,
    labels: RunnerLabels = RunnerLabels(changes: [LabelChange(add: ["fast"])]),
    hostDisk: HostDisk? = nil,
    observer: RunnerObserver? = nil,
    uname: String = "Darwin\narm64\n"
) throws -> RunnerFixture {
    let directory = try TemporaryFolders.make("runner")
    let tarball = directory.appendingPathComponent("actions-runner-osx-arm64-2.330.0.tar.gz")
    try Data("runner".utf8).writeUnsynced(to: tarball)
    try Data(try RunnerCache.sha256(ofFileAt: tarball.path).utf8).writeUnsynced(to: URL(fileURLWithPath: tarball.path + ".sha256"))
    let logPath = directory.appendingPathComponent("sand.log").path
    let sink = try LogFileSink(path: logPath)

    host.onExec("uname -s") { _ in succeeded(uname) }
    let commands = StartedCommands(host: host)
    let logger = Logger(label: "test", minimumLevel: .critical)
    let tart = Tart(processRunner: commands, logger: logger)
    let github = GitHubProvisionerConfig(
        appId: 1,
        organization: "org",
        repository: nil,
        privateKeyPath: "/dev/null",
        runnerName: "slot",
        labels: labels,
        registration: registration
    )
    let config = Config.RunnerConfig(
        name: host.vmName,
        vm: Config.VM(
            source: .init(type: .local, image: nil, name: "golden"),
            hardware: nil,
            mounts: [],
            runnerCache: .copy, runnerCacheFolder: directory.path,
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        ),
        provisioner: .init(type: .github, script: nil, github: github),
        preRun: nil,
        postRun: nil,
        stopAfter: 1,
        healthCheck: nil
    )
    let offline = URLSessionConfiguration.ephemeral
    offline.protocolClasses = [OfflineURLProtocol.self]
    let ending = firstFailureParking(host.vmName, stopAfter: config.stopAfter)
    let runner = Runner(
        tart: tart,
        github: GitHubService(auth: MockAuth(), session: api, organization: "org", repository: nil, host: .dotCom),
        provisioner: GitHubProvisioner(),
        runnerVersionResolver: GitHubRunnerVersionResolver(session: URLSession(configuration: offline)),
        runnerCache: RunnerCache(download: { _ in throw URLError(.notConnectedToInternet) }),
        config: config,
        shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger), logger: logger),
        control: RunnerControl(),
        vmName: host.vmName,
        logLabel: host.vmName,
        logLevel: .debug,
        logSink: sink,
        sshRetryDelays: Runner.defaultSSHRetryDelays.map { _ in 0.01 },
        sshWaitInterval: 0.001,
        hostDisk: hostDisk,
        observer: observer,
        budget: config.stopAfter.map { RunBudget(limit: $0) },
        parking: ending.parking,
        parkEndsRun: ending.parkEndsRun
    )
    return RunnerFixture(runner: runner, commands: commands, logPath: logPath)
}

/// Answers the calls of one github provisioner run, and of deleting the runner at teardown.
private func answerGitHubRun(_ api: RecordingGitHubAPI, encodedJITConfig: String) {
    answerTokenExchange(api)
    api.on("POST", "https://api.github.com/orgs/org/actions/runners/registration-token", status: 201, body: #"{"token":"registration-secret"}"#)
    api.on("GET", "https://api.github.com/orgs/org/actions/runner-groups?per_page=100&page=1", body: groupsPage1)
    api.on("POST", "https://api.github.com/orgs/org/actions/runners/generate-jitconfig") { request in
        let name = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])?["name"] as? String ?? ""
        api.on("GET", "https://api.github.com/orgs/org/actions/runners?name=\(name)", body: #"{"runners":[{"id":42,"name":"\#(name)"}]}"#)
        return (201, #"{"runner":{"id":42},"encoded_jit_config":"\#(encodedJITConfig)"}"#)
    }
    api.on("DELETE", "https://api.github.com/orgs/org/actions/runners/42", status: 204, body: "")
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5))) struct GitHubJITConfigRunnerTests {
    private let encodedJITConfig = "eyJjcmVkZW50aWFscyI6InNlY3JldCJ9"

    @Test func jitRegistrationRunsTheRunnerWithItsOwnConfig() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: nil)

        try await fixture.runner.run()

        #expect(fixture.commands.commands == [
            "rm -rf ~/actions-runner && mkdir ~/actions-runner",
            "tar xzf ~/actions-runner.tar.gz -C ~/actions-runner",
            "echo \"Runner extracted\"",
            GitHubProvisioner.jitConfigInput(encodedJITConfig).prelude + "~/actions-runner/run.sh"
        ])
        let request = try #require(api.requests.first { $0.url?.path == "/orgs/org/actions/runners/generate-jitconfig" })
        let body = try jitConfigBody(request)
        #expect(body["labels"] as? [String] == ["self-hosted", "macOS", "ARM64", "sand", "fast"])
        #expect(body["runner_group_id"] as? Int == 1)
        #expect((body["name"] as? String)?.wholeMatch(of: /slot-[0-9a-f]{5}/) != nil)
        #expect(!api.urls.contains { $0.hasSuffix("/registration-token") })
    }

    @Test func aWarmVMGivesItsDiskAllowanceBackOnceItsRunnerStartsAndIsForgottenOnceItEnds() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        let free = 50 << 30
        let disk = HostDisk(limit: DiskLimit(), reading: FakeDiskReading(freeBytes: free), tartHome: TemporaryFolders.path("tart"))
        let observer = DiskObserver(disk: disk)
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: nil, hostDisk: disk, observer: observer)

        try await fixture.runner.run()

        #expect(observer.seen.entries.filter { !$0.hasPrefix("listening") && !$0.hasPrefix("busy") } == ["booting \(free - (1 << 30))", "started \(free)", "finished \(free)"])
    }

    @Test func jitConfigNeverReachesTheLog() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        let host = FakeVMHost(vmName: "slot")
        host.onStart(GitHubProvisioner.jitConfigVariable) { [encodedJITConfig] _ in
            ProcessHandle(waitAsync: { succeeded("runner read \(encodedJITConfig)\n") }, terminate: {})
        }
        let fixture = try makeGitHubRunner(host: host, api: api, registration: .jit)

        try await fixture.runner.run()

        let log = try String(contentsOfFile: fixture.logPath, encoding: .utf8)
        #expect(log.contains("~/actions-runner/run.sh"))
        #expect(!log.contains(GitHubProvisioner.jitConfigVariable))
        #expect(log.contains("runner read [REDACTED]"))
        #expect(!log.contains(encodedJITConfig))
    }

    @Test(arguments: ["ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/==", "a' $(touch ~/evaluated); 'b"])
    func theJITConfigReachesTheRunnerOnStandardInputAndInNoArgument(config: String) async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: config)
        let host = FakeVMHost(vmName: "slot")
        let fixture = try makeGitHubRunner(host: host, api: api, registration: .jit)

        try await fixture.runner.run()

        let listen = try #require(host.startedSSHArguments.last { $0.last?.contains("actions-runner/run.sh") == true })
        // Quoting splits a value with a quote in it, so the check looks past the quotes and backslashes.
        let unquoted = { (text: String) in text.filter { !"'\"\\".contains($0) } }
        #expect(!host.startedSSHArguments.contains { $0.contains { unquoted($0).contains(unquoted(config)) } })
        let input = host.standardInputs.last { $0.remote == listen.last }?.data
        #expect(input == Data((config + "\n").utf8))

        let guest = try GuestStandIn()
        _ = try await guest.run(sshArguments: listen, standardInput: input)
        #expect(guest.seen("run.sh") == .init(arguments: [], jitConfig: config, token: nil))
        #expect(!guest.exists("evaluated"))
    }

    @Test func theRegistrationTokenReachesConfigShOnStandardInputAndInNoArgument() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        api.on("GET", "https://api.github.com/orgs/org/actions/runners") { _ in (200, #"{"runners":[]}"#) }
        let host = FakeVMHost(vmName: "slot")
        let fixture = try makeGitHubRunner(host: host, api: api, registration: .token)

        try await fixture.runner.run()

        #expect(!host.startedSSHArguments.contains { $0.contains { $0.contains("registration-secret") } })
        let configure = try #require(host.startedSSHArguments.first { $0.last?.contains("actions-runner/config.sh") == true })
        #expect(host.standardInputs.map(\.remote) == [configure.last])
        let input = host.standardInputs.first?.data
        #expect(input == Data("registration-secret\n".utf8))

        let guest = try GuestStandIn()
        _ = try await guest.run(sshArguments: configure, standardInput: input)
        let seen = try #require(guest.seen("config.sh"))
        #expect(seen.token == "registration-secret")
        #expect(!seen.arguments.contains("registration-secret"))
        #expect(!seen.arguments.contains("--token"))
        #expect(seen.arguments.contains("--unattended"))
        #expect(seen.arguments.suffix(3) == ["--no-default-labels", "--labels", "self-hosted,macOS,ARM64,sand,fast"])
    }

    @Test func runnerIsDeletedWhenTheVMFailsBeforeTheRunnerStarts() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        let host = FakeVMHost(vmName: "slot")
        host.onStart(GitHubProvisioner.jitConfigVariable) { _ in
            ProcessHandle(waitAsync: { throw sshFailure(exitCode: 255) }, terminate: {})
        }
        let fixture = try makeGitHubRunner(host: host, api: api, registration: .jit)

        #expect(await firstFailure(fixture.runner) == "run.sh: exit 255 before Listening for Jobs")

        let request = try #require(api.requests.first { $0.url?.path == "/orgs/org/actions/runners/generate-jitconfig" })
        let name = try #require(try jitConfigBody(request)["name"] as? String)
        #expect(api.urls.last == "https://api.github.com/orgs/org/actions/runners/42")
        #expect(api.methods.last == "DELETE")
        #expect(!api.urls.contains("https://api.github.com/orgs/org/actions/runners?name=\(name)"))
    }

    @Test func tokenRegistrationRunsConfigShWithEveryLabel() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        api.on("GET", "https://api.github.com/orgs/org/actions/runners") { _ in (200, #"{"runners":[]}"#) }
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: .token)

        try await fixture.runner.run()

        let commands = fixture.commands.commands
        let name = try #require(commands.dropFirst(3).first?.firstMatch(of: #/--name (slot-[0-9a-f]{5}) /#)?.1)
        #expect(commands == [
            "rm -rf ~/actions-runner && mkdir ~/actions-runner",
            "tar xzf ~/actions-runner.tar.gz -C ~/actions-runner",
            "echo \"Runner extracted\"",
            GitHubProvisioner.tokenInput("registration-secret").prelude + "~/actions-runner/config.sh --url https://github.com/org --name \(name) --ephemeral --unattended --replace --no-default-labels --labels 'self-hosted,macOS,ARM64,sand,fast'",
            "echo \"Runner configured, starting ~/actions-runner/run.sh\"",
            "~/actions-runner/run.sh"
        ])
        #expect(Array(api.urls.prefix(3)) == [
            "https://api.github.com/orgs/org/installation",
            "https://api.github.com/app/installations/1/access_tokens",
            "https://api.github.com/orgs/org/actions/runners/registration-token"
        ])
        #expect(!api.urls.contains { $0.contains("/runner-groups") || $0.hasSuffix("/generate-jitconfig") })
        let log = try String(contentsOfFile: fixture.logPath, encoding: .utf8)
        #expect(!log.contains("registration-secret"))
    }

    // Both ways of registering give the runner the labels the route has, so a removed label stays off.
    private static let removingSelfHosted = RunnerLabels(typeName: "macos-xcode", changes: [LabelChange(add: ["xcode"], remove: ["self-hosted"])], routeFacts: .route(guest: .macos))

    // The version comes from the VM's own system, read with its platform just before it registers, after whatever a
    // login profile prints; the route's guess never decides it.
    @Test func aWarmRunnerRegistersWithTheVersionItsVMSays() async throws {
        for (uname, labels) in [
            ("Last login: today\nversion=27.1\nDarwin\narm64\n", ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "macos-27", "xcode"]),
            ("version=\nDarwin\narm64\n", ["self-hosted", "macOS", "ARM64", "sand", "macos-xcode", "xcode"]),
        ] {
            let api = RecordingGitHubAPI()
            answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
            let routeLabels = RunnerLabels(typeName: "macos-xcode", changes: [LabelChange(add: ["xcode"])], routeFacts: .route(guest: .macos))
            let observer = LabelObserver()
            let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: .jit, labels: routeLabels, observer: observer, uname: uname)

            try await fixture.runner.run()

            let request = try #require(api.requests.first { $0.url?.path == "/orgs/org/actions/runners/generate-jitconfig" })
            #expect(try jitConfigBody(request)["labels"] as? [String] == labels)
            #expect(observer.registered == [labels])
        }
    }

    @Test func aTokenRunnerRegistersWithTheVersionItsVMSays() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        api.on("GET", "https://api.github.com/orgs/org/actions/runners") { _ in (200, #"{"runners":[]}"#) }
        let routeLabels = RunnerLabels(typeName: "macos-xcode", changes: [LabelChange(add: ["xcode"])], routeFacts: .route(guest: .macos))
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: .token, labels: routeLabels, uname: "version=27.1\nDarwin\narm64\n")

        try await fixture.runner.run()

        let configure = try #require(fixture.commands.commands.first { $0.contains("actions-runner/config.sh") })
        #expect(configure.hasSuffix(" --no-default-labels --labels 'self-hosted,macOS,ARM64,sand,macos-xcode,macos-27,xcode'"))
    }

    @Test func aJustInTimeRunnerLeavesOutARemovedLabel() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: .jit, labels: Self.removingSelfHosted)

        try await fixture.runner.run()

        let request = try #require(api.requests.first { $0.url?.path == "/orgs/org/actions/runners/generate-jitconfig" })
        #expect(try jitConfigBody(request)["labels"] as? [String] == ["macOS", "ARM64", "sand", "macos-xcode", "xcode"])
    }

    @Test func aTokenRunnerLeavesOutARemovedLabel() async throws {
        let api = RecordingGitHubAPI()
        answerGitHubRun(api, encodedJITConfig: encodedJITConfig)
        api.on("GET", "https://api.github.com/orgs/org/actions/runners") { _ in (200, #"{"runners":[]}"#) }
        let fixture = try makeGitHubRunner(host: FakeVMHost(vmName: "slot"), api: api, registration: .token, labels: Self.removingSelfHosted)

        try await fixture.runner.run()

        let configure = try #require(fixture.commands.commands.first { $0.contains("actions-runner/config.sh") })
        #expect(configure.hasSuffix(" --ephemeral --unattended --replace --no-default-labels --labels 'macOS,ARM64,sand,macos-xcode,xcode'"))
    }
}

/// Notes the labels each warm runner registered with, which the scheduler counts against a job's.
private final class LabelObserver: RunnerObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var lists: [[String]] = []

    var registered: [[String]] {
        lock.withLock { lists }
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {}

    func warmRunner(_ vm: String, registeredWith labels: [String]) async {
        lock.withLock { lists.append(labels) }
    }
}

/// Notes the free disk a HostDisk shows as each warm phase begins.
private final class DiskObserver: RunnerObserver {
    let disk: HostDisk
    let seen = EventLog()

    init(disk: HostDisk) {
        self.disk = disk
    }

    func warmRunner(_ vm: String, didEnter phase: WarmPhase) async {
        let name = switch phase {
        case .booting: "booting"
        case .started: "started"
        case .listening: "listening"
        case .busy: "busy"
        case .finished: "finished"
        }
        seen.append("\(name) \(await disk.view().freeBytes)")
    }
}
