import Foundation
import Testing
@testable import sand

private struct FakeGitHubAPI: URLSessionProtocol {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let body: String
        switch request.url?.path ?? "" {
        case "/orgs/org/installation":
            body = #"{"id":1}"#
        case "/app/installations/1/access_tokens":
            body = #"{"token":"access"}"#
        case "/orgs/org/actions/runners/registration-token":
            body = #"{"token":"registration"}"#
        case "/orgs/org/actions/runners":
            body = #"{"runners":[]}"#
        default:
            throw URLError(.badURL)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ProvisionerRetryTests {
    @Test func provisionerCommandExitingWith255IsNotRunAgain() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onStart("run-job") { call in
            if call == 1 {
                return ProcessHandle(waitAsync: { throw sshFailure(exitCode: 255) }, terminate: {})
            }
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let runner = makeRunner(host: host, provisionerRun: "run-job")

        let error = await #expect(throws: ProcessRunnerError.self) {
            try await runner.run()
        }

        guard case let .failed(exitCode, _, _, _) = error else {
            Issue.record("expected a failed ssh call, got \(String(describing: error))")
            return
        }
        #expect(exitCode == 255)
        #expect(host.callCount("run-job") == 1)
    }

    @Test func preRunAndPostRunStillRetryAfter255() async throws {
        let host = FakeVMHost(vmName: "slot")
        for command in ["pre-step", "post-step"] {
            host.onExec(command) { call in
                if call == 1 {
                    throw sshFailure(exitCode: 255)
                }
                return succeeded()
            }
        }
        host.onStart("run-job") { _ in
            ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        let runner = makeRunner(host: host, provisionerRun: "run-job", preRun: "pre-step", postRun: "post-step")

        try await runner.run()

        #expect(host.callCount("pre-step") == 2)
        #expect(host.callCount("post-step") == 2)
        #expect(host.callCount("run-job") == 1)
    }

    @Test func runnerPlatformProbeStillRetriesAfter255() async throws {
        let host = FakeVMHost(vmName: "slot")
        host.onExec("uname -s") { call in
            if call == 1 {
                throw sshFailure(exitCode: 255)
            }
            return succeeded("Plan9\nmips\n")
        }
        let github = GitHubProvisionerConfig(
            appId: 1,
            organization: "org",
            repository: nil,
            privateKeyPath: "/dev/null",
            runnerName: "slot",
            extraLabels: nil
        )
        let runner = makeRunner(
            host: host,
            provisionerRun: "",
            provisioner: .init(type: .github, script: nil, github: github),
            github: GitHubService(auth: MockAuth(), session: FakeGitHubAPI(), organization: "org", repository: nil, host: .dotCom)
        )

        let error = await #expect(throws: Runner.RunnerError.self) {
            try await runner.run()
        }

        guard case let .unsupportedRunnerPlatform(output) = error else {
            Issue.record("expected the platform probe to fail on its output, got \(String(describing: error))")
            return
        }
        #expect(output.contains("Plan9"))
        #expect(host.callCount("uname -s") == 2)
    }
}
