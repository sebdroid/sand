import Foundation
import Security
import Synchronization
import Testing
@testable import sand

/// The limit only catches a hang, so a busy machine must make a passing test slower, never a failure. The suite starts
/// every test at once, and a loaded run lasts longer than any fixed limit, so the limit counts only the pauses the
/// waiter asked for, not how late a pause ended or how long a check took. A check that awaits an actor waits for a
/// thread as long as the awaited work does, so on a busy machine its time measures the load, not the work.
func eventually(within limit: Duration = .seconds(30), every interval: Duration = .milliseconds(2), _ condition: () async throws -> Bool) async throws -> Bool {
    var had = Duration.zero
    while true {
        if try await condition() {
            return true
        }
        guard had < limit else {
            return false
        }
        try await Task.sleep(for: interval)
        had += interval
    }
}

func waitUntil(
    _ what: String,
    within limit: Duration = .seconds(30),
    every interval: Duration = .milliseconds(2),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    guard try await eventually(within: limit, every: interval, condition) else {
        Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
        throw CancellationError()
    }
}

/// Swift's shared pool has a fixed number of threads, one on a small machine, so a call that blocks until a task does
/// something must not hold one. This runs the call on a thread of its own and waits for it without holding one. Nil if
/// the call has not returned within the limit; it may then go on blocking its thread, but no test waits for it.
func offThePool<T: Sendable>(within limit: Duration = .seconds(30), _ call: @escaping @Sendable () -> T) async -> T? {
    let result = ThreadResult<T>()
    Thread.detachNewThread {
        result.set(call())
    }
    guard (try? await eventually(within: limit, every: .milliseconds(5), { result.value != nil })) == true else {
        return nil
    }
    return result.value
}

/// Task.sleep returns at once in a cancelled task, so a fake that must go on waiting after a cancel would keep its
/// thread to itself and starve the test that is to let it go. This pauses on a Dispatch timer whatever the task's state.
func pauseIgnoringCancellation(for duration: Duration) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(duration / .nanoseconds(1)))) {
            continuation.resume()
        }
    }
}

/// Opening a FIFO waits for its writer, which is often a task that has yet to start.
func readFIFO(_ path: String, within limit: Duration = .seconds(30)) async -> String? {
    await offThePool(within: limit) {
        FileHandle(forReadingAtPath: path).map { String(decoding: $0.readDataToEndOfFile(), as: UTF8.self) }
    } ?? nil
}

private final class ThreadResult<T: Sendable>: Sendable {
    private let state = Mutex<T?>(nil)

    var value: T? {
        state.withLock { $0 }
    }

    func set(_ value: T) {
        state.withLock { $0 = value }
    }
}

/// Runs jobs on Dispatch threads, which Dispatch adds to while some are blocked, unlike Swift's shared pool. A test
/// whose fake blocks a thread inside sand until the test lets it go runs sand's task here, so the test's own tasks still
/// get a thread.
final class BlockableExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "sand.tests.blockable", attributes: .concurrent)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async {
            job.runSynchronously(on: executor)
        }
    }
}

enum TestHelperError: Error {
    case invalidTokenPartsCount
    case invalidPayload
}

func writeTempFile(contents: String, suffix: String = "") throws -> URL {
    let directory = try TemporaryFolders.make("file")
    let url = directory.appendingPathComponent("temp\(suffix)")
    try contents.writeUnsynced(to: url)
    return url
}

struct UnsyncedWriteError: Error, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String {
        "cannot write \(path): \(reason)"
    }
}

/// Foundation's writes call fsync, with or without `.atomic`, and on a slow disk each one holds a thread of Swift's
/// shared pool until the disk catches up. A test's files go with its temporary folder, so they need not reach the disk.
extension Data {
    func writeUnsynced(to url: URL, atomically: Bool = false) throws {
        let path = url.path
        let target = atomically ? url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)").path : path
        func failure(_ at: String) -> UnsyncedWriteError {
            UnsyncedWriteError(path: at, reason: String(cString: strerror(errno)))
        }
        let descriptor = open(target, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else {
            throw failure(target)
        }
        do {
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: self)
            var replaced = stat()
            if atomically, stat(path, &replaced) == 0 {
                fchmod(descriptor, replaced.st_mode & 0o7777)
            }
        } catch {
            close(descriptor)
            if atomically {
                unlink(target)
            }
            throw error
        }
        close(descriptor)
        if atomically, rename(target, path) != 0 {
            let error = failure(path)
            unlink(target)
            throw error
        }
    }
}

extension StringProtocol {
    func writeUnsynced(to url: URL, atomically: Bool = false) throws {
        try Data(utf8).writeUnsynced(to: url, atomically: atomically)
    }

    func writeUnsynced(toFile path: String, atomically: Bool = false) throws {
        try Data(utf8).writeUnsynced(to: URL(fileURLWithPath: path), atomically: atomically)
    }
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

/// SecKey is not Sendable, so the public half is kept as bytes and a key is made from them on each use.
struct GeneratedRSAKey: Sendable {
    let pem: String
    private let publicKeyBytes: Data

    init(pem: String, publicKey: SecKey) throws {
        guard let bytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw NSError(domain: "generateRSAKey", code: 2)
        }
        self.pem = pem
        publicKeyBytes = bytes
    }

    var publicKey: SecKey {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(publicKeyBytes as CFData, attributes as CFDictionary, nil) else {
            fatalError("could not read back the public key of a generated test key")
        }
        return key
    }
}

func generateRSAKey() throws -> GeneratedRSAKey {
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
    guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
          let publicKey = SecKeyCopyPublicKey(privateKey),
          let der = SecKeyCopyExternalRepresentation(privateKey, nil) as Data? else {
        throw NSError(domain: "generateRSAKey", code: 1)
    }
    var lines = ["-----BEGIN RSA PRIVATE KEY-----"]
    var rest = Substring(der.base64EncodedString())
    while !rest.isEmpty {
        lines.append(String(rest.prefix(64)))
        rest = rest.dropFirst(64)
    }
    lines.append("-----END RSA PRIVATE KEY-----")
    return try GeneratedRSAKey(pem: lines.joined(separator: "\n") + "\n", publicKey: publicKey)
}

func jwtVerifies(_ token: String, with publicKey: SecKey) throws -> Bool {
    let parts = token.split(separator: ".").map(String.init)
    guard parts.count == 3 else {
        throw TestHelperError.invalidTokenPartsCount
    }
    return SecKeyVerifySignature(
        publicKey,
        .rsaSignatureMessagePKCS1v15SHA256,
        Data("\(parts[0]).\(parts[1])".utf8) as CFData,
        try base64URLDecode(parts[2]) as CFData,
        nil
    )
}

private func generateSharedKey() -> GeneratedRSAKey {
    do {
        return try generateRSAKey()
    } catch {
        fatalError("could not generate a test key: \(error)")
    }
}

/// Made once per test process, because generating a key costs more than most tests that need one. For a test that needs
/// a valid key and nothing else; a test that needs two keys that differ takes `otherSharedRSAKey` for the second.
let sharedRSAKey = generateSharedKey()

let otherSharedRSAKey = generateSharedKey()

let testKeyPEM = sharedRSAKey.pem

func loadAppKeys(_ config: Config) async throws(GitHubAppKeys.LoadFailure) -> GitHubAppKeys {
    try await GitHubAppKeys.load(GitHubAppKeys.uses(in: config))
}

extension Config.VM {
    // A VM that lists one tool cache, as a config that names it in vm.toolCaches loads.
    init(
        source: Config.VMSource,
        hardware: Config.Hardware?,
        mounts: [Config.DirectoryMount],
        runnerCache: RunnerCacheMode = .linked,
        runnerCacheFolder: String = Config.expandPath(HostConfig.Caches.defaultRunner),
        run: Config.RunOptions,
        diskSizeGb: Int?,
        ssh: Config.SSH,
        guest: String? = nil,
        toolCache: Config.ToolCache?
    ) {
        self.init(
            source: source, hardware: hardware, mounts: mounts, runnerCache: runnerCache, runnerCacheFolder: runnerCacheFolder,
            run: run, diskSizeGb: diskSizeGb, ssh: ssh, guest: guest,
            toolCaches: toolCache.map { [$0.name] }, resolvedToolCaches: toolCache.map { [$0] } ?? []
        )
    }
}

extension Config.ToolCache {
    // An image made by hand, which sand uses as it is.
    static func handMade(_ image: String, name: String = "tools") -> Config.ToolCache {
        Config.ToolCache(name: name, definition: .init(image: image), image: image)
    }

    // An image sand builds, from GitHub's list unless the definition says otherwise.
    static func built(_ image: String, name: String = "github", definition: Config.ToolCacheDefinition = .init()) -> Config.ToolCache {
        Config.ToolCache(name: name, definition: definition, image: image)
    }
}
