import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct ServerUrlValidatorTests {
    struct IssueCase: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let serverUrl: String
        let severity: ConfigValidationIssue.Severity
        let message: String
    }

    static let issueCases: [IssueCase] = [
        .init(testDescription: "empty", serverUrl: " ", severity: .error, message: "serverUrl must not be empty when set; remove it to use github.com."),
        .init(testDescription: "unparseable", serverUrl: "https://ghes.example.com:abc", severity: .error, message: "serverUrl is not a valid URL: 'https://ghes.example.com:abc'."),
        .init(testDescription: "missing scheme", serverUrl: "ghes.example.com", severity: .error, message: "serverUrl must start with https:// (got 'ghes.example.com'); for example https://ghes.example.com."),
        .init(testDescription: "unsupported scheme", serverUrl: "ftp://ghes.example.com", severity: .error, message: "serverUrl must use https or http (got 'ftp')."),
        .init(testDescription: "credentials", serverUrl: "https://user:secret@ghes.example.com", severity: .error, message: "serverUrl must not contain a user name or password."),
        .init(testDescription: "missing host", serverUrl: "https://", severity: .error, message: "serverUrl must include a host name."),
        .init(testDescription: "invalid host", serverUrl: "https://ghes_1.example.com", severity: .error, message: "serverUrl must have a host made of letters, digits, '.' and '-' (got 'ghes_1.example.com')."),
        .init(testDescription: "query", serverUrl: "https://ghes.example.com?x=1", severity: .error, message: "serverUrl must not contain a query or fragment."),
        .init(testDescription: "API path", serverUrl: "https://ghes.example.com/api/v3", severity: .error, message: "serverUrl is the web URL of the instance, not the API URL; remove /api/v3, sand adds it itself."),
        .init(testDescription: "non-default port", serverUrl: "https://ghes.example.com:8443", severity: .error, message: "serverUrl must use the default port (got 8443); the Actions runner drops the port when it registers."),
        .init(testDescription: "path", serverUrl: "https://github.com/my-org", severity: .error, message: "serverUrl must be the root of the instance without a path (got '/my-org'); list the organization under organizations, or the repository under repositories."),
        .init(testDescription: "API host", serverUrl: "https://api.github.com", severity: .error, message: "serverUrl points at the API host 'api.github.com'; use the web URL https://github.com instead."),
        .init(testDescription: "http", serverUrl: "http://ghes.internal", severity: .warning, message: "serverUrl uses http; the GitHub App token and the runner configs are sent unencrypted.")
    ]

    private func issues(serverUrl: String?, keyPermissions: Int = 0o600) throws -> [ConfigValidationIssue] {
        let keyURL = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: keyPermissions], ofItemAtPath: keyURL.path)
        let yaml = ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest } }",
            key: "privateKeyPath: \(keyURL.path)",
            serverKeys: ["name: work"] + (serverUrl.map { ["serverUrl: \(ConfigYAML.quoted($0))"] } ?? [])
        )
        return ConfigValidator().validate(try ConfigYAML.load(yaml))
    }

    @Test(arguments: [nil, "https://github.com", "https://octocorp.ghe.com", "https://ghes.example.com/"])
    func validServerUrlHasNoIssues(_ serverUrl: String?) throws {
        #expect(try issues(serverUrl: serverUrl).isEmpty)
    }

    @Test(arguments: issueCases)
    func reportsServerUrlIssue(_ testCase: IssueCase) throws {
        #expect(try issues(serverUrl: testCase.serverUrl) == [
            ConfigValidationIssue(severity: testCase.severity, message: "github work: \(testCase.message)")
        ])
    }

    @Test func reportsHTTPServerUrlAndLooseKeyTogether() throws {
        let found = try issues(serverUrl: "http://ghes.internal", keyPermissions: 0o644)
        #expect(found.map(\.severity) == [.warning, .warning])
        #expect(found.first?.message.contains("github work: privateKeyPath is accessible by other users (mode 644)") == true)
        #expect(found.last?.message == "github work: serverUrl uses http; the GitHub App token and the runner configs are sent unencrypted.")
    }
}
