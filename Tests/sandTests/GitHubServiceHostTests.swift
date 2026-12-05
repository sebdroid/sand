import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubServiceHostTests {
    struct HostCase: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let serverUrl: String?
        let mockPathPrefix: String
        let registrationURLs: [String]
        let deleteURLs: [String]
    }

    static let hostCases: [HostCase] = [
        .init(
            testDescription: "github.com when serverUrl is omitted",
            serverUrl: nil,
            mockPathPrefix: "",
            registrationURLs: [
                "https://api.github.com/orgs/org/installation",
                "https://api.github.com/app/installations/1/access_tokens",
                "https://api.github.com/orgs/org/actions/runners/registration-token"
            ],
            deleteURLs: [
                "https://api.github.com/orgs/org/installation",
                "https://api.github.com/app/installations/1/access_tokens",
                "https://api.github.com/orgs/org/actions/runners?name=runner%201%2Bx",
                "https://api.github.com/orgs/org/actions/runners/7"
            ]
        ),
        .init(
            testDescription: "GitHub Enterprise Server",
            serverUrl: "https://ghes.example.com",
            mockPathPrefix: "/api/v3",
            registrationURLs: [
                "https://ghes.example.com/api/v3/orgs/org/installation",
                "https://ghes.example.com/api/v3/app/installations/1/access_tokens",
                "https://ghes.example.com/api/v3/orgs/org/actions/runners/registration-token"
            ],
            deleteURLs: [
                "https://ghes.example.com/api/v3/orgs/org/installation",
                "https://ghes.example.com/api/v3/app/installations/1/access_tokens",
                "https://ghes.example.com/api/v3/orgs/org/actions/runners?name=runner%201%2Bx",
                "https://ghes.example.com/api/v3/orgs/org/actions/runners/7"
            ]
        ),
        .init(
            testDescription: "GHE.com",
            serverUrl: "https://octocorp.ghe.com",
            mockPathPrefix: "",
            registrationURLs: [
                "https://api.octocorp.ghe.com/orgs/org/installation",
                "https://api.octocorp.ghe.com/app/installations/1/access_tokens",
                "https://api.octocorp.ghe.com/orgs/org/actions/runners/registration-token"
            ],
            deleteURLs: [
                "https://api.octocorp.ghe.com/orgs/org/installation",
                "https://api.octocorp.ghe.com/app/installations/1/access_tokens",
                "https://api.octocorp.ghe.com/orgs/org/actions/runners?name=runner%201%2Bx",
                "https://api.octocorp.ghe.com/orgs/org/actions/runners/7"
            ]
        )
    ]

    private func service(serverUrl: String?, session: MockSession) throws -> GitHubService {
        GitHubService(
            auth: MockAuth(),
            session: session,
            organization: "org",
            repository: nil,
            host: try GitHubHost(serverUrl: serverUrl)
        )
    }

    private func respondToTokenExchange(_ session: MockSession, prefix: String) {
        session.responses["\(prefix)/orgs/org/installation"] = (Data("{\"id\":1}".utf8), 200)
        session.responses["\(prefix)/app/installations/1/access_tokens"] = (Data("{\"token\":\"access\"}".utf8), 200)
    }

    @Test(arguments: hostCases)
    func registrationTokenRequestsUseTheHost(_ testCase: HostCase) async throws {
        let session = MockSession()
        respondToTokenExchange(session, prefix: testCase.mockPathPrefix)
        session.responses["\(testCase.mockPathPrefix)/orgs/org/actions/runners/registration-token"] = (Data("{\"token\":\"runner\"}".utf8), 200)
        let token = try await service(serverUrl: testCase.serverUrl, session: session).runnerRegistrationToken()
        #expect(token == "runner")
        #expect(session.requests.map { $0.url?.absoluteString ?? "" } == testCase.registrationURLs)
    }

    @Test(arguments: hostCases)
    func deleteRunnerRequestsUseTheHost(_ testCase: HostCase) async throws {
        let session = MockSession()
        respondToTokenExchange(session, prefix: testCase.mockPathPrefix)
        session.responses["\(testCase.mockPathPrefix)/orgs/org/actions/runners"] = (Data("{\"total_count\":1,\"runners\":[{\"id\":7,\"name\":\"runner 1+x\"}]}".utf8), 200)
        session.responses["\(testCase.mockPathPrefix)/orgs/org/actions/runners/7"] = (Data(), 204)
        let deleted = try await service(serverUrl: testCase.serverUrl, session: session).deleteRunner(named: "runner 1+x")
        #expect(deleted)
        #expect(session.requests.map { $0.url?.absoluteString ?? "" } == testCase.deleteURLs)
        #expect(session.requests.map { $0.httpMethod ?? "" } == ["GET", "POST", "GET", "DELETE"])
    }

    @Test func httpErrorCarriesTheRequestURLAndACappedBody() async throws {
        let session = MockSession()
        session.responses["/orgs/org/installation"] = (Data(String(repeating: "x", count: 5000).utf8), 404)
        let service = try service(serverUrl: nil, session: session)
        do {
            _ = try await service.runnerRegistrationToken()
            Issue.record("expected an HTTP error")
        } catch let GitHubServiceError.httpError(status, url, body) {
            #expect(status == 404)
            #expect(url == "https://api.github.com/orgs/org/installation")
            #expect(body == String(repeating: "x", count: GitHubService.maxErrorBodyBytes))
        }
    }
}
