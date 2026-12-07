import Foundation
import Synchronization
import Testing
@testable import sand

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])

    var all: [String] {
        lines.withLock { $0 }
    }

    func add(_ level: LogLevel, _ line: String) {
        lines.withLock { $0.append("[\(level)] \(line)") }
    }
}

@Suite(.removesTemporaryFolders)
struct ToolCacheResolverTests {
    private func resolver(_ data: GitHubToolData, hosts: [ToolCacheActionHost] = [], dotComToken: String? = nil, apiRoots: [String] = [], lines: Lines = Lines()) -> ToolCacheResolver {
        ToolCacheResolver(
            fetcher: ToolCacheFetcher(http: data.http, apiRoots: apiRoots),
            actionHosts: hosts,
            dotComToken: dotComToken,
            log: { lines.add($0, $1) }
        )
    }

    private func versions(_ plan: ToolCachePlan, _ tool: ToolCacheBuildSpec.Tool) -> [String] {
        plan.tools.filter { $0.tool == tool }.map(\.version)
    }

    // MARK: Version patterns

    @Test func patternsMatchLikeGitHubsToolsetFiles() {
        #expect(VersionPattern.matches("3.12.*", "3.12.10"))
        #expect(!VersionPattern.matches("3.12.*", "3.1.2"))
        #expect(VersionPattern.matches("24.*", "24.23.0"))
        #expect(VersionPattern.matches("1.2?.*", "1.27.4"))
        #expect(VersionPattern.matches("*", "1.0"))
        #expect(!VersionPattern.matches("3.12", "3.12.1"))
        #expect(VersionPattern.numeric("3.16.0-alpha.2") == nil)
        #expect(VersionPattern.numeric("1.27rc1") == nil)
        #expect(VersionPattern.numeric("3") == nil)
        #expect(VersionPattern.numeric("1.2.3.4") == [1, 2, 3, 4])
        #expect(VersionPattern.isNewer([3, 12, 10], than: [3, 12, 9]))
        #expect(!VersionPattern.isNewer([3, 9], than: [3, 10]))
    }

    // MARK: GitHub's list

    @Test func theNewestNumberedToolsetIsReadAndEachPatternTakesTheHighestDarwinArm64Build() async throws {
        let data = GitHubToolData()
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(spec(.init()))

        #expect(plan.defaults.commit == GitHubToolData.commit)
        // 3.12.11 has no darwin file, the free-threaded and x64 files are not arm64, and 3.16 has only a prerelease.
        #expect(versions(plan, .python) == ["3.12.10"])
        #expect(versions(plan, .node) == ["22.23.5", "24.23.0"])
        #expect(versions(plan, .go) == ["1.27.4"])
        #expect(versions(plan, .ruby) == ["3.4.7"])
        #expect(plan.tools.first { $0.tool == .python }?.url == GitHubToolData.downloadURL("python", "3.12.10"))
        #expect(plan.skipped == [.init(what: "Python 3.16.*", reason: "no darwin/arm64 build")])
        #expect(plan.release?.tag == "v1.0.60")
        #expect(plan.release?.digest == GitHubToolData.sha(GitHubToolData.fileBody("action-versions.tar.gz")))
        #expect(lines.all.contains("[info] tool cache build: GitHub's list at actions/runner-images@aaaaaaa (toolset-26.json)"))
        #expect(lines.all.contains("[info] tool cache build: GitHub's list names Java, which sand does not cache"))
        #expect(data.http.requested("https://raw.githubusercontent.com/actions/runner-images/\(GitHubToolData.commit)/images/macos/toolsets/toolset-26.json").count == 1)
    }

    @Test func toolsetNamesMustBeANumberExactly() {
        #expect(["toolset-14.json", "toolset-26.json", "toolset-xcode-27.json", "toolset-3a.json", "toolset-.json"].map(ToolCacheResolver.toolsetNumber) == [14, 26, nil, nil, nil])
    }

    @Test func aPinnedCommitReadsItsToolsetAndTheActionReleaseOfItsDate() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(from: "github@\(GitHubToolData.pinned)")))

        #expect(plan.defaults.commit == GitHubToolData.pinnedSHA)
        #expect(plan.defaults.commitDate == ISO8601DateFormatter().date(from: "2025-06-01T00:00:00Z"))
        // v1.0.19 is a prerelease and v1.0.60 comes after the commit.
        #expect(plan.release?.tag == "v1.0.20")
        #expect(plan.release?.digest == nil)
        #expect(data.http.requested("https://api.github.com/repos/actions/runner-images/commits/main").isEmpty)
    }

    @Test func aPinnedCommitOlderThanEveryActionReleaseLeavesTheArchivesOut() async throws {
        let data = GitHubToolData()
        data.http.answer("https://api.github.com/repos/actions/runner-images/commits/\(GitHubToolData.pinned)", json: ["sha": GitHubToolData.pinnedSHA, "commit": ["committer": ["date": "2023-01-01T00:00:00Z"]]])
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(from: "github@\(GitHubToolData.pinned)")))
        #expect(plan.release == nil)
        #expect(lines.all.contains { $0.contains("has no release from before") })
    }

    @Test func aCommitGitHubDoesNotKnowFails() async throws {
        let data = GitHubToolData()
        await #expect(throws: ToolCacheResolveError.notFound("actions/runner-images has no commit abcdef1")) {
            try await resolver(data).resolve(spec(.init(from: "github@abcdef1")))
        }
    }

    @Test func aToolsetEntryWithoutAnArm64ListFails() async throws {
        let data = GitHubToolData(toolset: [["name": "Ruby", "arch": ["x64": ["versions": ["3.2.*"]]]]])
        await #expect(throws: ToolCacheResolveError.unusable("toolset-26.json at aaaaaaa has no arm64 list for Ruby")) {
            try await resolver(data).resolve(spec(.init()))
        }
    }

    @Test func noneStartsEmptyAndReadsNothingOfGitHubsList() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(from: "none", tools: .init(add: ["node": ["20.*"]]))))
        #expect(plan.tools.map(\.version) == ["20.19.0"])
        #expect(plan.release == nil)
        #expect(data.http.requested("https://api.github.com/repos/actions/runner-images").isEmpty)
    }

    // MARK: add and remove

    @Test func addComesOnTopAndRemoveIsAppliedToWhatResolved() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(tools: .init(add: ["python": ["3.10.*", "3.12.*"]], remove: ["go": ["*"], "node": ["22.*"]]))))
        #expect(versions(plan, .python) == ["3.10.11", "3.12.10"])
        #expect(plan.tools.filter { $0.tool == .python && $0.version == "3.12.10" }.map(\.from) == ["defaults"])
        #expect(versions(plan, .go).isEmpty)
        #expect(versions(plan, .node) == ["24.23.0"])
        #expect(plan.removed.contains(.init(tool: .go, version: "1.27.4", by: "*")))
        #expect(plan.removed.contains(.init(tool: .node, version: "22.23.5", by: "22.*")))
    }

    @Test func onePythonPatchPerMinorIsKeptAndTheAddedOneWins() async throws {
        let data = GitHubToolData()
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(tools: .init(add: ["python": ["3.12.9"]]))))
        #expect(versions(plan, .python) == ["3.12.9"])
        let reason = "Python installs one patch per minor; 3.12.9 is kept for 3.12"
        #expect(plan.skipped.contains(.init(what: "Python 3.12.10", reason: reason)))
        #expect(lines.all.contains("[warning] tool cache build: left out Python 3.12.10: \(reason)"))
    }

    @Test func twoAddedPythonPatchesOfOneMinorKeepTheHighest() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(from: "none", tools: .init(add: ["python": ["3.12.9", "3.12.10", "3.10.*"]]))))
        #expect(versions(plan, .python) == ["3.10.11", "3.12.10"])
        #expect(plan.skipped.map(\.what) == ["Python 3.12.9"])
    }

    @Test func anAddedPatternThatMatchesNothingFailsTheResolve() async throws {
        let data = GitHubToolData()
        await #expect(throws: ToolCacheResolveError.notFound("tools.add Python 2.7.* matches no darwin/arm64 build GitHub publishes")) {
            try await resolver(data).resolve(spec(.init(tools: .init(add: ["python": ["2.7.*"]]))))
        }
    }

    @Test func rubyTakesOnlyPlainRubyTagsAndKeepsTheirDigest() async throws {
        let builds = ToolCacheResolver.rubyBuilds([
            .init(tag_name: "ruby-3.5.0-preview1", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "ruby-3.5.0-preview1-darwin-arm64.tar.gz", browser_download_url: "u", digest: nil, size: nil)]),
            .init(tag_name: "jruby-10.0.0.0", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "jruby-10.0.0.0-darwin-arm64.tar.gz", browser_download_url: "u", digest: nil, size: nil)]),
            .init(tag_name: "ruby-3.4.7", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "ruby-3.4.7-darwin-arm64.tar.gz", browser_download_url: "u", digest: "sha256:\(GitHubToolData.rubyDigest)", size: 4)]),
        ])
        #expect(builds.map(\.version) == ["3.4.7"])
        let plan = try await resolver(GitHubToolData()).resolve(spec(.init(from: "none", tools: .init(add: ["ruby": ["3.4.*"]]))))
        #expect(plan.tools.first?.digest == GitHubToolData.rubyDigest)
        #expect(plan.tools.first?.url == "https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.7/ruby-3.4.7-darwin-arm64.tar.gz")
    }

    @Test func anActionReleaseWithoutADigestIsAWarning() async throws {
        let lines = Lines()
        let plan = try await resolver(GitHubToolData(actionDigest: false), lines: lines).resolve(spec(.init()))
        #expect(plan.release?.digest == nil)
        #expect(lines.all.contains("[warning] tool cache build: actions/action-versions v1.0.60 publishes no digest, so its archive rests on TLS alone"))
    }

    // MARK: actions.add

    @Test func anAddedActionIsReadFromTheRunnersHostWithTheAppTokenFirst() async throws {
        let data = GitHubToolData()
        let sha = String(repeating: "d", count: 40)
        data.http.answer("https://ghes.example/api/v3/repos/acme/private/commits/v2", text: sha)
        let host = ToolCacheActionHost(apiRoot: "https://ghes.example/api/v3", label: "ghes.example", token: { "app-token" })
        let plan = try await resolver(data, hosts: [host], dotComToken: "dotcom-token", apiRoots: ["https://ghes.example/api/v3"])
            .resolve(spec(.init(from: "none", actions: .init(add: ["acme/private@v2"]))))

        #expect(plan.added == [.init(action: "acme/private@v2", folder: "acme_private", sha: sha, host: "https://ghes.example/api/v3", url: "https://ghes.example/api/v3/repos/acme/private/tarball/\(sha)")])
        let request = try #require(data.http.requested("https://ghes.example/api/v3/repos/acme/private/commits/v2").first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer app-token")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.sha")
    }

    @Test func anActionTheRunnersHostCannotReadFallsBackToGitHubComWithTheTokenFile() async throws {
        let data = GitHubToolData()
        let sha = String(repeating: "e", count: 40)
        data.http.answer("https://api.github.com/repos/ruby/setup-ruby/commits/v1", text: sha)
        let host = ToolCacheActionHost(apiRoot: "https://api.tenant.ghe.com", label: "tenant.ghe.com", token: { "app-token" })
        let plan = try await resolver(data, hosts: [host], dotComToken: "dotcom-token", apiRoots: ["https://api.tenant.ghe.com"])
            .resolve(spec(.init(from: "none", actions: .init(add: ["ruby/setup-ruby@v1"]))))

        #expect(plan.added.map(\.host) == ["https://api.github.com"])
        #expect(data.http.requested("https://api.tenant.ghe.com/repos/ruby/setup-ruby/commits/v1").count == 1)
        #expect(data.http.requested("https://api.github.com/repos/ruby/setup-ruby/commits/v1").first?.value(forHTTPHeaderField: "Authorization") == "Bearer dotcom-token")
    }

    @Test func anActionNoHostCanReadIsSkippedWithItsReasons() async throws {
        let data = GitHubToolData()
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(from: "none", actions: .init(add: ["acme/secret@v1"]))))
        #expect(plan.added.isEmpty)
        #expect(plan.skippedActions == [.init(what: "acme/secret@v1", reason: "github.com: HTTP 404")])
        #expect(lines.all.contains("[warning] tool cache build: skipped acme/secret@v1: github.com: HTTP 404"))
    }

    // MARK: Hosts and tokens

    @Test func noTokenGoesToRawOrDownloadHostsOrAlongARedirect() async throws {
        let data = GitHubToolData()
        data.http.redirect("https://api.github.com/repos/actions/runner-images/commits/main", to: "https://api.github.com/repositories/1/commits/main")
        data.http.answer("https://api.github.com/repositories/1/commits/main", text: GitHubToolData.commit)
        _ = try await resolver(data, dotComToken: "dotcom-token").resolve(spec(.init()))
        let withToken = data.http.requests.filter { $0.value(forHTTPHeaderField: "Authorization") != nil }.compactMap(\.url?.absoluteString)
        #expect(!withToken.isEmpty)
        #expect(withToken.allSatisfy { $0.hasPrefix("https://api.github.com/") && $0 != "https://api.github.com/repositories/1/commits/main" })
    }

    @Test func aRedirectToAnotherHostIsRefusedAndNamedWithoutItsQuery() async throws {
        let http = FakeToolCacheHTTP()
        http.redirect("https://api.github.com/repos/acme/x/tarball/abc", to: "https://evil.example/archive.tar.gz?token=secret")
        let fetcher = ToolCacheFetcher(http: http)
        do {
            _ = try await fetcher.data(URL(string: "https://api.github.com/repos/acme/x/tarball/abc")!, token: "t")
            Issue.record("expected a refusal")
        } catch let error as ToolCacheFetchError {
            #expect(error.localizedDescription == "evil.example (archive.tar.gz): a redirect from api.github.com (abc) leads to a host sand does not download from")
            #expect(!error.localizedDescription.contains("token="))
        }
    }

    @Test func theTarballRedirectToCodeloadIsFollowedWithoutTheToken() async throws {
        let http = FakeToolCacheHTTP()
        http.redirect("https://api.tenant.ghe.com/repos/acme/x/tarball/abc", to: "https://codeload.tenant.ghe.com/acme/x/legacy.tar.gz/abc?token=short")
        http.answer("https://codeload.tenant.ghe.com/acme/x/legacy.tar.gz/abc?token=short", text: "tar")
        let fetcher = ToolCacheFetcher(http: http, apiRoots: ["https://api.tenant.ghe.com"])
        let file = try TemporaryFolders.make("dl").appendingPathComponent("a.tar.gz")
        _ = try await fetcher.download(URL(string: "https://api.tenant.ghe.com/repos/acme/x/tarball/abc")!, token: "app", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "tar")
        #expect(http.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer app", nil])
        #expect(http.requests.map { $0.value(forHTTPHeaderField: "Accept") } == ["application/vnd.github+json", "application/octet-stream"])
    }

    @Test func aReleaseDownloadFollowsToReleaseAssets() async throws {
        let http = FakeToolCacheHTTP()
        let start = GitHubToolData.downloadURL("node", "24.23.0")
        http.redirect(start, to: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x")
        http.answer("https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x", text: "node")
        let file = try TemporaryFolders.make("dl").appendingPathComponent("node.tar.gz")
        _ = try await ToolCacheFetcher(http: http).download(URL(string: start)!, to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "node")
        #expect(http.requests.map { $0.value(forHTTPHeaderField: "Accept") } == ["application/octet-stream", "application/octet-stream"])
    }

    @Test func aManifestOutsideTheAllowedHostsIsRefused() async throws {
        var toolset = GitHubToolData.toolset
        toolset[1]["url"] = "https://example.com/node-manifest.json"
        let data = GitHubToolData(toolset: toolset)
        do {
            _ = try await resolver(data).resolve(spec(.init()))
            Issue.record("expected a refusal")
        } catch let error as ToolCacheFetchError {
            #expect(error.localizedDescription == "example.com (node-manifest.json): the host is not one sand downloads tools from")
        }
        #expect(data.http.requested("https://example.com").isEmpty)
    }

    @Test func aTokenIsNeverSentToANonAPIHost() async throws {
        let http = FakeToolCacheHTTP()
        await #expect(throws: ToolCacheFetchError.self) {
            try await ToolCacheFetcher(http: http).data(URL(string: "https://raw.githubusercontent.com/actions/x/main/a.json")!, token: "t")
        }
        #expect(http.requests.isEmpty)
    }

    @Test func aUsedUpRateLimitCarriesItsReset() async throws {
        let http = FakeToolCacheHTTP()
        http.answer("https://api.github.com/repos/actions/runner-images/commits/main", status: 403, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1900000000"], text: "")
        do {
            _ = try await ToolCacheFetcher(http: http).data(URL(string: "https://api.github.com/repos/actions/runner-images/commits/main")!)
            Issue.record("expected a failure")
        } catch let error as ToolCacheFetchError {
            #expect(error.retryAfter == Date(timeIntervalSince1970: 1_900_000_000))
        }
    }

    // MARK: The content key

    @Test func theContentKeyIsStableAndMovesWithGitHubsList() async throws {
        let first = try await resolver(GitHubToolData()).resolve(spec(.init()))
        let again = try await resolver(GitHubToolData()).resolve(spec(.init()))
        #expect(first.contentKey == again.contentKey)
        let moved = GitHubToolData()
        moved.http.answer("https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", json: [
            ["version": "24.24.0", "files": [GitHubToolData.manifestFile("node", "24.24.0")]],
            ["version": "22.23.5", "files": [GitHubToolData.manifestFile("node", "22.23.5")]],
        ])
        let newer = try await resolver(moved).resolve(spec(.init()))
        #expect(newer.contentKey != first.contentKey)
        #expect(newer.fingerprint == first.fingerprint)
    }

    @Test func aMacOSPlansContentKeyStaysAsItWas() async throws {
        let plan = try await resolver(GitHubToolData()).resolve(spec(.init()), majors: [26, 27])
        #expect(plan.contentKey == "cac8ebaedac6be989d6bdaf3e538c607805680d7960871b24a7d57918231cff5")
    }

    // MARK: Ubuntu

    private static let ubuntuFolder = "https://raw.githubusercontent.com/actions/runner-images/\(GitHubToolData.commit)/images/ubuntu/toolsets"

    private static func linuxFile(_ tool: String, _ version: String, ubuntu: String? = nil, arch: String = "arm64") -> [String: Any] {
        let name = "\(tool)-\(version)-linux-\(ubuntu.map { "\($0)-" } ?? "")\(arch).tar.gz"
        var file: [String: Any] = ["filename": name, "arch": arch, "platform": "linux", "download_url": "https://github.com/actions/\(tool)-versions/releases/download/\(version)/\(name)"]
        file["platform_version"] = ubuntu
        return file
    }

    private static func ubuntuToolset(_ version: String = "24.04") -> [[String: Any]] { [
        ["name": "Python", "url": "https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json", "platform": "linux", "platform_version": version,
         "arch": "arm64", "versions": ["3.12.*", "3.16.*"]],
        ["name": "Node", "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", "platform": "linux", "arch": "arm64", "versions": ["22.*", "24.*"]],
        ["name": "Go", "url": "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", "platform": "linux", "arch": "arm64", "versions": ["1.27.*"]],
        ["name": "Ruby", "platform_version": version, "arch": "arm64", "versions": ["3.4.*"]],
        ["name": "PyPy", "arch": "arm64", "versions": ["3.10"]],
    ] }

    // GitHub's data with Linux builds beside the darwin ones, and an Ubuntu toolsets folder that also holds x64 files.
    private func ubuntuData(files: [String] = ["toolset-2204.json", "toolset-2204-arm64.json", "toolset-2404.json", "toolset-2404-arm64.json"], toolset: [[String: Any]]? = nil) -> GitHubToolData {
        let data = GitHubToolData()
        let http = data.http
        http.answer("https://api.github.com/repos/actions/runner-images/contents/images/ubuntu/toolsets?ref=\(GitHubToolData.commit)", json: files.map { ["name": $0] })
        http.answer("\(Self.ubuntuFolder)/toolset-2404-arm64.json", json: ["toolcache": toolset ?? Self.ubuntuToolset()])
        http.answer("\(Self.ubuntuFolder)/toolset-2204-arm64.json", json: ["toolcache": Self.ubuntuToolset("22.04")])
        http.answer("https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json", json: [
            ["version": "3.16.0-alpha.2", "files": [Self.linuxFile("python", "3.16.0-alpha.2", ubuntu: "24.04")]],
            ["version": "3.12.10", "files": [
                GitHubToolData.manifestFile("python", "3.12.10"), Self.linuxFile("python", "3.12.10", ubuntu: "22.04"),
                Self.linuxFile("python", "3.12.10", ubuntu: "24.04", arch: "x64"), Self.linuxFile("python", "3.12.10", ubuntu: "24.04"),
            ]],
            ["version": "3.12.9", "files": [Self.linuxFile("python", "3.12.9", ubuntu: "22.04")]],
            ["version": "3.10.11", "files": [GitHubToolData.manifestFile("python", "3.10.11")]],
        ])
        http.answer("https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", json: [
            ["version": "24.23.0", "files": [GitHubToolData.manifestFile("node", "24.23.0"), Self.linuxFile("node", "24.23.0", arch: "x64"), Self.linuxFile("node", "24.23.0")]],
            ["version": "22.23.5", "files": [GitHubToolData.manifestFile("node", "22.23.5"), Self.linuxFile("node", "22.23.5")]],
            ["version": "20.19.0", "files": [GitHubToolData.manifestFile("node", "20.19.0")]],
        ])
        http.answer("https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", json: [
            ["version": "1.27.4", "files": [GitHubToolData.manifestFile("go", "1.27.4"), Self.linuxFile("go", "1.27.4")]],
        ])
        func asset(_ name: String) -> [String: Any] {
            ["name": name, "browser_download_url": "https://github.com/ruby/ruby-builder/releases/download/\(name.split(separator: "-").prefix(2).joined(separator: "-"))/\(name)", "size": 30]
        }
        http.answer("https://api.github.com/repos/ruby/ruby-builder/releases?per_page=100&page=1", json: [
            ["tag_name": "ruby-3.4.8", "draft": false, "prerelease": false, "assets": [asset("ruby-3.4.8-darwin-arm64.tar.gz")]],
            ["tag_name": "ruby-3.4.7", "draft": false, "prerelease": false, "assets": [
                asset("ruby-3.4.7-darwin-arm64.tar.gz"), asset("ruby-3.4.7-ubuntu-22.04-arm64.tar.gz"), asset("ruby-3.4.7-ubuntu-24.04.tar.gz"), asset("ruby-3.4.7-ubuntu-24.04-arm64.tar.gz"),
            ]],
        ])
        return data
    }

    private func ubuntuSpec(_ version: String = "24.04", _ definition: Config.ToolCacheDefinition = .init()) -> ToolCacheBuildSpec {
        ToolCacheBuildSpec(.built("/images/cache.img", definition: definition), platform: .ubuntu(version))!
    }

    @Test func ubuntu2404ReadsItsOwnArm64ToolsetAndTheLinuxBuildsOfIt() async throws {
        let data = ubuntuData()
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(ubuntuSpec(), majors: [26])

        #expect(plan.platform == .ubuntu("24.04"))
        #expect(plan.toolset == "toolset-2404-arm64.json")
        #expect(plan.toolsets.isEmpty)
        #expect(plan.majors.isEmpty)
        #expect(data.http.requested("\(Self.ubuntuFolder)/toolset-2404-arm64.json").count == 1)
        #expect(data.http.requested("\(Self.ubuntuFolder)/toolset-2404.json").isEmpty)
        #expect(data.http.requested("\(Self.ubuntuFolder)/toolset-2204").isEmpty)
        #expect(data.http.requested("https://api.github.com/repos/actions/runner-images/contents/images/macos").isEmpty)
        #expect(lines.all.contains("[info] tool cache build: GitHub's list at actions/runner-images@aaaaaaa (toolset-2404-arm64.json)"))
        #expect(lines.all.contains("[info] tool cache build: GitHub's list names PyPy, which sand does not cache"))
        #expect(versions(plan, .python) == ["3.12.10"])
        #expect(versions(plan, .node) == ["22.23.5", "24.23.0"])
        #expect(versions(plan, .go) == ["1.27.4"])
        #expect(versions(plan, .ruby) == ["3.4.7"])
        #expect(plan.tools.allSatisfy { $0.minimumOS == nil && $0.calledForBy.isEmpty })
        #expect(plan.release?.tag == "v1.0.60")
    }

    @Test func anUbuntuToolsetFileChangesTheContentKey() async throws {
        let plan = try await resolver(ubuntuData()).resolve(ubuntuSpec())
        let moved = ubuntuData(files: ["toolset-2304-arm64.json"])
        moved.http.answer("\(Self.ubuntuFolder)/toolset-2304-arm64.json", json: ["toolcache": Self.ubuntuToolset("23.04")])
        let older = try await resolver(moved).resolve(ubuntuSpec())
        #expect(older.toolset == "toolset-2304-arm64.json")
        #expect(older.contentKey != plan.contentKey)
    }

    @Test func anUbuntuVersionWithoutItsOwnToolsetTakesTheNewestOlderOneWithAWarning() async throws {
        let data = ubuntuData(files: ["toolset-2204-arm64.json", "toolset-2404-arm64.json", "toolset-2404.json", "toolset-2604-arm64.json"])
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(ubuntuSpec("25.10"))
        #expect(plan.toolset == "toolset-2404-arm64.json")
        #expect(lines.all.contains("[warning] tool cache build: GitHub's list has no toolset for Ubuntu 25.10; toolset-2404-arm64.json, the newest for an older Ubuntu, is used for it"))
        // GitHub builds Python for each Ubuntu it serves, and none for 25.10.
        #expect(versions(plan, .python).isEmpty)
        #expect(versions(plan, .node) == ["22.23.5", "24.23.0"])

        await #expect(throws: ToolCacheResolveError.notFound("actions/runner-images has no arm64 toolset file for Ubuntu 20.04 or an older Ubuntu at aaaaaaa")) {
            try await resolver(data).resolve(ubuntuSpec("20.04"))
        }
    }

    @Test func anEntryWithArchAsAStringAndPlatformLinuxIsRead() async throws {
        let node: [String: Any] = ["name": "Node", "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", "platform": "linux", "arch": "arm64", "versions": ["24.*"]]
        let go: [String: Any] = ["name": "Go", "url": "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", "platform": "linux", "arch": ["arm64": ["versions": ["1.27.*"]]]]
        let plan = try await resolver(ubuntuData(toolset: [node, go])).resolve(ubuntuSpec())
        #expect(plan.tools.map(\.version) == ["24.23.0", "1.27.4"])

        let x64: [String: Any] = ["name": "Node", "platform": "linux", "arch": "x64", "versions": ["24.*"]]
        await #expect(throws: ToolCacheResolveError.unusable("toolset-2404-arm64.json at aaaaaaa has no arm64 list for Node")) {
            try await resolver(ubuntuData(toolset: [x64])).resolve(ubuntuSpec())
        }
    }

    @Test func anEntryForAnotherUbuntuOrPlatformIsRefused() async throws {
        await #expect(throws: ToolCacheResolveError.unusable("toolset-2404-arm64.json at aaaaaaa names platform_version 22.04 for Python, and the file is for Ubuntu 24.04")) {
            try await resolver(ubuntuData(toolset: Self.ubuntuToolset("22.04"))).resolve(ubuntuSpec())
        }
        let darwin: [String: Any] = ["name": "Node", "platform": "darwin", "arch": "arm64", "versions": ["24.*"]]
        await #expect(throws: ToolCacheResolveError.unusable("toolset-2404-arm64.json at aaaaaaa names platform darwin for Node")) {
            try await resolver(ubuntuData(toolset: [darwin])).resolve(ubuntuSpec())
        }
    }

    @Test func thePythonFileOfTheImagesUbuntuIsChosenOverOtherUbuntusAndDarwin() async throws {
        let plan = try await resolver(ubuntuData()).resolve(ubuntuSpec())
        let python = try #require(plan.tools.first { $0.tool == .python })
        #expect(python.url == "https://github.com/actions/python-versions/releases/download/3.12.10/python-3.12.10-linux-24.04-arm64.tar.gz")

        let manifest = [ToolCacheResolver.ManifestEntry(version: "3.12.10", files: [
            .init(filename: nil, arch: "arm64", platform: "darwin", platform_version: nil, download_url: GitHubToolData.downloadURL("python", "3.12.10")),
            .init(filename: nil, arch: "arm64", platform: "linux", platform_version: "22.04", download_url: "https://github.com/actions/python-versions/releases/download/3.12.10/jammy.tar.gz"),
            .init(filename: nil, arch: "arm64", platform: "linux", platform_version: "24.04", download_url: "https://github.com/actions/python-versions/releases/download/3.12.10/noble.tar.gz"),
        ])]
        #expect(ToolCacheResolver.pick("3.12.*", from: "defaults", tool: .python, manifest: manifest, platform: .ubuntu("24.04"))?.url.hasSuffix("/noble.tar.gz") == true)
        #expect(ToolCacheResolver.pick("3.12.*", from: "defaults", tool: .python, manifest: manifest, platform: .ubuntu("22.04"))?.url.hasSuffix("/jammy.tar.gz") == true)
        #expect(ToolCacheResolver.pick("3.12.*", from: "defaults", tool: .python, manifest: manifest, platform: .ubuntu("26.04")) == nil)
        #expect(ToolCacheResolver.pick("3.12.*", from: "defaults", tool: .python, manifest: manifest)?.url == GitHubToolData.downloadURL("python", "3.12.10"))
    }

    @Test func nodeAndGoTakeTheirLinuxArm64Files() async throws {
        let plan = try await resolver(ubuntuData()).resolve(ubuntuSpec())
        #expect(plan.tools.filter { $0.tool == .node || $0.tool == .go }.map(\.url) == [
            "https://github.com/actions/node-versions/releases/download/22.23.5/node-22.23.5-linux-arm64.tar.gz",
            "https://github.com/actions/node-versions/releases/download/24.23.0/node-24.23.0-linux-arm64.tar.gz",
            "https://github.com/actions/go-versions/releases/download/1.27.4/go-1.27.4-linux-arm64.tar.gz",
        ])
    }

    @Test func aPatternWithNoLinuxBuildIsASkipNamingTheUbuntu() async throws {
        let lines = Lines()
        let plan = try await resolver(ubuntuData(), lines: lines).resolve(ubuntuSpec())
        #expect(plan.skipped == [.init(what: "Python 3.16.*", reason: "no Ubuntu 24.04 linux/arm64 build")])
        #expect(lines.all.contains("[warning] tool cache build: GitHub's list asks for Python 3.16.*, which has no Ubuntu 24.04 linux/arm64 build; left out"))

        await #expect(throws: ToolCacheResolveError.notFound("tools.add Python 3.10.* matches no Ubuntu 24.04 linux/arm64 build GitHub publishes")) {
            try await resolver(ubuntuData()).resolve(ubuntuSpec("24.04", .init(tools: .init(add: ["python": ["3.10.*"]]))))
        }
    }

    @Test func ubuntuRubyAssetsMatchAndDarwinOnesDoNot() async throws {
        func release(_ version: String, _ assets: [String]) -> ToolCacheResolver.ReleaseJSON {
            .init(tag_name: "ruby-\(version)", draft: false, prerelease: false, published_at: nil, assets: assets.map { .init(name: $0, browser_download_url: $0, digest: nil, size: nil) })
        }
        let releases = [
            release("3.4.8", ["ruby-3.4.8-darwin-arm64.tar.gz"]),
            release("3.4.7", ["ruby-3.4.7-darwin-arm64.tar.gz", "ruby-3.4.7-ubuntu-22.04-arm64.tar.gz", "ruby-3.4.7-ubuntu-24.04.tar.gz", "ruby-3.4.7-ubuntu-24.04-arm64.tar.gz"]),
        ]
        #expect(ToolCacheResolver.rubyBuilds(releases, platform: .ubuntu("24.04")).map(\.asset.name) == ["ruby-3.4.7-ubuntu-24.04-arm64.tar.gz"])
        #expect(ToolCacheResolver.rubyBuilds(releases, platform: .ubuntu("22.04")).map(\.asset.name) == ["ruby-3.4.7-ubuntu-22.04-arm64.tar.gz"])
        #expect(ToolCacheResolver.rubyBuilds(releases).map(\.asset.name) == ["ruby-3.4.8-darwin-arm64.tar.gz", "ruby-3.4.7-darwin-arm64.tar.gz"])

        let plan = try await resolver(ubuntuData()).resolve(ubuntuSpec())
        #expect(plan.tools.first { $0.tool == .ruby }?.url == "https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.7/ruby-3.4.7-ubuntu-24.04-arm64.tar.gz")
    }

    // MARK: The lock file

    @Test func theLockFileRoundTripsAndLeavesTheFoldersModeAlone() throws {
        let folder = try TemporaryFolders.make("images")
        chmod(folder.path, 0o755)
        let path = folder.appendingPathComponent("cache.img.lock.json").path
        let lock = ToolCacheLock(
            fingerprint: "f", contentKey: "k", image: .init(inode: 7, bytes: 64_000_000_000), builtAt: Date(timeIntervalSince1970: 1_000), checkedAt: Date(timeIntervalSince1970: 1_000),
            writer: .init(pid: 1, config: "/c.yml"), builder: .init(source: "golden", vm: "sand-tool-cache-x"), defaults: .init(value: "github"),
            tools: [.init(tool: .node, version: "24.23.0", pattern: "24.*", from: "defaults", url: "u", bytes: 1, sha256: "s", digestChecked: false)],
            removed: [], skipped: [], actions: .init(release: nil, removed: [], added: [], skipped: [])
        )
        try lock.write(to: path)
        #expect(ToolCacheLock.read(path) == .lock(lock))
        var info = stat()
        stat(folder.path, &info)
        #expect(info.st_mode & 0o777 == 0o755)
        #expect(ToolCacheLock.read(folder.appendingPathComponent("none").path) == .missing)
        try Data("{}".utf8).writeUnsynced(to: URL(fileURLWithPath: path))
        guard case .unreadable = ToolCacheLock.read(path) else {
            Issue.record("a file that is not a lock file must read as unreadable")
            return
        }
    }

    @Test func eachRubysHomebrewFormulasRoundTripAndALockFileWithoutThemStillLoads() throws {
        let path = try TemporaryFolders.make("images").appendingPathComponent("cache.img.lock.json").path
        let ruby = ToolCacheLock.Tool(tool: .ruby, version: "3.4.7", pattern: "3.4.*", from: "defaults", url: "u", bytes: 1, sha256: "s", digestChecked: true, homebrew: ["gmp", "libyaml", "openssl@4"])
        let lock = ToolCacheLock(
            fingerprint: "f", contentKey: "k", image: .init(inode: 7, bytes: 1), builtAt: Date(timeIntervalSince1970: 1_000), checkedAt: Date(timeIntervalSince1970: 1_000),
            writer: .init(pid: 1), builder: .init(source: "golden", vm: "sand-tool-cache-x"), defaults: .init(value: "github"),
            tools: [ruby], removed: [], skipped: [.init(what: "Ruby 3.2.11", reason: "needs Homebrew openssl@3, which this builder does not have")], actions: .init(release: nil, removed: [], added: [], skipped: [])
        )
        try lock.write(to: path)
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("\"homebrew\""))
        #expect(ToolCacheLock.read(path) == .lock(lock))

        // A lock file written before the field has no such key at all.
        let url = URL(fileURLWithPath: path)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var tools = try #require(json["tools"] as? [[String: Any]])
        tools[0]["homebrew"] = nil
        json["tools"] = tools
        try JSONSerialization.data(withJSONObject: json).writeUnsynced(to: url)
        guard case .lock(let older) = ToolCacheLock.read(path) else {
            Issue.record("a lock file without the Homebrew formulas must still load")
            return
        }
        #expect(older.tools.first?.version == "3.4.7")
        #expect(older.tools.first?.homebrew == nil)
        #expect(older.skipped == lock.skipped)
    }

    @Test func backoffGrowsToSixHours() {
        #expect([1, 2, 3, 4, 5, 9].map(ToolCacheAttempt.backoff(failures:)) == [600, 1_800, 3_600, 10_800, 21_600, 21_600])
    }
}
