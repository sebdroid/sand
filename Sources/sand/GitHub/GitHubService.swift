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
            return "GitHub API returned \(status) for \(url): \(message.split(whereSeparator: \.isNewline).joined(separator: " "))"
        case let .requestFailed(url, reason):
            return "GitHub API request to \(url) failed: \(reason)"
        }
    }
}

struct GitHubService: Sendable {
    static let maxErrorBodyBytes = 1024

    struct InstallationResponse: Decodable {
        let id: Int
    }

    struct AccessTokenResponse: Decodable {
        let token: String
    }

    struct RunnerTokenResponse: Decodable {
        let token: String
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

    func runnerRegistrationToken() async throws -> String {
        let installationId = try await installationID()
        let accessToken = try await installationAccessToken(installationId: installationId)
        let tokenResponse: RunnerTokenResponse = try await request(path: registrationTokenPath(), method: "POST", token: accessToken)
        return tokenResponse.token
    }

    func deleteRunner(named name: String) async throws -> Bool {
        let installationId = try await installationID()
        let accessToken = try await installationAccessToken(installationId: installationId)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        let response: RunnersResponse = try await request(path: "\(runnersPath())?name=\(encodedName)", method: "GET", token: accessToken)
        guard let runner = response.runners.first(where: { $0.name == name }) else {
            return false
        }
        try await send(path: "\(runnersPath())/\(runner.id)", method: "DELETE", token: accessToken)
        return true
    }


    private func installationID() async throws -> Int {
        let token = try auth.token(now: Date())
        let response: InstallationResponse = try await request(path: installationPath(), method: "GET", token: token)
        return response.id
    }

    private func installationAccessToken(installationId: Int) async throws -> String {
        let token = try auth.token(now: Date())
        let response: AccessTokenResponse = try await request(path: "/app/installations/\(installationId)/access_tokens", method: "POST", token: token)
        return response.token
    }

    private func request<T: Decodable>(path: String, method: String, token: String) async throws -> T {
        let (data, url) = try await send(path: path, method: method, token: token)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let value = try? decoder.decode(T.self, from: data) else {
            throw GitHubServiceError.invalidResponse(url: url.absoluteString)
        }
        return value
    }

    @discardableResult
    private func send(path: String, method: String, token: String) async throws -> (Data, URL) {
        let url = try host.endpoint(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("sand", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            throw GitHubServiceError.requestFailed(url: url.absoluteString, reason: error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubServiceError.invalidResponse(url: url.absoluteString)
        }
        if !(200...299).contains(httpResponse.statusCode) {
            let body = String(decoding: data.prefix(Self.maxErrorBodyBytes), as: UTF8.self)
            throw GitHubServiceError.httpError(status: httpResponse.statusCode, url: url.absoluteString, body: body)
        }
        return (data, url)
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
