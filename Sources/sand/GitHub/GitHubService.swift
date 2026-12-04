import Foundation

protocol URLSessionProtocol: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: URLSessionProtocol {}

enum GitHubServiceError: Error {
    case invalidResponse
    case invalidURL(String)
    case httpError(status: Int, url: String, body: String)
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
        let encodedJitConfig: String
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

    init(
        auth: GitHubAuthenticating,
        session: URLSessionProtocol,
        organization: String,
        repository: String?,
        host: GitHubHost,
        credentials: GitHubCredentialCache = GitHubCredentialCache()
    ) {
        self.auth = auth
        self.session = session
        self.organization = organization
        self.repository = repository
        self.host = host
        self.credentials = credentials
    }

    func runnerRegistrationToken() async throws -> String {
        let accessToken = try await installationAccessToken()
        let tokenResponse: RunnerTokenResponse = try await request(path: registrationTokenPath(), method: "POST", token: accessToken)
        return tokenResponse.token
    }

    func jitRunnerConfig(name: String, labels: [String], runnerGroup: String?) async throws -> String {
        let accessToken = try await installationAccessToken()
        let runnerGroupId = try await runnerGroupID(named: runnerGroup, token: accessToken)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(JITConfigRequest(name: name, runnerGroupId: runnerGroupId, labels: labels))
        let response: JITConfigResponse = try await request(path: "\(runnersPath())/generate-jitconfig", method: "POST", token: accessToken, body: body)
        return response.encodedJitConfig
    }

    func deleteRunner(named name: String) async throws -> Bool {
        let accessToken = try await installationAccessToken()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        let response: RunnersResponse = try await request(path: "\(runnersPath())?name=\(encodedName)", method: "GET", token: accessToken)
        guard let runner = response.runners.first(where: { $0.name == name }) else {
            return false
        }
        _ = try await send(path: "\(runnersPath())/\(runner.id)", method: "DELETE", token: accessToken)
        return true
    }


    private func installationAccessToken() async throws -> String {
        let scope = GitHubCredentialCache.Scope(apiURL: host.apiURL, appId: auth.appId, organization: organization, repository: repository)
        let installationId = try await credentials.installationID(for: scope) {
            try await lookUpInstallationID()
        }
        let installation = GitHubCredentialCache.Installation(apiURL: host.apiURL, appId: auth.appId, id: installationId)
        do {
            return try await credentials.accessToken(for: installation) {
                try await mintAccessToken(installationId: installationId)
            }
        } catch {
            if case GitHubServiceError.httpError(status: 404, _, _) = error {
                await credentials.dropInstallation(installation)
            }
            throw error
        }
    }

    private func lookUpInstallationID() async throws -> Int {
        let token = try auth.token(now: Date())
        let response: InstallationResponse = try await request(path: installationPath(), method: "GET", token: token)
        return response.id
    }

    private func mintAccessToken(installationId: Int) async throws -> GitHubCredentialCache.AccessToken {
        let token = try auth.token(now: Date())
        let response: AccessTokenResponse = try await request(path: "/app/installations/\(installationId)/access_tokens", method: "POST", token: token)
        let expiresAt = response.expiresAt.flatMap { try? Date($0, strategy: .iso8601) }
        return GitHubCredentialCache.AccessToken(value: response.token, expiresAt: expiresAt)
    }

    private func runnerGroupID(named name: String?, token: String) async throws -> Int {
        if repository != nil {
            return Self.repositoryRunnerGroupID
        }
        var page = 1
        var seen = 0
        while true {
            let response: RunnerGroupsResponse = try await request(
                path: "/orgs/\(organization)/actions/runner-groups?per_page=100&page=\(page)",
                method: "GET",
                token: token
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
            seen += response.runnerGroups.count
            if response.runnerGroups.isEmpty || seen >= response.totalCount {
                throw GitHubRunnerGroupError.notFound(name: name, organization: organization)
            }
            page += 1
        }
    }

    private func request<T: Decodable>(path: String, method: String, token: String, body: Data? = nil) async throws -> T {
        let data = try await send(path: path, method: method, token: token, body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    private func send(path: String, method: String, token: String, body: Data? = nil) async throws -> Data {
        let url = try host.endpoint(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("sand", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubServiceError.invalidResponse
        }
        if !(200...299).contains(httpResponse.statusCode) {
            if httpResponse.statusCode == 401 {
                await credentials.dropToken(token)
            }
            let body = String(decoding: data.prefix(Self.maxErrorBodyBytes), as: UTF8.self)
            throw GitHubServiceError.httpError(status: httpResponse.statusCode, url: url.absoluteString, body: body)
        }
        return data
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

enum GitHubRunnerGroupError: Error, CustomStringConvertible {
    case notFound(name: String?, organization: String)

    var description: String {
        switch self {
        case let .notFound(name?, organization):
            return "no runner group named '\(name)' in organization \(organization)"
        case let .notFound(nil, organization):
            return "no default runner group in organization \(organization)"
        }
    }
}
