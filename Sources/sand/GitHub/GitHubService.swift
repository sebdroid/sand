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
    var log: (@Sendable (LogLevel, String) -> Void)? = nil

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
        _ = try await send(path: "\(runnersPath())/\(runner.id)", method: "DELETE", token: accessToken)
        return true
    }


    private func installationID() async throws -> Int {
        let response: InstallationResponse = try await appRequest(path: installationPath(), method: "GET")
        return response.id
    }

    private func installationAccessToken(installationId: Int) async throws -> String {
        let response: AccessTokenResponse = try await appRequest(path: "/app/installations/\(installationId)/access_tokens", method: "POST")
        return response.token
    }

    // A 401 on a request signed with the App token can mean the key was deleted on GitHub, so the key is loaded again once.
    private func appRequest<T: Decodable>(path: String, method: String) async throws -> T {
        let generation = auth.keyGeneration
        do {
            return try await request(path: path, method: method, token: auth.token(now: Date()))
        } catch GitHubServiceError.httpError(status: 401, let url, let body) {
            let reload = await auth.reloadKey(rejectedGeneration: generation)
            if let line = reload?.logLine {
                log?(line.level, line.message)
            }
            guard reload?.outcome == .replaced else {
                throw GitHubServiceError.httpError(status: 401, url: url, body: body)
            }
            return try await request(path: path, method: method, token: auth.token(now: Date()))
        }
    }

    private func request<T: Decodable>(path: String, method: String, token: String) async throws -> T {
        let data = try await send(path: path, method: method, token: token)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    private func send(path: String, method: String, token: String) async throws -> Data {
        let url = try host.endpoint(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("sand", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubServiceError.invalidResponse
        }
        if !(200...299).contains(httpResponse.statusCode) {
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
