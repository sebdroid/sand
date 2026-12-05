import Foundation
import Synchronization
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubTransportTests {
    static let api = "https://api.github.com"

    @Test func anErrorStatusComesBackWithLowercasedHeadersAndBody() async throws {
        let session = FakeGitHubSession()
        session.answer("GET", "/repos/o/r/actions/runs?status=queued", status: 404, headers: ["X-Poll-Interval": "60", "ETag": "\"abc\""], body: #"{"message":"Not Found"}"#)
        let transport = GitHubTransport.demand(host: .dotCom, session: session)
        let response = try await transport.send(GitHubRequest(method: "GET", url: URL(string: "\(Self.api)/repos/o/r/actions/runs?status=queued")!, token: "t0ken"))
        #expect(response.status == 404)
        #expect(response.headers["x-poll-interval"] == "60")
        #expect(response.headers["etag"] == "\"abc\"")
        #expect(response.header("ETag") == "\"abc\"")
        #expect(response.body == Data(#"{"message":"Not Found"}"#.utf8))
        #expect(response.message == "Not Found")
        #expect(response.pollInterval == 60)
    }

    @Test func aBodyWithoutAMessageIsCutForDisplay() {
        let response = GitHubResponse(status: 502, headers: ["X-Poll-Interval": "soon"], body: Data(String(repeating: "x", count: 5000).utf8))
        #expect(response.message == String(repeating: "x", count: GitHubService.maxErrorBodyBytes))
        #expect(response.pollInterval == nil)
    }

    @Test func ifNoneMatchIsSentOnlyWhenGiven() async throws {
        let session = FakeGitHubSession()
        session.answer("GET", "/repos/o/r/actions/runs", status: 200, body: "{}")
        let transport = GitHubTransport.demand(host: .dotCom, session: session)
        let url = URL(string: "\(Self.api)/repos/o/r/actions/runs")!
        _ = try await transport.send(GitHubRequest(method: "GET", url: url, token: "t0ken"))
        _ = try await transport.send(GitHubRequest(method: "GET", url: url, token: "t0ken", ifNoneMatch: "\"abc\""))
        let requests = session.requests
        #expect(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, "\"abc\""])
        #expect(requests.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer t0ken" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "sand" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Content-Type") == nil })
    }

    @Test func githubServiceKeepsTheProtocolCachePolicy() async throws {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 200, body: #"{"id":1}"#)
        session.answer("POST", "/app/installations/1/access_tokens", status: 200, body: #"{"token":"access"}"#)
        session.answer("POST", "/orgs/org/actions/runners/registration-token", status: 201, body: #"{"token":"runner"}"#)
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom)
        #expect(try await service.runnerRegistrationToken() == "runner")
        #expect(session.requests.allSatisfy { $0.cachePolicy == .useProtocolCachePolicy })
        #expect(session.requests.allSatisfy { $0.value(forHTTPHeaderField: "If-None-Match") == nil })
    }

    @Test func nextPageFollowsOnlyLinksOnTheSameAPI() throws {
        let link = #"<https://api.github.com/repositories/1/actions/runs?page=5>; rel="last", <https://api.github.com/repositories/1/actions/runs?page=2>; rel="next""#
        #expect(GitHubTransport.nextPage(link: link, host: .dotCom)?.absoluteString == "https://api.github.com/repositories/1/actions/runs?page=2")
        #expect(GitHubTransport.nextPage(link: #"<https://elsewhere.example/runs?page=2>; rel="next""#, host: .dotCom) == nil)
        #expect(GitHubTransport.nextPage(link: #"<https://api.github.com.example/runs?page=2>; rel="next""#, host: .dotCom) == nil)
        #expect(GitHubTransport.nextPage(link: #"<https://api.github.com/runs?page=1>; rel="prev""#, host: .dotCom) == nil)
        #expect(GitHubTransport.nextPage(link: nil, host: .dotCom) == nil)

        let server = try GitHubHost(serverUrl: "https://github.example.com")
        let enterprise = #"<https://github.example.com/api/v3/repositories/1/actions/runs?page=2>; rel="next""#
        #expect(GitHubTransport.nextPage(link: enterprise, host: server)?.absoluteString == "https://github.example.com/api/v3/repositories/1/actions/runs?page=2")
        #expect(GitHubTransport.nextPage(link: #"<https://github.example.com/other/runs?page=2>; rel="next""#, host: server) == nil)
    }

    @Test func theDemandSessionHasNoCacheAShortTimeoutAndRefusesRedirects() async throws {
        let session = GitHubTransport.makeDemandSession()
        defer { session.invalidateAndCancel() }
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.timeoutIntervalForRequest == 20)
        let delegate = try #require(session.delegate as? GitHubRedirectRefusal)

        let url = URL(string: "\(Self.api)/repos/o/r/installation")!
        let task = session.dataTask(with: url)
        let redirect = HTTPURLResponse(url: url, statusCode: 301, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://elsewhere.example/"])!
        let answers = RedirectAnswers()
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: URL(string: "https://elsewhere.example/")!)) { request in
            answers.record(request)
        }
        #expect(answers.all == [nil])
    }

    @Test func aRedirectComesBackAsTheResponse() async throws {
        let server = try LoopbackRedirectServer()
        defer { server.stop() }
        let session = GitHubTransport.makeDemandSession()
        defer { session.invalidateAndCancel() }
        let transport = GitHubTransport.demand(host: .dotCom, session: session)
        let response = try await transport.send(GitHubRequest(method: "GET", url: URL(string: "http://127.0.0.1:\(server.port)/repos/o/r/installation")!, token: "t0ken"))
        #expect(response.status == 301)
        #expect(response.header("location") == "http://127.0.0.1:\(server.port)/moved")
        #expect(server.paths == ["/repos/o/r/installation"])
    }

    @Test func githubServiceThrowsTheRawBodyOnAnErrorStatus() async throws {
        let session = FakeGitHubSession()
        session.answer("GET", "/orgs/org/installation", status: 500, body: #"{"message":"Server Error"}"#)
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom)
        do {
            _ = try await service.runnerRegistrationToken()
            Issue.record("expected an HTTP error")
        } catch let GitHubServiceError.httpError(status, url, body) {
            #expect(status == 500)
            #expect(url == "\(Self.api)/orgs/org/installation")
            #expect(body == #"{"message":"Server Error"}"#)
        }
    }

    @Test func githubServiceThrowsInvalidResponseWithoutHTTP() async throws {
        let session = FakeGitHubSession()
        session.answerWithoutHTTP("GET", "/orgs/org/installation")
        let service = GitHubService(auth: MockAuth(), session: session, organization: "org", repository: nil, host: .dotCom)
        do {
            _ = try await service.runnerRegistrationToken()
            Issue.record("expected invalidResponse")
        } catch GitHubServiceError.invalidResponse {
        }
    }
}

private final class RedirectAnswers: Sendable {
    private let answers = Mutex<[URLRequest?]>([])

    var all: [URLRequest?] {
        answers.withLock { $0 }
    }

    func record(_ request: URLRequest?) {
        answers.withLock { $0.append(request) }
    }
}

// Answers every request with a 301 to /moved and records the paths it was asked for.
private final class LoopbackRedirectServer: Sendable {
    struct SetupFailed: Error {
        let step: String
    }

    let port: UInt16
    private let socketDescriptor: Int32
    private let state = Mutex<(stopped: Bool, paths: [String])>((false, []))
    private let finished = DispatchSemaphore(value: 0)

    var paths: [String] {
        state.withLock { $0.paths }
    }

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw SetupFailed(step: "socket")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(descriptor, address, length) == 0 && listen(descriptor, 4) == 0 && getsockname(descriptor, address, &length) == 0
            }
        }
        guard bound else {
            close(descriptor)
            throw SetupFailed(step: "bind")
        }
        socketDescriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            serve()
        }
    }

    func stop() {
        state.withLock { $0.stopped = true }
        finished.wait()
    }

    private func serve() {
        defer {
            close(socketDescriptor)
            finished.signal()
        }
        while !state.withLock({ $0.stopped }) {
            var listener = pollfd(fd: socketDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&listener, 1, 50) > 0 else {
                continue
            }
            let connection = accept(socketDescriptor, nil, nil)
            guard connection >= 0 else {
                continue
            }
            handle(connection)
            close(connection)
        }
    }

    private func handle(_ connection: Int32) {
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !request.contains(Data("\r\n\r\n".utf8)) {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else {
                return
            }
            request.append(contentsOf: buffer[0..<count])
        }
        let requestLine = String(decoding: request, as: UTF8.self).split(separator: "\r\n").first ?? ""
        let parts = requestLine.split(separator: " ")
        let path = parts.count > 1 ? String(parts[1]) : ""
        state.withLock { $0.paths.append(path) }
        let body = #"{"message":"Moved Permanently"}"#
        let response = "HTTP/1.1 301 Moved Permanently\r\nLocation: http://127.0.0.1:\(port)/moved\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = Array(response.utf8).withUnsafeBytes { send(connection, $0.baseAddress, $0.count, 0) }
    }
}
