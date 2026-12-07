import Foundation

protocol URLSessionProtocol: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: URLSessionProtocol {}

enum GitHubServiceError: LocalizedError {
    case invalidResponse(url: String)
    case invalidURL(String)
    case httpError(status: Int, url: String, body: String)
    case requestFailed(url: String, reason: String)
    case held(Hold)
    // A hold stopped a registration before its request went out, so GitHub made no runner.
    case heldBeforeSending(Hold)
    case missingRunnerID

    var errorDescription: String? {
        switch self {
        case let .invalidResponse(url):
            return "GitHub API returned an unexpected response for \(url)"
        case let .invalidURL(url):
            return "not a valid GitHub API URL: \(url)"
        case let .httpError(status, url, body):
            struct Message: Decodable { let message: String }
            guard let message = try? JSONDecoder().decode(Message.self, from: Data(body.utf8)).message else {
                return "GitHub API returned \(status) for \(url)"
            }
            return "GitHub API returned \(status) for \(url): \(message.split(whereSeparator: \.isNewline).joined(separator: " ").escapingControlCharacters())"
        case let .requestFailed(url, reason):
            return "GitHub API request to \(url) failed: \(reason)"
        case let .held(hold), let .heldBeforeSending(hold):
            switch hold.reason {
            case .rateLimited:
                return "GitHub's rate limit holds these requests until \(DoctorJobs.clockTime(hold.untilDate))"
            case let .missingPermission(message):
                let reason = message.split(whereSeparator: \.isNewline).joined(separator: " ").escapingControlCharacters()
                return "GitHub refused a request for a missing permission (\(reason)); sand tries again at \(DoctorJobs.clockTime(hold.untilDate))"
            }
        case .missingRunnerID:
            return "GitHub's answer to generate-jitconfig has no runner id"
        }
    }
}

struct JITRunner: Sendable, Equatable {
    let id: Int
    let name: String
    let encodedConfig: String
}

struct GitHubService: Sendable {
    static let maxErrorBodyBytes = 1024
    static let repositoryRunnerGroupID = 1

    struct InstallationResponse: Decodable {
        let id: Int
    }

    struct AccessTokenResponse: Decodable {
        let token: String
        let expiresAt: String?
    }

    struct RunnerTokenResponse: Decodable {
        let token: String
    }

    struct JITConfigRequest: Encodable {
        let name: String
        let runnerGroupId: Int
        let labels: [String]
    }

    struct JITConfigResponse: Decodable {
        struct Runner: Decodable {
            let id: Int
        }

        let runner: Runner?
        let encodedJitConfig: String

        private enum CodingKeys: String, CodingKey {
            case runner
            case encodedJitConfig
        }

        // Today's path reads only the config, so a runner object it cannot read must not fail it.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            runner = try? container.decodeIfPresent(Runner.self, forKey: .runner)
            encodedJitConfig = try container.decode(String.self, forKey: .encodedJitConfig)
        }
    }

    struct RunnerGroupsResponse: Decodable {
        struct RunnerGroup: Decodable {
            let id: Int
            let name: String
            let `default`: Bool
        }

        let totalCount: Int
        let runnerGroups: [RunnerGroup]
    }

    struct RunnersResponse: Decodable {
        struct Runner: Decodable {
            let id: Int
            let name: String
        }

        let runners: [Runner]
    }


    let auth: GitHubAuthenticating
    let session: URLSessionProtocol
    let organization: String
    let repository: String?
    let host: GitHubHost
    let credentials: GitHubCredentialCache
    let holds: GitHubHolds?
    // Where a reload of the App's key is logged.
    let log: (@Sendable (LogLevel, String) -> Void)?
    private let transport: GitHubTransport

    // With holds, every call checks and records the hold of its counter: the installation lookup and the
    // token mint on .app, the runner group listing on .polling, and the runner calls on .registration.
    init(
        auth: GitHubAuthenticating,
        session: URLSessionProtocol,
        organization: String,
        repository: String?,
        host: GitHubHost,
        credentials: GitHubCredentialCache = GitHubCredentialCache(),
        holds: GitHubHolds? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        log: (@Sendable (LogLevel, String) -> Void)? = nil
    ) {
        self.auth = auth
        self.session = session
        self.organization = organization
        self.repository = repository
        self.host = host
        self.credentials = credentials
        self.holds = holds
        self.log = log
        transport = GitHubTransport(host: host, session: session, cachePolicy: cachePolicy)
    }

    func runnerRegistrationToken() async throws -> String {
        let access = try await installationAccessToken()
        let tokenResponse: RunnerTokenResponse = try await request(path: registrationTokenPath(), method: "POST", token: access.token, key: key(.registration, access.installation))
        return tokenResponse.token
    }

    func jitRunner(name: String, labels: [String], runnerGroup: String?) async throws -> JITRunner {
        let response = try await generateJITConfig(name: name, labels: labels, runnerGroup: runnerGroup)
        guard let runner = response.runner else {
            throw GitHubServiceError.missingRunnerID
        }
        return JITRunner(id: runner.id, name: name, encodedConfig: response.encodedJitConfig)
    }

    func jitRunnerConfig(name: String, labels: [String], runnerGroup: String?) async throws -> String {
        try await generateJITConfig(name: name, labels: labels, runnerGroup: runnerGroup).encodedJitConfig
    }

    func deleteRunner(named name: String) async throws -> Bool {
        let access = try await installationAccessToken()
        let response: RunnersResponse = try await request(path: runnerLookupPath(name), method: "GET", token: access.token, key: key(.registration, access.installation))
        guard let runner = response.runners.first(where: { $0.name == name }) else {
            return false
        }
        try await send(path: "\(runnersPath())/\(runner.id)", method: "DELETE", token: access.token, key: key(.registration, access.installation))
        return true
    }

    // A 2xx does not prove the runner existed: GitHub answers 204 for an unknown ID.
    func deleteRunner(id: Int) async -> DeleteAnswer {
        switch await runnerCall(path: "\(runnersPath())/\(id)", method: "DELETE") {
        case .answered(let response) where (200...299).contains(response.status):
            return .deleted
        case .answered(let response) where response.status == 404:
            return .notFound
        case .answered(let response) where response.status == 422:
            return .busy(response.message)
        case .answered(let response):
            return .failed("the delete of runner \(id) answered \(response.status) \(response.message)")
        case .held(let hold):
            return .held(hold)
        case .failed(let message):
            return .failed("the delete of runner \(id) failed: \(message)")
        }
    }

    func runner(id: Int) async -> RunnerCheck {
        switch await runnerCall(path: "\(runnersPath())/\(id)", method: "GET") {
        case .answered(let response) where (200...299).contains(response.status):
            return .exists
        case .answered(let response) where response.status == 404:
            return .gone
        case .answered(let response):
            return .failed("the lookup of runner \(id) answered \(response.status) \(response.message)")
        case .held(let hold):
            return .held(hold)
        case .failed(let message):
            return .failed("the lookup of runner \(id) failed: \(message)")
        }
    }

    // Only runners whose name equals the given one exactly, since the name carries sand's random suffix.
    func runnerIDs(named name: String) async -> NameLookup {
        switch await runnerCall(path: runnerLookupPath(name), method: "GET") {
        case .answered(let response) where (200...299).contains(response.status):
            guard let found = try? Self.decoder().decode(RunnersResponse.self, from: response.body) else {
                return .failed("the lookup of runner \(name) answered a body sand could not read")
            }
            let ids = found.runners.filter { $0.name == name }.map(\.id)
            return ids.isEmpty ? .none : .found(ids)
        case .answered(let response):
            return .failed("the lookup of runner \(name) answered \(response.status) \(response.message)")
        case .held(let hold):
            return .held(hold)
        case .failed(let message):
            return .failed("the lookup of runner \(name) failed: \(message)")
        }
    }

    private func generateJITConfig(name: String, labels: [String], runnerGroup: String?) async throws -> JITConfigResponse {
        let access: (token: String, installation: Int)
        let runnerGroupId: Int
        do {
            access = try await installationAccessToken()
            if let holds, let hold = await holds.hold(for: key(.registration, access.installation)) {
                throw GitHubServiceError.held(hold)
            }
            runnerGroupId = try await runnerGroupID(named: runnerGroup, token: access.token, installation: access.installation)
        } catch GitHubServiceError.held(let hold) {
            throw GitHubServiceError.heldBeforeSending(hold)
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(JITConfigRequest(name: name, runnerGroupId: runnerGroupId, labels: labels))
        return try await request(path: "\(runnersPath())/generate-jitconfig", method: "POST", token: access.token, body: body, key: key(.registration, access.installation))
    }

    private enum RunnerCallOutcome {
        case answered(GitHubResponse)
        case held(Hold)
        case failed(String)
    }

    private func runnerCall(path: String, method: String) async -> RunnerCallOutcome {
        do {
            let access = try await installationAccessToken()
            let exchange = try await exchange(path: path, method: method, token: access.token, body: nil, key: key(.registration, access.installation))
            if let hold = exchange.hold {
                return .held(hold)
            }
            return .answered(exchange.response)
        } catch GitHubServiceError.held(let hold) {
            return .held(hold)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // For the tool cache builder's actions.add: the token this service already mints, from the same cache.
    func installationToken() async throws -> String {
        try await installationAccessToken().token
    }

    private func installationAccessToken() async throws -> (token: String, installation: Int) {
        let scope = GitHubCredentialCache.Scope(apiURL: host.apiURL, app: auth.app, organization: organization, repository: repository)
        let installationId = try await credentials.installationID(for: scope) {
            try await lookUpInstallationID()
        }
        let installation = GitHubCredentialCache.Installation(apiURL: host.apiURL, app: auth.app, id: installationId)
        do {
            let token = try await credentials.accessToken(for: installation) {
                try await mintAccessToken(installationId: installationId)
            }
            return (token, installationId)
        } catch {
            if case GitHubServiceError.httpError(status: 404, _, _) = error {
                await credentials.dropInstallation(installation)
            }
            throw error
        }
    }

    private func lookUpInstallationID() async throws -> Int {
        let response: InstallationResponse = try await appRequest(path: installationPath(), method: "GET")
        return response.id
    }

    private func mintAccessToken(installationId: Int) async throws -> GitHubCredentialCache.AccessToken {
        let response: AccessTokenResponse = try await appRequest(path: "/app/installations/\(installationId)/access_tokens", method: "POST")
        let expiresAt = response.expiresAt.flatMap { try? Date($0, strategy: .iso8601) }
        return GitHubCredentialCache.AccessToken(value: response.token, expiresAt: expiresAt)
    }

    // A 401 on a request signed with the App token can mean the key was deleted on GitHub, so the key is loaded again once.
    private func appRequest<T: Decodable>(path: String, method: String) async throws -> T {
        let generation = auth.keyGeneration
        do {
            return try await request(path: path, method: method, token: auth.token(now: Date()), key: key(.app, nil))
        } catch GitHubServiceError.httpError(status: 401, let url, let body) {
            let reload = await auth.reloadKey(rejectedGeneration: generation)
            if let line = reload?.logLine {
                log?(line.level, line.message)
            }
            guard reload?.outcome == .replaced else {
                throw GitHubServiceError.httpError(status: 401, url: url, body: body)
            }
            return try await request(path: path, method: method, token: auth.token(now: Date()), key: key(.app, nil))
        }
    }

    private func runnerGroupID(named name: String?, token: String, installation: Int) async throws -> Int {
        if repository != nil {
            return Self.repositoryRunnerGroupID
        }
        var page = 1
        var listed: [String] = []
        while true {
            let response: RunnerGroupsResponse = try await request(
                path: "/orgs/\(organization)/actions/runner-groups?per_page=100&page=\(page)",
                method: "GET",
                token: token,
                key: key(.polling, installation)
            )
            let match = response.runnerGroups.first { group in
                if let name {
                    return group.name.caseInsensitiveCompare(name) == .orderedSame
                }
                return group.default
            }
            if let match {
                return match.id
            }
            listed += response.runnerGroups.map(\.name)
            if response.runnerGroups.isEmpty || listed.count >= response.totalCount {
                throw GitHubRunnerGroupError.notFound(name: name, organization: organization, listed: listed)
            }
            page += 1
        }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private func request<T: Decodable>(path: String, method: String, token: String, body: Data? = nil, key: HoldKey) async throws -> T {
        let (data, url) = try await send(path: path, method: method, token: token, body: body, key: key)
        guard let value = try? Self.decoder().decode(T.self, from: data) else {
            throw GitHubServiceError.invalidResponse(url: url.absoluteString)
        }
        return value
    }

    @discardableResult
    private func send(path: String, method: String, token: String, body: Data? = nil, key: HoldKey) async throws -> (Data, URL) {
        let exchange = try await exchange(path: path, method: method, token: token, body: body, key: key)
        if let hold = exchange.hold {
            throw GitHubServiceError.held(hold)
        }
        let response = exchange.response
        guard (200...299).contains(response.status) else {
            let body = String(decoding: response.body.prefix(Self.maxErrorBodyBytes), as: UTF8.self)
            throw GitHubServiceError.httpError(status: response.status, url: exchange.url.absoluteString, body: body)
        }
        return (response.body, exchange.url)
    }

    // `hold` is the hold this answer placed: a rate limit, or a missing permission on a runner call, which
    // GitHubHolds.record does not place by itself.
    private func exchange(path: String, method: String, token: String, body: Data?, key: HoldKey) async throws -> (url: URL, response: GitHubResponse, hold: Hold?) {
        let url = try host.endpoint(path)
        if let holds, let hold = await holds.hold(for: key) {
            throw GitHubServiceError.held(hold)
        }
        let response: GitHubResponse
        do {
            response = try await transport.send(GitHubRequest(method: method, url: url, token: token, body: body))
        } catch let error as URLError where error.code != .cancelled {
            throw GitHubServiceError.requestFailed(url: url.absoluteString, reason: error.localizedDescription)
        }
        if response.status == 401 {
            await credentials.dropToken(token)
        }
        guard let holds else {
            return (url, response, nil)
        }
        let responseClass = GitHubResponseClassifier.classify(response, clock: holds.clock, earlierRateLimitHolds: await holds.earlierRateLimitHolds(for: key))
        await holds.record(response, as: responseClass, for: key)
        switch responseClass {
        case .hold(let hold):
            return (url, response, hold)
        case .missingPermission(let message) where key.counter == .registration:
            let hold = Hold(
                until: holds.clock.instant() + GitHubResponseClassifier.permissionRetry,
                untilDate: holds.clock.date().addingTimeInterval(GitHubResponseClassifier.permissionRetry.seconds),
                reason: .missingPermission(message)
            )
            await holds.place(hold, for: key)
            return (url, response, hold)
        default:
            return (url, response, nil)
        }
    }

    private func key(_ counter: GitHubCounter, _ installation: Int?) -> HoldKey {
        HoldKey(apiURL: host.apiURL, app: auth.app, installation: installation, counter: counter)
    }

    private func runnerLookupPath(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return "\(runnersPath())?name=\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)"
    }

    private func installationPath() -> String {
        if let repository {
            return "/repos/\(organization)/\(repository)/installation"
        }
        return "/orgs/\(organization)/installation"
    }

    private func registrationTokenPath() -> String {
        if let repository {
            return "/repos/\(organization)/\(repository)/actions/runners/registration-token"
        }
        return "/orgs/\(organization)/actions/runners/registration-token"
    }

    private func runnersPath() -> String {
        if let repository {
            return "/repos/\(organization)/\(repository)/actions/runners"
        }
        return "/orgs/\(organization)/actions/runners"
    }

}

enum GitHubRunnerGroupError: LocalizedError, CustomStringConvertible {
    case notFound(name: String?, organization: String, listed: [String])

    static let listedLimit = 20

    var description: String {
        switch self {
        case let .notFound(name?, organization, listed):
            return "no runner group named '\(name)' in organization \(organization); \(Self.listing(listed))"
        case let .notFound(nil, organization, listed):
            return "no default runner group in organization \(organization); \(Self.listing(listed))"
        }
    }

    var errorDescription: String? {
        description
    }

    static func listing(_ names: [String]) -> String {
        guard !names.isEmpty else {
            return "GitHub lists no runner groups"
        }
        let shown = names.prefix(listedLimit).map(DoctorJobs.printable).joined(separator: ", ")
        let more = names.count > listedLimit ? " and \(names.count - listedLimit) more" : ""
        return "GitHub lists: \(shown)\(more)"
    }
}
