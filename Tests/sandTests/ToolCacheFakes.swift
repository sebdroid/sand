import Foundation
import Synchronization
@testable import sand

/// Answers the builder's HTTP requests from a table of full URLs, and records each request with its headers.
/// A URL with no answer gets a 404.
final class FakeToolCacheHTTP: ToolCacheHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: ToolCacheHTTPResponse] = [:]
    private var waits: [String: @Sendable () async throws -> Void] = [:]
    private var recorded: [URLRequest] = []

    var requests: [URLRequest] {
        lock.withLock { recorded }
    }

    func requested(_ prefix: String) -> [URLRequest] {
        requests.filter { $0.url?.absoluteString.hasPrefix(prefix) == true }
    }

    func answer(_ url: String, status: Int = 200, headers: [String: String] = [:], body: Data) {
        lock.withLock { answers[url] = ToolCacheHTTPResponse(status: status, headers: headers, body: body) }
    }

    func answer(_ url: String, status: Int = 200, headers: [String: String] = [:], text: String) {
        answer(url, status: status, headers: headers, body: Data(text.utf8))
    }

    func answer(_ url: String, json: Any) {
        answer(url, body: try! JSONSerialization.data(withJSONObject: json))
    }

    func redirect(_ url: String, to location: String) {
        answer(url, status: 302, headers: ["Location": location], body: Data())
    }

    /// The request waits on this before it is answered, so a test can hold a download.
    func hold(_ url: String, _ wait: @escaping @Sendable () async throws -> Void) {
        lock.withLock { waits[url] = wait }
    }

    private func take(_ request: URLRequest) async throws -> ToolCacheHTTPResponse {
        let key = request.url?.absoluteString ?? ""
        let wait = lock.withLock { () -> (@Sendable () async throws -> Void)? in
            recorded.append(request)
            return waits[key]
        }
        try await wait?()
        return lock.withLock { answers[key] } ?? ToolCacheHTTPResponse(status: 404, headers: [:], body: Data("{\"message\":\"Not Found\"}".utf8))
    }

    func send(_ request: URLRequest) async throws -> ToolCacheHTTPResponse {
        try await take(request)
    }

    func download(_ request: URLRequest, to file: URL) async throws -> ToolCacheHTTPResponse {
        let response = try await take(request)
        guard (200..<300).contains(response.status) else {
            return response
        }
        try response.body.writeUnsynced(to: file)
        return ToolCacheHTTPResponse(status: response.status, headers: response.headers, body: Data())
    }
}

/// GitHub's data in the shapes it has today: a toolsets folder with an Xcode file beside the numbered ones,
/// manifests with prereleases on top, free-threaded files and versions without a darwin build, and ruby-builder
/// releases mixed with JRuby, TruffleRuby and preview tags.
struct GitHubToolData {
    static let commit = String(repeating: "a", count: 40)
    static let pinned = "b1b2b3b"
    static let pinnedSHA = "b1b2b3b" + String(repeating: "0", count: 33)
    static let rubyDigest = ToolCacheBuildSpec.sha256Hex(Data("ruby".utf8))

    let http: FakeToolCacheHTTP

    static func fileBody(_ name: String) -> Data {
        Data("contents of \(name)".utf8)
    }

    static func sha(_ data: Data) -> String {
        ToolCacheBuildSpec.sha256Hex(data)
    }

    static func manifestFile(_ tool: String, _ version: String, platform: String = "darwin", arch: String = "arm64") -> [String: Any] {
        let name = "\(tool)-\(version)-\(platform)-\(arch).tar.gz"
        return ["filename": name, "arch": arch, "platform": platform, "download_url": "https://github.com/actions/\(tool)-versions/releases/download/\(version)/\(name)"]
    }

    static func downloadURL(_ tool: String, _ version: String) -> String {
        "https://github.com/actions/\(tool)-versions/releases/download/\(version)/\(tool)-\(version)-darwin-arm64.tar.gz"
    }

    init(http: FakeToolCacheHTTP = FakeToolCacheHTTP(), toolset: [[String: Any]]? = nil, actionDigest: Bool = true) {
        self.http = http
        let api = "https://api.github.com/repos/actions/runner-images"
        http.answer("\(api)/commits/main", text: Self.commit)
        http.answer("\(api)/commits/\(Self.pinned)", json: ["sha": Self.pinnedSHA, "commit": ["committer": ["date": "2025-06-01T00:00:00Z"]]])
        for sha in [Self.commit, Self.pinnedSHA] {
            http.answer("\(api)/contents/images/macos/toolsets?ref=\(sha)", json: [
                ["name": "toolset-14.json"], ["name": "toolset-15.json"], ["name": "toolset-26.json"], ["name": "toolset-xcode-27.json"],
            ])
            http.answer("https://raw.githubusercontent.com/actions/runner-images/\(sha)/images/macos/toolsets/toolset-26.json", json: ["toolcache": toolset ?? Self.toolset])
        }
        http.answer("https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json", json: [
            ["version": "3.16.0-alpha.2", "files": [Self.manifestFile("python", "3.16.0-alpha.2")]],
            ["version": "3.12.11", "files": [Self.manifestFile("python", "3.12.11", platform: "linux", arch: "x64")]],
            ["version": "3.12.10", "files": [Self.manifestFile("python", "3.12.10", arch: "arm64-freethreaded"), Self.manifestFile("python", "3.12.10"), Self.manifestFile("python", "3.12.10", arch: "x64")]],
            ["version": "3.12.9", "files": [Self.manifestFile("python", "3.12.9")]],
            ["version": "3.10.11", "files": [Self.manifestFile("python", "3.10.11")]],
        ])
        http.answer("https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", json: [
            ["version": "24.23.0", "files": [Self.manifestFile("node", "24.23.0")]],
            ["version": "22.23.5", "files": [Self.manifestFile("node", "22.23.5")]],
            ["version": "20.19.0", "files": [Self.manifestFile("node", "20.19.0")]],
        ])
        http.answer("https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", json: [
            ["version": "1.27.4", "files": [Self.manifestFile("go", "1.27.4")]],
            ["version": "1.27rc1", "files": [Self.manifestFile("go", "1.27rc1")]],
        ])
        func rubyRelease(_ tag: String, _ asset: String, digest: String? = GitHubToolData.rubyDigest) -> [String: Any] {
            var assetJSON: [String: Any] = ["name": asset, "browser_download_url": "https://github.com/ruby/ruby-builder/releases/download/\(tag)/\(asset)", "size": 30]
            assetJSON["digest"] = digest.map { "sha256:\($0)" }
            return ["tag_name": tag, "draft": false, "prerelease": false, "assets": [assetJSON]]
        }
        http.answer("https://api.github.com/repos/ruby/ruby-builder/releases?per_page=100&page=1", json: [
            rubyRelease("ruby-4.1.0-preview1", "ruby-4.1.0-preview1-darwin-arm64.tar.gz"),
            rubyRelease("jruby-10.0.0.0", "jruby-10.0.0.0-darwin-arm64.tar.gz"),
            rubyRelease("truffleruby-25.0.0", "truffleruby-25.0.0-darwin-arm64.tar.gz"),
            rubyRelease("ruby-3.4.7", "ruby-3.4.7-darwin-arm64.tar.gz"),
            rubyRelease("ruby-3.4.6", "ruby-3.4.6-darwin-arm64.tar.gz"),
        ])
        http.answer("https://api.github.com/repos/ruby/ruby-builder/releases?per_page=100&page=2", json: [] as [Any])
        let archive = "https://github.com/actions/action-versions/releases/download/v1.0.60/action-versions.tar.gz"
        var latest: [String: Any] = ["name": "action-versions.tar.gz", "browser_download_url": archive, "size": 20]
        if actionDigest {
            latest["digest"] = "sha256:\(Self.sha(Self.fileBody("action-versions.tar.gz")))"
        }
        http.answer("https://api.github.com/repos/actions/action-versions/releases/latest", json: ["tag_name": "v1.0.60", "published_at": "2026-11-01T00:00:00Z", "assets": [latest]])
        http.answer("https://api.github.com/repos/actions/action-versions/releases?per_page=100&page=1", json: [
            ["tag_name": "v1.0.60", "draft": false, "prerelease": false, "published_at": "2026-11-01T00:00:00Z", "assets": [latest]],
            ["tag_name": "v1.0.20", "draft": false, "prerelease": false, "published_at": "2025-05-01T00:00:00Z",
             "assets": [["name": "action-versions.tar.gz", "browser_download_url": "https://github.com/actions/action-versions/releases/download/v1.0.20/action-versions.tar.gz"]]],
            ["tag_name": "v1.0.19", "draft": false, "prerelease": true, "published_at": "2025-05-20T00:00:00Z", "assets": [] as [Any]],
        ])
    }

    static var toolset: [[String: Any]] { [
        ["name": "Python", "url": "https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["x64": ["versions": ["3.11.*"]], "arm64": ["versions": ["3.12.*", "3.16.*"]]]],
        ["name": "Node", "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["arm64": ["versions": ["22.*", "24.*"]]]],
        ["name": "Go", "url": "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["arm64": ["versions": ["1.27.*"]]]],
        ["name": "Ruby", "arch": ["arm64": ["versions": ["3.4.*"]]]],
        ["name": "Java", "arch": ["arm64": ["versions": ["21"]]]],
    ] }

    /// Every file the default plan downloads, answered with a body whose digest matches where one is published.
    func answerDownloads(extra: [String] = []) {
        let urls = [
            Self.downloadURL("python", "3.12.10"), Self.downloadURL("node", "22.23.5"), Self.downloadURL("node", "24.23.0"),
            Self.downloadURL("go", "1.27.4"), "https://github.com/actions/action-versions/releases/download/v1.0.60/action-versions.tar.gz",
        ] + extra
        for url in urls {
            http.answer(url, body: Self.fileBody(URL(string: url)!.lastPathComponent))
        }
        http.answer("https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.7/ruby-3.4.7-darwin-arm64.tar.gz", body: Self.rubyBody)
    }

    /// The Ruby asset's body, whose digest the release lists.
    static var rubyBody: Data {
        Data("ruby".utf8)
    }
}

func spec(_ definition: Config.ToolCacheDefinition) -> ToolCacheBuildSpec {
    ToolCacheBuildSpec(.built("/images/cache.img", definition: definition))!
}

/// Answers `/usr/sbin/diskutil image create blank` by making a sparse file of the asked size with a GPT header, as
/// diskutil does, and passes every other command on to `next`.
final class FakeDiskutil: ProcessRunning, @unchecked Sendable {
    enum Behaviour {
        case makesImage
        case fails(exitCode: Int32, stderr: String)
        case hangs
        case makesFile(bytes: Int64, gpt: Bool)
    }

    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var existedBefore: [Bool] = []
    var behaviour: Behaviour
    let next: ProcessRunning?

    init(_ behaviour: Behaviour = .makesImage, next: ProcessRunning? = nil) {
        self.behaviour = behaviour
        self.next = next
    }

    var calls: [[String]] {
        lock.withLock { recorded }
    }

    var pathExistedWhenCalled: [Bool] {
        lock.withLock { existedBefore }
    }

    static func makeImage(_ path: String, bytes: Int64 = ToolCacheImageMaker.bytes, gpt: Bool = true) {
        let descriptor = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        ftruncate(descriptor, off_t(bytes))
        if gpt {
            let header = Array("EFI PART".utf8)
            _ = header.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, 8, 512) }
        }
        close(descriptor)
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        guard executable == ToolCacheImageMaker.diskutil else {
            guard let next else {
                return succeeded()
            }
            return try await next.run(executable: executable, arguments: arguments, wait: wait)
        }
        let path = arguments.last ?? ""
        lock.withLock {
            recorded.append(arguments)
            existedBefore.append(FileManager.default.fileExists(atPath: path))
        }
        switch behaviour {
        case .makesImage:
            Self.makeImage(path)
        case let .fails(exitCode, stderr):
            throw ProcessRunnerError.failed(exitCode: exitCode, stdout: "", stderr: stderr, command: [executable] + arguments)
        case .hangs:
            try await Task.sleep(for: .seconds(60))
        case let .makesFile(bytes, gpt):
            Self.makeImage(path, bytes: bytes, gpt: gpt)
        }
        return succeeded()
    }

    /// Standard input goes on to `next`, which may record it.
    func run(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, standardInput: StandardInput?, wait: Bool) async throws -> ProcessResult? {
        guard executable != ToolCacheImageMaker.diskutil, let next else {
            return try await run(executable: executable, arguments: arguments, wait: wait)
        }
        return try await next.run(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, standardInput: standardInput, wait: wait)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        try start(executable: executable, arguments: arguments, environment: [:], outputLimit: nil, lines: nil)
    }

    func start(executable: String, arguments: [String], environment: [String: String], outputLimit: Int?, lines: OutputLines?) throws -> ProcessHandle {
        guard let next else {
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
        return try next.start(executable: executable, arguments: arguments, environment: environment, outputLimit: outputLimit, lines: lines)
    }
}

/// Holds an flock on a file as an attached disk image might, until released.
final class HeldLock: Sendable {
    private let descriptor: Mutex<Int32?>

    init(_ path: String) {
        let opened = open(path, O_RDONLY | O_CLOEXEC)
        flock(opened, LOCK_EX)
        descriptor = Mutex(opened >= 0 ? opened : nil)
    }

    // Only the first release closes: the number is free again after it, and a second close would close a file that
    // another test running at the same time has just opened under it.
    func release() {
        guard let opened = descriptor.withLock({ held in defer { held = nil }; return held }) else {
            return
        }
        flock(opened, LOCK_UN)
        close(opened)
    }
}
