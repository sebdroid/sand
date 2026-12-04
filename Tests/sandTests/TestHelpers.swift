import Foundation
import Synchronization
@testable import sand

enum TestHelperError: Error {
    case invalidTokenPartsCount
    case invalidPayload
}

func writeTempFile(contents: String, suffix: String = "") throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("temp\(suffix)")
    try contents.write(to: url, atomically: true, encoding: .utf8)
    return url
}

func decodeJWTClaims(_ token: String) throws -> [String: Any] {
    let parts = token.split(separator: ".")
    guard parts.count == 3 else {
        throw TestHelperError.invalidTokenPartsCount
    }
    let payload = String(parts[1])
    let data = try base64URLDecode(payload)
    let json = try JSONSerialization.jsonObject(with: data)
    guard let dict = json as? [String: Any] else {
        throw TestHelperError.invalidPayload
    }
    return dict
}

func base64URLDecode(_ value: String) throws -> Data {
    var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let padding = base64.count % 4
    if padding != 0 {
        base64 += String(repeating: "=", count: 4 - padding)
    }
    guard let data = Data(base64Encoded: base64) else {
        throw NSError(domain: "base64", code: 1)
    }
    return data
}

final class FakeGitHubSession: URLSessionProtocol, @unchecked Sendable {
    enum Answer {
        case http(status: Int, headers: [String: String], body: Data)
        case nonHTTP
    }

    struct MissingAnswer: Error {
        let key: String
    }

    private let lock = NSLock()
    private var answers: [String: [Answer]] = [:]
    private var recorded: [URLRequest] = []
    private let log: EventLog?

    init(log: EventLog? = nil) {
        self.log = log
    }

    var requests: [URLRequest] {
        lock.withLock { recorded }
    }

    static func key(method: String, url: URL) -> String {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
        return "\(method) \(url.path)" + (query.map { "?\($0)" } ?? "")
    }

    // Answers for one key play in order, and the last one repeats.
    func answer(_ method: String, _ pathAndQuery: String, status: Int, headers: [String: String] = [:], body: String = "") {
        enqueue(.http(status: status, headers: headers, body: Data(body.utf8)), for: "\(method) \(pathAndQuery)")
    }

    func answerWithoutHTTP(_ method: String, _ pathAndQuery: String) {
        enqueue(.nonHTTP, for: "\(method) \(pathAndQuery)")
    }

    private func enqueue(_ answer: Answer, for key: String) {
        lock.withLock { answers[key, default: []].append(answer) }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.github.com")!
        let key = Self.key(method: request.httpMethod ?? "GET", url: url)
        log?.append(key)
        let answer: Answer? = lock.withLock {
            recorded.append(request)
            guard let queue = answers[key], let first = queue.first else {
                return nil
            }
            if queue.count > 1 {
                answers[key] = Array(queue.dropFirst())
            }
            return first
        }
        switch answer {
        case let .http(status, headers, body):
            return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        case .nonHTTP:
            return (Data(), URLResponse(url: url, mimeType: nil, expectedContentLength: 0, textEncodingName: nil))
        case nil:
            throw MissingAnswer(key: key)
        }
    }
}

// Instants are a fixed base plus an offset, and the wall clock moves on its own, so tests can make it jump.
final class ManualDemandClock: Sendable {
    let base = ContinuousClock.now
    let startDate: Date
    private let offsets = Mutex<(instant: Duration, date: TimeInterval)>((.zero, 0))

    init(date: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        startDate = date
    }

    var clock: DemandClock {
        DemandClock(
            instant: { [self] in base + offsets.withLock { $0.instant } },
            date: { [self] in startDate.addingTimeInterval(offsets.withLock { $0.date }) }
        )
    }

    func advance(by duration: Duration) {
        offsets.withLock {
            $0.instant += duration
            $0.date += duration.seconds
        }
    }

    func moveWallClock(by seconds: TimeInterval) {
        offsets.withLock { $0.date += seconds }
    }

    func at(_ offset: Duration) -> ContinuousClock.Instant {
        base + offset
    }
}

/// Events from several fakes in the order they happened, so a test can check that a DELETE precedes a tart stop.
final class EventLog: Sendable {
    private let events = Mutex<[String]>([])

    var entries: [String] {
        events.withLock { $0 }
    }

    func append(_ event: String) {
        events.withLock { $0.append(event) }
    }

    func count(_ prefix: String) -> Int {
        entries.filter { $0.hasPrefix(prefix) }.count
    }

    func first(_ prefix: String) -> Int? {
        entries.firstIndex { $0.hasPrefix(prefix) }
    }

    func last(_ prefix: String) -> Int? {
        entries.lastIndex { $0.hasPrefix(prefix) }
    }
}
