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

@Suite struct GitHubJITConfigServiceTests {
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

        await #expect(throws: GitHubRunnerGroupError.self) {
            _ = try await service.jitRunnerConfig(name: "runner-1", labels: ["self-hosted"], runnerGroup: "linux fleet")
        }

        #expect(!api.urls.contains { $0.hasSuffix("/generate-jitconfig") })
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
