import Foundation
import Testing
@testable import sand

struct RuntimeErrorMessageTests {
    private struct FailingSession: URLSessionProtocol {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            throw URLError(.cannotConnectToHost)
        }
    }

    @Test func gitHubConnectionFailureNamesTheURLOnOneLine() async {
        let service = GitHubService(auth: MockAuth(), session: FailingSession(), organization: "org", repository: nil, host: .dotCom)
        let error = await #expect(throws: GitHubServiceError.self) { try await service.runnerRegistrationToken() }
        let message = error.map { Sand.fullMessage(for: $0) } ?? ""
        #expect(message.hasPrefix("Error: GitHub API request to https://api.github.com/orgs/org/installation failed: "))
        #expect(!message.contains("\n"))
        #expect(!message.contains("Domain="))
    }

    @Test func invalidGitHubKeyNamesTheFile() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pem").path
        try "not a pem\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let auth = try GitHubAuth(appId: 1, privateKeyPath: path)
        #expect(throws: GitHubAuthError.invalidPrivateKeyFile(path: path, reason: "no PEM BEGIN line found")) { try auth.token() }
    }
}
