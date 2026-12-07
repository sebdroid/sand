import Foundation

struct ToolCacheHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

// One HTTP exchange. A redirect comes back as it is and is never followed, so the fetcher decides where a token goes.
protocol ToolCacheHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> ToolCacheHTTPResponse
    // A 2xx body goes to the file; any other status comes back with its body in memory.
    func download(_ request: URLRequest, to file: URL) async throws -> ToolCacheHTTPResponse
}

struct SystemToolCacheHTTP: ToolCacheHTTP {
    // A download that sends nothing for a minute has stalled, and none may take more than half an hour.
    static let stallLimit: TimeInterval = 60
    static let totalLimit: TimeInterval = 1_800

    let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = Self.stallLimit
        configuration.timeoutIntervalForResource = Self.totalLimit
        session = URLSession(configuration: configuration, delegate: GitHubRedirectRefusal(), delegateQueue: nil)
    }

    func send(_ request: URLRequest) async throws -> ToolCacheHTTPResponse {
        let (data, response) = try await session.data(for: request)
        return try Self.response(response, body: data)
    }

    func download(_ request: URLRequest, to file: URL) async throws -> ToolCacheHTTPResponse {
        let (temporary, response) = try await session.download(for: request)
        let result = try Self.response(response, body: Data())
        guard (200..<300).contains(result.status) else {
            let body = (try? Data(contentsOf: temporary)) ?? Data()
            try? FileManager.default.removeItem(at: temporary)
            return ToolCacheHTTPResponse(status: result.status, headers: result.headers, body: body.prefix(64 * 1024))
        }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: temporary, to: file)
        return result
    }

    private static func response(_ response: URLResponse, body: Data) throws -> ToolCacheHTTPResponse {
        guard let http = response as? HTTPURLResponse else {
            throw ToolCacheFetchError(url: response.url, reason: "the answer was not HTTP")
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String {
                headers[name] = value
            }
        }
        return ToolCacheHTTPResponse(status: http.statusCode, headers: headers, body: body)
    }
}

struct ToolCacheFetchError: LocalizedError, Equatable {
    // A URL is named by its host and file name only: a redirect's query can carry a token.
    let place: String
    let reason: String
    var status: Int?
    var retryAfter: Date?

    init(url: URL?, reason: String, status: Int? = nil, retryAfter: Date? = nil) {
        place = url.map(ToolCacheFetcher.describe) ?? "a URL"
        self.reason = reason
        self.status = status
        self.retryAfter = retryAfter
    }

    var errorDescription: String? {
        "\(place): \(reason)"
    }
}

// Every request the builder sends goes through here: it refuses hosts outside GitHub's own, sends a token only to
// the API host it was meant for, follows a redirect itself and never with the token.
struct ToolCacheFetcher: Sendable {
    static let maxRedirects = 5

    let http: ToolCacheHTTP
    // The API roots of the GitHub hosts whose runners use the image, such as https://ghes.example/api/v3.
    let apiRoots: [String]
    // Told the X-OAuth-Scopes header of each answer api.github.com gives to a request with a token, which can only be
    // host.caches.dotComTokenPath's.
    var tokenScopes: (@Sendable (String) -> Void)?

    init(http: ToolCacheHTTP = SystemToolCacheHTTP(), apiRoots: [String] = [], tokenScopes: (@Sendable (String) -> Void)? = nil) {
        self.http = http
        self.apiRoots = apiRoots.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        self.tokenScopes = tokenScopes
    }

    static func describe(_ url: URL) -> String {
        let host = url.host ?? "?"
        let file = url.lastPathComponent
        return file.isEmpty || file == "/" ? host : "\(host) (\(file))"
    }

    // MARK: Hosts

    private var webHosts: [String] {
        apiRoots.compactMap { root in
            guard let host = URL(string: root)?.host?.lowercased() else {
                return nil
            }
            return host.hasPrefix("api.") ? String(host.dropFirst("api.".count)) : host
        }
    }

    func isAPI(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else {
            return false
        }
        if host == "api.github.com" {
            return true
        }
        let text = url.absoluteString
        return apiRoots.contains { text.hasPrefix($0 + "/") }
    }

    // Where a request may start.
    func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else {
            return false
        }
        let path = url.path
        switch host {
        case "raw.githubusercontent.com":
            return path.hasPrefix("/actions/") || path.hasPrefix("/ruby/")
        case "github.com":
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count >= 5, parts[2] == "releases", parts[3] == "download" else {
                return false
            }
            return parts[0] == "actions" || (parts[0] == "ruby" && parts[1] == "ruby-builder")
        default:
            return isAPI(url)
        }
    }

    // Where a redirect may lead: release assets, codeload, or the runner's own host and its codeload.
    func isAllowedRedirect(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else {
            return false
        }
        if ["release-assets.githubusercontent.com", "objects.githubusercontent.com", "codeload.github.com"].contains(host) {
            return true
        }
        if webHosts.contains(where: { host == $0 || host == "codeload.\($0)" }) {
            return true
        }
        return isAllowed(url)
    }

    // MARK: Requests

    static let apiAccept = "application/vnd.github+json"

    func data(_ url: URL, accept: String = ToolCacheFetcher.apiAccept, token: String? = nil) async throws -> ToolCacheHTTPResponse {
        try await exchange(url, accept: accept, token: token, file: nil)
    }

    func json<T: Decodable>(_ type: T.Type, _ url: URL, token: String? = nil) async throws -> (T, ToolCacheHTTPResponse) {
        let response = try await data(url, token: token)
        do {
            return (try JSONDecoder().decode(T.self, from: response.body), response)
        } catch {
            throw ToolCacheFetchError(url: url, reason: "the answer is not the JSON sand expects (\(error.localizedDescription))")
        }
    }

    func download(_ url: URL, token: String? = nil, to file: URL) async throws -> ToolCacheHTTPResponse {
        try await exchange(url, accept: "application/octet-stream", token: token, file: file)
    }

    private func exchange(_ start: URL, accept: String, token: String?, file: URL?) async throws -> ToolCacheHTTPResponse {
        guard isAllowed(start) else {
            throw ToolCacheFetchError(url: start, reason: "the host is not one sand downloads tools from")
        }
        guard token == nil || isAPI(start) else {
            throw ToolCacheFetchError(url: start, reason: "a token goes only to a GitHub API host")
        }
        var url = start
        var sendToken = token
        for _ in 0...Self.maxRedirects {
            var request = URLRequest(url: url)
            // The API answers a download with a redirect to the file, and refuses a request for the file's own media type.
            request.setValue(file != nil && isAPI(url) ? Self.apiAccept : accept, forHTTPHeaderField: "Accept")
            request.setValue("sand", forHTTPHeaderField: "User-Agent")
            if isAPI(url) {
                request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            }
            if let sendToken {
                request.setValue("Bearer \(sendToken)", forHTTPHeaderField: "Authorization")
            }
            let response: ToolCacheHTTPResponse
            do {
                if let file {
                    response = try await http.download(request, to: file)
                } else {
                    response = try await http.send(request)
                }
            } catch let error as ToolCacheFetchError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ToolCacheFetchError(url: url, reason: (error as NSError).localizedDescription)
            }
            if sendToken != nil, url.host?.lowercased() == "api.github.com" {
                tokenScopes?(response.header("X-OAuth-Scopes") ?? "")
            }
            if (300..<400).contains(response.status), let location = response.header("Location") {
                guard let next = URL(string: location, relativeTo: url)?.absoluteURL, isAllowedRedirect(next) else {
                    throw ToolCacheFetchError(url: URL(string: location), reason: "a redirect from \(Self.describe(url)) leads to a host sand does not download from")
                }
                url = next
                sendToken = nil
                continue
            }
            guard (200..<300).contains(response.status) else {
                throw Self.failure(url: url, response: response)
            }
            return response
        }
        throw ToolCacheFetchError(url: start, reason: "more than \(Self.maxRedirects) redirects")
    }

    static func failure(url: URL, response: ToolCacheHTTPResponse) -> ToolCacheFetchError {
        var retryAfter: Date?
        if response.status == 403 || response.status == 429, response.header("X-RateLimit-Remaining") == "0",
           let reset = response.header("X-RateLimit-Reset").flatMap(TimeInterval.init) {
            retryAfter = Date(timeIntervalSince1970: reset)
        }
        let reason = retryAfter.map { "GitHub's rate limit is used up until \($0.formatted(.iso8601))" } ?? "HTTP \(response.status)"
        return ToolCacheFetchError(url: url, reason: reason, status: response.status, retryAfter: retryAfter)
    }
}
