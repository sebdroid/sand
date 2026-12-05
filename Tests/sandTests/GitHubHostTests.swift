import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubHostTests {
    struct ValidCase: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let serverUrl: String
        let webURL: String
        let apiURL: String
    }

    struct InvalidCase: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let serverUrl: String
        let error: GitHubHostError
    }

    static let validCases: [ValidCase] = [
        .init(testDescription: "github.com uses the api. subdomain", serverUrl: "https://github.com", webURL: "https://github.com", apiURL: "https://api.github.com"),
        .init(testDescription: "trailing slash on github.com is ignored", serverUrl: "https://github.com/", webURL: "https://github.com", apiURL: "https://api.github.com"),
        .init(testDescription: "www.github.com is normalized to github.com", serverUrl: "https://www.github.com", webURL: "https://github.com", apiURL: "https://api.github.com"),
        .init(testDescription: "mixed case scheme and host are lowercased", serverUrl: "HTTPS://WWW.GitHub.COM/", webURL: "https://github.com", apiURL: "https://api.github.com"),
        .init(testDescription: "GHE.com subdomain uses the api. subdomain", serverUrl: "https://octocorp.ghe.com", webURL: "https://octocorp.ghe.com", apiURL: "https://api.octocorp.ghe.com"),
        .init(testDescription: "mixed case GHE.com subdomain is lowercased", serverUrl: "https://OctoCorp.GHE.com", webURL: "https://octocorp.ghe.com", apiURL: "https://api.octocorp.ghe.com"),
        .init(testDescription: "nested GHE.com subdomain is still hosted", serverUrl: "https://eu.octocorp.ghe.com", webURL: "https://eu.octocorp.ghe.com", apiURL: "https://api.eu.octocorp.ghe.com"),
        .init(testDescription: "github.localhost uses the api. subdomain", serverUrl: "http://github.localhost", webURL: "http://github.localhost", apiURL: "http://api.github.localhost"),
        .init(testDescription: "ghe.localhost subdomain uses the api. subdomain", serverUrl: "https://octocorp.ghe.localhost", webURL: "https://octocorp.ghe.localhost", apiURL: "https://api.octocorp.ghe.localhost"),
        .init(testDescription: "GHES over https uses /api/v3", serverUrl: "https://github.example.com", webURL: "https://github.example.com", apiURL: "https://github.example.com/api/v3"),
        .init(testDescription: "GHES over http keeps http", serverUrl: "http://ghes.internal", webURL: "http://ghes.internal", apiURL: "http://ghes.internal/api/v3"),
        .init(testDescription: "GHES mixed case host is lowercased", serverUrl: "https://GitHub.Example.COM/", webURL: "https://github.example.com", apiURL: "https://github.example.com/api/v3"),
        .init(testDescription: "GHES default https port is dropped", serverUrl: "https://github.example.com:443", webURL: "https://github.example.com", apiURL: "https://github.example.com/api/v3"),
        .init(testDescription: "GHES default http port is dropped", serverUrl: "http://ghes.internal:80/", webURL: "http://ghes.internal", apiURL: "http://ghes.internal/api/v3"),
        .init(testDescription: "GHES on an IP address", serverUrl: "https://10.0.0.5", webURL: "https://10.0.0.5", apiURL: "https://10.0.0.5/api/v3"),
        .init(testDescription: "GHES on a single-label host", serverUrl: "https://ghes", webURL: "https://ghes", apiURL: "https://ghes/api/v3"),
        .init(testDescription: "surrounding whitespace is trimmed", serverUrl: "  https://github.example.com/ \n", webURL: "https://github.example.com", apiURL: "https://github.example.com/api/v3"),
        .init(testDescription: "bare ghe.com without a subdomain is GHES", serverUrl: "https://ghe.com", webURL: "https://ghe.com", apiURL: "https://ghe.com/api/v3"),
        .init(testDescription: "bare ghe.localhost without a subdomain is GHES", serverUrl: "https://ghe.localhost", webURL: "https://ghe.localhost", apiURL: "https://ghe.localhost/api/v3"),
        .init(testDescription: "host merely ending in ghe.com is GHES", serverUrl: "https://notghe.com", webURL: "https://notghe.com", apiURL: "https://notghe.com/api/v3"),
        .init(testDescription: "subdomain of github.com is GHES", serverUrl: "https://enterprise.github.com", webURL: "https://enterprise.github.com", apiURL: "https://enterprise.github.com/api/v3"),
        .init(testDescription: "github.com under another domain is GHES", serverUrl: "https://github.com.example.net", webURL: "https://github.com.example.net", apiURL: "https://github.com.example.net/api/v3"),
        .init(testDescription: "subdomain of github.localhost is GHES", serverUrl: "http://ghes.github.localhost", webURL: "http://ghes.github.localhost", apiURL: "http://ghes.github.localhost/api/v3")
    ]

    static let invalidCases: [InvalidCase] = [
        .init(testDescription: "empty string", serverUrl: "", error: .empty),
        .init(testDescription: "whitespace only", serverUrl: "  ", error: .empty),
        .init(testDescription: "missing scheme", serverUrl: "ghes.example.com", error: .missingScheme("ghes.example.com")),
        .init(testDescription: "scheme without slashes", serverUrl: "https:ghes.example.com", error: .missingScheme("https:ghes.example.com")),
        .init(testDescription: "unsupported scheme", serverUrl: "ftp://ghes.example.com", error: .unsupportedScheme("ftp")),
        .init(testDescription: "unparseable port", serverUrl: "https://ghes.example.com:abc", error: .invalidURL("https://ghes.example.com:abc")),
        .init(testDescription: "user and password", serverUrl: "https://user:secret@ghes.example.com", error: .credentials),
        .init(testDescription: "empty user", serverUrl: "https://@ghes.example.com", error: .credentials),
        .init(testDescription: "missing host", serverUrl: "https://", error: .missingHost),
        .init(testDescription: "underscore in host", serverUrl: "https://ghes_1.example.com", error: .invalidHost("ghes_1.example.com")),
        .init(testDescription: "non-ASCII host", serverUrl: "https://ghé.example.com", error: .invalidHost("ghé.example.com")),
        .init(testDescription: "IPv6 literal", serverUrl: "https://[::1]", error: .invalidHost("[::1]")),
        .init(testDescription: "query", serverUrl: "https://ghes.example.com?x=1", error: .queryOrFragment),
        .init(testDescription: "empty query", serverUrl: "https://ghes.example.com?", error: .queryOrFragment),
        .init(testDescription: "fragment", serverUrl: "https://ghes.example.com/#top", error: .queryOrFragment),
        .init(testDescription: "API path", serverUrl: "https://ghes.example.com/api/v3", error: .apiPath),
        .init(testDescription: "API path with trailing slash", serverUrl: "https://ghes.example.com/api/v3/", error: .apiPath),
        .init(testDescription: "organization URL", serverUrl: "https://github.com/my-org", error: .path("/my-org")),
        .init(testDescription: "repository URL", serverUrl: "https://ghes.example.com/my-org/my-repo", error: .path("/my-org/my-repo")),
        .init(testDescription: "non-default port", serverUrl: "https://ghes.example.com:8443", error: .port(8443)),
        .init(testDescription: "http port on https", serverUrl: "https://ghes.example.com:80", error: .port(80)),
        .init(testDescription: "api.github.com", serverUrl: "https://api.github.com", error: .apiHost(host: "api.github.com", webHost: "github.com")),
        .init(testDescription: "api. subdomain of GHE.com", serverUrl: "https://api.octocorp.ghe.com", error: .apiHost(host: "api.octocorp.ghe.com", webHost: "octocorp.ghe.com"))
    ]

    @Test(arguments: validCases)
    func derivesWebAndAPIURLs(_ testCase: ValidCase) throws {
        let host = try GitHubHost(serverUrl: testCase.serverUrl)
        #expect(host.webURL == testCase.webURL)
        #expect(host.apiURL == testCase.apiURL)
    }

    @Test(arguments: invalidCases)
    func rejectsInvalidServerUrl(_ testCase: InvalidCase) {
        #expect(throws: testCase.error) {
            try GitHubHost(serverUrl: testCase.serverUrl)
        }
    }

    @Test func missingSchemeSuggestsAPrefixOnlyForABareHost() {
        #expect(GitHubHostError.missingScheme("ghes.example.com").description == "must start with https:// (got 'ghes.example.com'); for example https://ghes.example.com.")
        #expect(GitHubHostError.missingScheme("https:ghes.example.com").description == "must start with https:// (got 'https:ghes.example.com').")
        #expect(GitHubHostError.missingScheme("https:/ghes.example.com").description == "must start with https:// (got 'https:/ghes.example.com').")
    }

    @Test func omittedServerUrlIsGitHubDotCom() throws {
        #expect(try GitHubHost(serverUrl: nil) == .dotCom)
        #expect(GitHubHost.dotCom.webURL == "https://github.com")
        #expect(GitHubHost.dotCom.apiURL == "https://api.github.com")
    }

    @Test func explicitGitHubDotComMatchesDefault() throws {
        #expect(try GitHubHost(serverUrl: "https://github.com") == .dotCom)
    }

    @Test func endpointOnGitHubDotComAppendsPath() throws {
        let url = try GitHubHost.dotCom.endpoint("/orgs/org/installation")
        #expect(url.absoluteString == "https://api.github.com/orgs/org/installation")
    }

    @Test func endpointKeepsAPIPathAndQueryOnGHES() throws {
        let host = try GitHubHost(serverUrl: "https://github.example.com")
        let url = try host.endpoint("/orgs/org/actions/runners?name=runner%201%2Bx")
        #expect(url.absoluteString == "https://github.example.com/api/v3/orgs/org/actions/runners?name=runner%201%2Bx")
        #expect(url.query == "name=runner%201%2Bx")
    }

    @Test func descriptionNamesWebAndAPIURLs() {
        #expect(GitHubHost.dotCom.description == "https://github.com (API https://api.github.com)")
    }

    @Test func scopeURLOnGitHubDotCom() {
        #expect(GitHubHost.dotCom.scopeURL(organization: "org", repository: nil) == "https://github.com/org")
        #expect(GitHubHost.dotCom.scopeURL(organization: "org", repository: "repo") == "https://github.com/org/repo")
    }

    @Test func scopeURLUsesTheNormalizedWebURL() throws {
        let ghes = try GitHubHost(serverUrl: "HTTP://GHES.Internal:80/")
        #expect(ghes.scopeURL(organization: "org", repository: nil) == "http://ghes.internal/org")
        #expect(ghes.scopeURL(organization: "org", repository: "repo") == "http://ghes.internal/org/repo")
        let ghec = try GitHubHost(serverUrl: "https://octocorp.ghe.com/")
        #expect(ghec.scopeURL(organization: "org", repository: "repo") == "https://octocorp.ghe.com/org/repo")
    }
}
