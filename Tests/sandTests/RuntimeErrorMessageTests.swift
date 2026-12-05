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

    @Test func onDemandErrorsPrintOneReadableLineAndExitOne() {
        let midnight = Date(timeIntervalSince1970: 0)
        let rateLimited = Hold(until: .now, untilDate: midnight, reason: .rateLimited)
        let refused = Hold(until: .now, untilDate: midnight, reason: .missingPermission("Resource not\naccessible \u{1B}[31m"))
        let state = "/s/on-demand.json"
        let cases: [(Error, String)] = [
            (DestroyError.runLocked(pid: 42), "Error: sand run (pid 42) is using these runners; stop it first"),
            (DestroyError.runLocked(pid: nil), "Error: sand run (another process) is using these runners; stop it first"),
            (DestroyError.stateUnreadable("cannot read \(state): permission denied"), "Error: cannot read \(state): permission denied; recorded on-demand runners were left alone"),
            (DestroyError.recordsLeft(["mac-od1", "mac-od2"]), "Error: these on-demand runners are still recorded: mac-od1, mac-od2; run sand destroy again once their jobs end"),
            (RunStateError.locked(holder: "pid 42"), "Error: another sand run (pid 42) runs on-demand runners on this Mac; one of them per Mac keeps one count of macOS slots"),
            (RunStateError.unusable("cannot read \(state): is a directory"), "Error: sand run cannot tell which on-demand VMs and runners are its own: cannot read \(state): is a directory"),
            (OnDemandStateError.locked(path: "/s/on-demand.lock", pid: nil), "Error: /s/on-demand.lock is locked by another process"),
            (OnDemandStateError.lockFailed(path: "/s/on-demand.lock", reason: "permission denied"), "Error: cannot lock /s/on-demand.lock: permission denied"),
            (OnDemandStateError.unreadable(path: state, reason: "is a directory"), "Error: cannot read \(state): is a directory"),
            (OnDemandStateError.unknownVersion(path: state, version: 2), "Error: \(state) has version 2; this sand reads version 1"),
            (OnDemandStateError.writeFailed(path: state, reason: "no space left on device"), "Error: cannot write \(state): no space left on device"),
            (GitHubServiceError.held(rateLimited), "Error: GitHub's rate limit holds these requests until 00:00Z"),
            (GitHubServiceError.heldBeforeSending(refused), "Error: GitHub refused a request for a missing permission (Resource not accessible \\x1b[31m); sand tries again at 00:00Z"),
            (GitHubServiceError.missingRunnerID, "Error: GitHub's answer to generate-jitconfig has no runner id"),
            (GitHubServiceError.httpError(status: 403, url: "https://api.github.com/x", body: #"{"message":"no\u001b[2J"}"#), "Error: GitHub API returned 403 for https://api.github.com/x: no\\x1b[2J"),
            (GitHubRunnerGroupError.notFound(name: "macos", organization: "acme", listed: ["Default", "mac fleet"]), "Error: no runner group named 'macos' in organization acme; GitHub lists: Default, mac fleet"),
            (GitHubRunnerGroupError.notFound(name: nil, organization: "acme", listed: []), "Error: no default runner group in organization acme; GitHub lists no runner groups"),
            (OnDemandRunnerError.ipNotReady, "Error: the VM got no IP address"),
            (OnDemandRunnerError.sshNotReady, "Error: SSH to the VM did not become ready"),
            (ListTimeout(limit: .seconds(30)), "Error: tart list did not answer within 30s"),
            (GitHubHostError.unsupportedScheme("ftp://example.com"), "Error: serverUrl \(GitHubHostError.unsupportedScheme("ftp://example.com").description)"),
            (TimeoutError(seconds: 30), "Error: timed out after 30.0s"),
            (SSHClientError.askpassHelperUnavailable, "Error: could not find the path of the sand executable to use as the ssh askpass helper"),
        ]
        for (error, message) in cases {
            #expect(Sand.fullMessage(for: error) == message)
            #expect(error.localizedDescription == String(message.dropFirst("Error: ".count)))
            #expect(Sand.exitCode(for: error) == .failure)
        }
    }

    @Test func aStateFileSandCannotUseNamesTheReasonInWords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("sand")
        try FileManager.default.createDirectory(at: OnDemandStateStore.fileURL(directory: directory), withIntermediateDirectories: true)
        let path = OnDemandStateStore.fileURL(directory: directory).path
        #expect(throws: OnDemandStateError.unreadable(path: path, reason: "is a directory")) {
            try OnDemandStateStore.readWithoutLock(directory: directory)
        }

        let blocked = root.appendingPathComponent("file")
        try Data().write(to: blocked)
        let lock = OnDemandStateStore.lockURL(directory: blocked.appendingPathComponent("sand")).path
        let error = #expect(throws: OnDemandStateError.self) { try OnDemandStateStore.open(directory: blocked.appendingPathComponent("sand")) }
        #expect(error?.localizedDescription.hasPrefix("cannot lock \(lock): ") == true)
        #expect(error?.localizedDescription.contains("Domain=") == false)
        #expect(error?.localizedDescription.contains("\n") == false)
    }

    @Test func aStateFileWriteThatCannotMakeItsFolderNamesTheReasonInWords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("state-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("sand")
        let store = try OnDemandStateStore.open(directory: directory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)

        #expect(throws: OnDemandStateError.writeFailed(path: OnDemandStateStore.fileURL(directory: directory).path, reason: "permission denied")) {
            try store.write(OnDemandState(pid: getpid()))
        }
    }

    @Test func invalidGitHubKeyNamesTheFile() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pem").path
        try "not a pem\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let auth = try GitHubAuth(app: .appId(1), privateKeyPath: path)
        #expect(throws: GitHubAuthError.invalidPrivateKeyFile(path: path, reason: "no PEM BEGIN line found")) { try auth.token() }
    }
}
