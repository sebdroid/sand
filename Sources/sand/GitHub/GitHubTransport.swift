import Foundation

struct GitHubRequest: Sendable {
    let method: String
    let url: URL
    let token: String
    var body: Data? = nil
    var ifNoneMatch: String? = nil
}

struct GitHubResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        self.body = body
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var message: String {
        struct ErrorBody: Decodable {
            let message: String
        }
        if let decoded = try? JSONDecoder().decode(ErrorBody.self, from: body) {
            return decoded.message
        }
        return String(decoding: body.prefix(GitHubService.maxErrorBodyBytes), as: UTF8.self)
    }

    var pollInterval: Int? {
        guard let value = header("x-poll-interval").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), value >= 0 else {
            return nil
        }
        return value
    }
}

struct GitHubTransport: Sendable {
    let host: GitHubHost
    let session: URLSessionProtocol
    let cachePolicy: URLRequest.CachePolicy

    // The demand client's ETag memory must be the only cache: a URL cache could answer a poll
    // with an old 200 that hides a new job, or turn GitHub's 304 into a cached 200.
    static func demand(host: GitHubHost, session: URLSessionProtocol) -> GitHubTransport {
        GitHubTransport(host: host, session: session, cachePolicy: .reloadIgnoringLocalCacheData)
    }

    // Demand requests are sent one at a time, so a stalled server would hold every later request
    // for URLSession's 60-second default.
    static let demandRequestTimeout: TimeInterval = 20

    static func makeDemandSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = demandRequestTimeout
        return URLSession(configuration: configuration, delegate: GitHubRedirectRefusal(), delegateQueue: nil)
    }

    func send(_ request: GitHubRequest) async throws -> GitHubResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.cachePolicy = cachePolicy
        urlRequest.httpMethod = request.method
        urlRequest.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(request.token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("sand", forHTTPHeaderField: "User-Agent")
        if let body = request.body {
            urlRequest.httpBody = body
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let ifNoneMatch = request.ifNoneMatch {
            urlRequest.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await session.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubServiceError.invalidResponse(url: request.url.absoluteString)
        }
        var headers: [String: String] = [:]
        for (name, value) in httpResponse.allHeaderFields {
            if let name = name as? String, let value = value as? String {
                headers[name] = value
            }
        }
        return GitHubResponse(status: httpResponse.statusCode, headers: headers, body: data)
    }

    // A next link to any other host ends the listing, so a token is never sent where sand did not choose.
    static func nextPage(link: String?, host: GitHubHost) -> URL? {
        guard let link else {
            return nil
        }
        for part in link.split(separator: "<") {
            guard let close = part.firstIndex(of: ">") else {
                continue
            }
            let target = String(part[..<close])
            let parameters = part[part.index(after: close)...].split(separator: ";")
            let isNext = parameters.contains { parameter in
                let pair = parameter.split(separator: "=", maxSplits: 1)
                guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "rel" else {
                    return false
                }
                let value = pair[1].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\",")))
                return value.split(separator: " ").contains { $0.lowercased() == "next" }
            }
            guard isNext else {
                continue
            }
            guard target.hasPrefix(host.apiURL + "/") else {
                return nil
            }
            return URL(string: target)
        }
        return nil
    }
}

// Following a redirect would send the token to a URL sand did not choose and attach one URL's ETag
// to another. Refusing it hands the redirect response itself back to the caller.
final class GitHubRedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
