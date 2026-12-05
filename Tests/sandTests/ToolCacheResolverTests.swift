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
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(image: nil)))

        #expect(plan.defaults.commit == GitHubToolData.commit)
        #expect(plan.defaults.toolset == "images/macos/toolsets/toolset-26.json")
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
        #expect(ToolCacheResolver.newestToolset(["toolset-14.json", "toolset-26.json", "toolset-xcode-27.json", "toolset-3a.json"]) == "toolset-26.json")
        #expect(ToolCacheResolver.newestToolset(["toolset-xcode-27.json"]) == nil)
    }

    @Test func aPinnedCommitReadsItsToolsetAndTheActionReleaseOfItsDate() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(image: nil, defaults: "github@\(GitHubToolData.pinned)")))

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
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(image: nil, defaults: "github@\(GitHubToolData.pinned)")))
        #expect(plan.release == nil)
        #expect(lines.all.contains { $0.contains("has no release from before") })
    }

    @Test func aCommitGitHubDoesNotKnowFails() async throws {
        let data = GitHubToolData()
        await #expect(throws: ToolCacheResolveError.notFound("actions/runner-images has no commit abcdef1")) {
            try await resolver(data).resolve(spec(.init(image: nil, defaults: "github@abcdef1")))
        }
    }

    @Test func aToolsetEntryWithoutAnArm64ListFails() async throws {
        let data = GitHubToolData(toolset: [["name": "Ruby", "arch": ["x64": ["versions": ["3.2.*"]]]]])
        await #expect(throws: ToolCacheResolveError.unusable("toolset-26.json at aaaaaaa has no arm64 list for Ruby")) {
            try await resolver(data).resolve(spec(.init(image: nil)))
        }
    }

    @Test func noneStartsEmptyAndReadsNothingOfGitHubsList() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(image: nil, defaults: "none", tools: .init(add: ["node": ["20.*"]]))))
        #expect(plan.tools.map(\.version) == ["20.19.0"])
        #expect(plan.release == nil)
        #expect(data.http.requested("https://api.github.com/repos/actions/runner-images").isEmpty)
    }

    // MARK: add and remove

    @Test func addComesOnTopAndRemoveIsAppliedToWhatResolved() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(image: nil, tools: .init(add: ["python": ["3.10.*", "3.12.*"]], remove: ["go": ["*"], "node": ["22.*"]]))))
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
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(image: nil, tools: .init(add: ["python": ["3.12.9"]]))))
        #expect(versions(plan, .python) == ["3.12.9"])
        let reason = "Python installs one patch per minor; 3.12.9 is kept for 3.12"
        #expect(plan.skipped.contains(.init(what: "Python 3.12.10", reason: reason)))
        #expect(lines.all.contains("[warning] tool cache build: left out Python 3.12.10: \(reason)"))
    }

    @Test func twoAddedPythonPatchesOfOneMinorKeepTheHighest() async throws {
        let data = GitHubToolData()
        let plan = try await resolver(data).resolve(spec(.init(image: nil, defaults: "none", tools: .init(add: ["python": ["3.12.9", "3.12.10", "3.10.*"]]))))
        #expect(versions(plan, .python) == ["3.10.11", "3.12.10"])
        #expect(plan.skipped.map(\.what) == ["Python 3.12.9"])
    }

    @Test func anAddedPatternThatMatchesNothingFailsTheResolve() async throws {
        let data = GitHubToolData()
        await #expect(throws: ToolCacheResolveError.notFound("tools.add Python 2.7.* matches no darwin/arm64 build GitHub publishes")) {
            try await resolver(data).resolve(spec(.init(image: nil, tools: .init(add: ["python": ["2.7.*"]]))))
        }
    }

    @Test func rubyTakesOnlyPlainRubyTagsAndKeepsTheirDigest() async throws {
        let builds = ToolCacheResolver.rubyBuilds([
            .init(tag_name: "ruby-3.5.0-preview1", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "ruby-3.5.0-preview1-darwin-arm64.tar.gz", browser_download_url: "u", digest: nil, size: nil)]),
            .init(tag_name: "jruby-10.0.0.0", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "jruby-10.0.0.0-darwin-arm64.tar.gz", browser_download_url: "u", digest: nil, size: nil)]),
            .init(tag_name: "ruby-3.4.7", draft: false, prerelease: false, published_at: nil, assets: [.init(name: "ruby-3.4.7-darwin-arm64.tar.gz", browser_download_url: "u", digest: "sha256:\(GitHubToolData.rubyDigest)", size: 4)]),
        ])
        #expect(builds.map(\.version) == ["3.4.7"])
        let plan = try await resolver(GitHubToolData()).resolve(spec(.init(image: nil, defaults: "none", tools: .init(add: ["ruby": ["3.4.*"]]))))
        #expect(plan.tools.first?.digest == GitHubToolData.rubyDigest)
        #expect(plan.tools.first?.url == "https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.7/ruby-3.4.7-darwin-arm64.tar.gz")
    }

    @Test func anActionReleaseWithoutADigestIsAWarning() async throws {
        let lines = Lines()
        let plan = try await resolver(GitHubToolData(actionDigest: false), lines: lines).resolve(spec(.init(image: nil)))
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
            .resolve(spec(.init(image: nil, defaults: "none", actions: .init(add: ["acme/private@v2"]))))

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
            .resolve(spec(.init(image: nil, defaults: "none", actions: .init(add: ["ruby/setup-ruby@v1"]))))

        #expect(plan.added.map(\.host) == ["https://api.github.com"])
        #expect(data.http.requested("https://api.tenant.ghe.com/repos/ruby/setup-ruby/commits/v1").count == 1)
        #expect(data.http.requested("https://api.github.com/repos/ruby/setup-ruby/commits/v1").first?.value(forHTTPHeaderField: "Authorization") == "Bearer dotcom-token")
    }

    @Test func anActionNoHostCanReadIsSkippedWithItsReasons() async throws {
        let data = GitHubToolData()
        let lines = Lines()
        let plan = try await resolver(data, lines: lines).resolve(spec(.init(image: nil, defaults: "none", actions: .init(add: ["acme/secret@v1"]))))
        #expect(plan.added.isEmpty)
        #expect(plan.skippedActions == [.init(what: "acme/secret@v1", reason: "github.com: HTTP 404")])
        #expect(lines.all.contains("[warning] tool cache build: skipped acme/secret@v1: github.com: HTTP 404"))
    }

    // MARK: Hosts and tokens

    @Test func noTokenGoesToRawOrDownloadHostsOrAlongARedirect() async throws {
        let data = GitHubToolData()
        data.http.redirect("https://api.github.com/repos/actions/runner-images/commits/main", to: "https://api.github.com/repositories/1/commits/main")
        data.http.answer("https://api.github.com/repositories/1/commits/main", text: GitHubToolData.commit)
        _ = try await resolver(data, dotComToken: "dotcom-token").resolve(spec(.init(image: nil)))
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
    }

    @Test func aReleaseDownloadFollowsToReleaseAssets() async throws {
        let http = FakeToolCacheHTTP()
        let start = GitHubToolData.downloadURL("node", "24.23.0")
        http.redirect(start, to: "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x")
        http.answer("https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x", text: "node")
        let file = try TemporaryFolders.make("dl").appendingPathComponent("node.tar.gz")
        _ = try await ToolCacheFetcher(http: http).download(URL(string: start)!, to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "node")
    }

    @Test func aManifestOutsideTheAllowedHostsIsRefused() async throws {
        var toolset = GitHubToolData.toolset
        toolset[1]["url"] = "https://example.com/node-manifest.json"
        let data = GitHubToolData(toolset: toolset)
        do {
            _ = try await resolver(data).resolve(spec(.init(image: nil)))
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
        let first = try await resolver(GitHubToolData()).resolve(spec(.init(image: nil)))
        let again = try await resolver(GitHubToolData()).resolve(spec(.init(image: nil)))
        #expect(first.contentKey == again.contentKey)
        let moved = GitHubToolData()
        moved.http.answer("https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", json: [
            ["version": "24.24.0", "files": [GitHubToolData.manifestFile("node", "24.24.0")]],
            ["version": "22.23.5", "files": [GitHubToolData.manifestFile("node", "22.23.5")]],
        ])
        let newer = try await resolver(moved).resolve(spec(.init(image: nil)))
        #expect(newer.contentKey != first.contentKey)
        #expect(newer.fingerprint == first.fingerprint)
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
        try Data("{}".utf8).write(to: URL(fileURLWithPath: path))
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
        try JSONSerialization.data(withJSONObject: json).write(to: url)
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
