import Foundation
import Testing
@testable import sand

final class MockAuth: GitHubAuthenticating, @unchecked Sendable {
    let app = GitHubApp.appId(1)

    func token(now: Date) throws -> String {
        return "jwt"
    }
}

final class MockSession: URLSessionProtocol, @unchecked Sendable {
    var responses: [String: (Data, Int)] = [:]
    var requests: [URLRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        guard let response = responses[path] else {
            throw NSError(domain: "missing", code: 1)
        }
        let url = request.url ?? URL(string: "https://api.github.com")!
        let http = HTTPURLResponse(url: url, statusCode: response.1, httpVersion: nil, headerFields: nil)!
        return (response.0, http)
    }
}

@Suite(.removesTemporaryFolders)
struct GitHubServiceTests {
    @Test func repoLevelPaths() async throws {
        let session = MockSession()
        session.responses["/repos/org/repo/installation"] = (Data("{\"id\":1}".utf8), 200)
        session.responses["/app/installations/1/access_tokens"] = (Data("{\"token\":\"access\"}".utf8), 200)
        session.responses["/repos/org/repo/actions/runners/registration-token"] = (Data("{\"token\":\"runner\"}".utf8), 200)
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: "repo", host: .dotCom)
        let token = try await service.runnerRegistrationToken()
        #expect(token == "runner")
        #expect(session.requests.map { $0.url?.path ?? "" } == [
            "/repos/org/repo/installation",
            "/app/installations/1/access_tokens",
            "/repos/org/repo/actions/runners/registration-token"
        ])
    }

    @Test func deleteRunnerLooksUpByNameThenDeletes() async throws {
        let session = MockSession()
        session.responses["/orgs/org/installation"] = (Data("{\"id\":1}".utf8), 200)
        session.responses["/app/installations/1/access_tokens"] = (Data("{\"token\":\"access\"}".utf8), 200)
        session.responses["/orgs/org/actions/runners"] = (Data("{\"total_count\":1,\"runners\":[{\"id\":7,\"name\":\"runner 1+x\"}]}".utf8), 200)
        session.responses["/orgs/org/actions/runners/7"] = (Data(), 204)
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom)
        let deleted = try await service.deleteRunner(named: "runner 1+x")
        #expect(deleted)
        #expect(session.requests[2].url?.query == "name=runner%201%2Bx")
        #expect(session.requests[3].httpMethod == "DELETE")
        #expect(session.requests[3].url?.path == "/orgs/org/actions/runners/7")
    }

    private func repositoryService(_ jitAnswer: String) -> (GitHubService, FakeGitHubSession) {
        let session = FakeGitHubSession()
        session.answer("GET", "/repos/org/repo/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 201, body: #"{"token":"access"}"#)
        session.answer("POST", "/repos/org/repo/actions/runners/generate-jitconfig", status: 201, body: jitAnswer)
        return (GitHubService(auth: MockAuth(), session: session, organization: "org", repository: "repo", host: .dotCom), session)
    }

    @Test func jitRunnerDecodesTheRunnerID() async throws {
        let (service, _) = repositoryService(#"{"runner":{"id":23,"name":"tool-0a1b2","busy":false},"encoded_jit_config":"ZW5j"}"#)

        let runner = try await service.jitRunner(name: "tool-0a1b2", labels: ["self-hosted"], runnerGroup: nil)

        #expect(runner == JITRunner(id: 23, name: "tool-0a1b2", encodedConfig: "ZW5j"))
    }

    @Test func todaysJITConfigWorksWithoutARunnerAndJITRunnerRefusesIt() async throws {
        let (service, session) = repositoryService(#"{"encoded_jit_config":"ZW5j"}"#)

        #expect(try await service.jitRunnerConfig(name: "tool-0a1b2", labels: ["self-hosted"], runnerGroup: nil) == "ZW5j")
        await #expect {
            try await service.jitRunner(name: "tool-0a1b2", labels: ["self-hosted"], runnerGroup: nil)
        } throws: { error in
            if case GitHubServiceError.missingRunnerID = error {
                return true
            }
            return false
        }
        #expect(session.requests.allSatisfy { $0.cachePolicy == .useProtocolCachePolicy })
    }

    @Test func todaysJITConfigIgnoresARunnerItCannotRead() async throws {
        let (service, _) = repositoryService(#"{"runner":{"id":"23"},"encoded_jit_config":"ZW5j"}"#)

        #expect(try await service.jitRunnerConfig(name: "tool-0a1b2", labels: ["self-hosted"], runnerGroup: nil) == "ZW5j")
        await #expect {
            try await service.jitRunner(name: "tool-0a1b2", labels: ["self-hosted"], runnerGroup: nil)
        } throws: { error in
            if case GitHubServiceError.missingRunnerID = error {
                return true
            }
            return false
        }
    }

    @Test func deleteRunnerSkipsMissingRunner() async throws {
        let session = MockSession()
        session.responses["/repos/org/repo/installation"] = (Data("{\"id\":1}".utf8), 200)
        session.responses["/app/installations/1/access_tokens"] = (Data("{\"token\":\"access\"}".utf8), 200)
        session.responses["/repos/org/repo/actions/runners"] = (Data("{\"total_count\":0,\"runners\":[]}".utf8), 200)
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: "repo", host: .dotCom)
        let deleted = try await service.deleteRunner(named: "runner-1-abcde")
        #expect(!deleted)
        #expect(session.requests.count == 3)
    }
}
