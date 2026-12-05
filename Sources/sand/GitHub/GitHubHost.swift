import Foundation

enum GitHubHostError: LocalizedError, Equatable, CustomStringConvertible {
    case empty
    case invalidURL(String)
    case missingScheme(String)
    case unsupportedScheme(String)
    case credentials
    case missingHost
    case invalidHost(String)
    case queryOrFragment
    case apiPath
    case path(String)
    case port(Int)
    case apiHost(host: String, webHost: String)

    var description: String {
        switch self {
        case .empty:
            return "must not be empty when set; remove it to use github.com."
        case let .invalidURL(value):
            return "is not a valid URL: '\(value)'."
        case let .missingScheme(value):
            if value.prefix(while: { $0 != "/" }).contains(":") {
                return "must start with https:// (got '\(value)')."
            }
            return "must start with https:// (got '\(value)'); for example https://\(value)."
        case let .unsupportedScheme(scheme):
            return "must use https or http (got '\(scheme)')."
        case .credentials:
            return "must not contain a user name or password."
        case .missingHost:
            return "must include a host name."
        case let .invalidHost(host):
            return "must have a host made of letters, digits, '.' and '-' (got '\(host)')."
        case .queryOrFragment:
            return "must not contain a query or fragment."
        case .apiPath:
            return "is the web URL of the instance, not the API URL; remove /api/v3, sand adds it itself."
        case let .path(path):
            return "must be the root of the instance without a path (got '\(path)'); set the organization and repository in provisioner.config.organization and provisioner.config.repository."
        case let .port(port):
            return "must use the default port (got \(port)); the Actions runner drops the port when it registers."
        case let .apiHost(host, webHost):
            return "points at the API host '\(host)'; use the web URL https://\(webHost) instead."
        }
    }

    var errorDescription: String? {
        "serverUrl \(description)"
    }
}

struct GitHubHost: Sendable, Equatable {
    static let dotCom = GitHubHost(webURL: "https://github.com", apiURL: "https://api.github.com")

    let webURL: String
    let apiURL: String

    private init(webURL: String, apiURL: String) {
        self.webURL = webURL
        self.apiURL = apiURL
    }

    init(serverUrl: String?) throws(GitHubHostError) {
        guard let serverUrl else {
            self = .dotCom
            return
        }
        let value = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw .empty
        }
        guard value.contains("://") else {
            throw .missingScheme(value)
        }
        guard let components = URLComponents(string: value) else {
            throw .invalidURL(value)
        }
        let scheme = components.scheme?.lowercased() ?? ""
        let defaultPort: Int
        switch scheme {
        case "https":
            defaultPort = 443
        case "http":
            defaultPort = 80
        default:
            throw .unsupportedScheme(scheme)
        }
        if components.user != nil || components.password != nil {
            throw .credentials
        }
        var host = components.host?.lowercased() ?? ""
        guard !host.isEmpty else {
            throw .missingHost
        }
        guard host.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" }) else {
            throw .invalidHost(host)
        }
        if components.percentEncodedQuery != nil || components.percentEncodedFragment != nil {
            throw .queryOrFragment
        }
        let path = components.percentEncodedPath
        if path == "/api/v3" || path == "/api/v3/" {
            throw .apiPath
        }
        guard path.isEmpty || path == "/" else {
            throw .path(path)
        }
        if let port = components.port, port != defaultPort {
            throw .port(port)
        }
        if host == "www.github.com" {
            host = "github.com"
        }
        if host == "api.github.com" || (host.hasPrefix("api.") && host.hasSuffix(".ghe.com")) {
            throw .apiHost(host: host, webHost: String(host.dropFirst("api.".count)))
        }
        self.init(webURL: "\(scheme)://\(host)", apiURL: Self.apiURL(scheme: scheme, host: host))
    }

    // Hosts must be classified exactly as actions/runner does (UrlUtil.IsHostedServer),
    // because config.sh derives its own API URL from --url inside the VM.
    static func apiURL(scheme: String, host: String) -> String {
        let isHosted = host == "github.com"
            || host == "www.github.com"
            || host == "github.localhost"
            || host.hasSuffix(".ghe.com")
            || host.hasSuffix(".ghe.localhost")
        return isHosted ? "\(scheme)://api.\(host)" : "\(scheme)://\(host)/api/v3"
    }

    func endpoint(_ pathAndQuery: String) throws -> URL {
        guard let url = URL(string: apiURL + pathAndQuery) else {
            throw GitHubServiceError.invalidURL(apiURL + pathAndQuery)
        }
        return url
    }

    func scopeURL(organization: String, repository: String?) -> String {
        if let repository {
            return "\(webURL)/\(organization)/\(repository)"
        }
        return "\(webURL)/\(organization)"
    }
}

extension GitHubHost: CustomStringConvertible {
    var description: String {
        "\(webURL) (API \(apiURL))"
    }
}
