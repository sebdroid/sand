import Foundation
import Synchronization
import Testing
@testable import sand

private final class PlanLines: Sendable {
    private let lines = Mutex<[String]>([])

    var all: [String] {
        lines.withLock { $0 }
    }

    func add(_ level: LogLevel, _ line: String) {
        lines.withLock { $0.append("[\(level)] \(line)") }
    }
}

/// GitHub's macOS toolsets as they differ by major today: toolset-14.json names Go 1.24 to 1.26 where 15 and 26 name
/// 1.25 to 1.27, and every one names Ruby 3.3 to 4.0. The minimums are what the release archives declare.
private enum PlanData {
    static let goVersions = ["1.27.4", "1.26.9", "1.25.12", "1.24.13"]
    static let rubyVersions = ["4.0.10", "3.4.7", "3.3.9"]
    static let minimums = [
        "node 24.23.0": "13.5", "node 22.23.5": "11.0",
        "go 1.24.13": "11.0", "go 1.25.12": "12.0", "go 1.26.9": "12.0", "go 1.27.4": "13.0",
        "ruby 4.0.10": "15.0", "ruby 3.4.7": "15.0", "ruby 3.3.9": "15.0",
    ]

    static func toolset(go: [String]) -> [[String: Any]] { [
        ["name": "Python", "url": "https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["arm64": ["versions": ["3.12.*"]]]],
        ["name": "Node", "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["arm64": ["versions": ["22.*", "24.*"]]]],
        ["name": "Go", "url": "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", "platform": "darwin",
         "arch": ["arm64": ["versions": go]]],
        ["name": "Ruby", "arch": ["arm64": ["versions": ["3.3.*", "3.4.*", "4.0.*"]]]],
    ] }

    @discardableResult
    static func answer(_ http: FakeToolCacheHTTP) -> GitHubToolData {
        let data = GitHubToolData(http: http)
        let folder = "https://raw.githubusercontent.com/actions/runner-images/\(GitHubToolData.commit)/images/macos/toolsets"
        http.answer("\(folder)/toolset-14.json", json: ["toolcache": toolset(go: ["1.24.*", "1.25.*", "1.26.*"])])
        for major in [15, 26] {
            http.answer("\(folder)/toolset-\(major).json", json: ["toolcache": toolset(go: ["1.25.*", "1.26.*", "1.27.*"])])
        }
        http.answer("https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json", json: goVersions.map {
            ["version": $0, "files": [GitHubToolData.manifestFile("go", $0)]]
        })
        answerRuby(http, versions: rubyVersions)
        for version in goVersions {
            http.answer(GitHubToolData.downloadURL("go", version), body: GitHubToolData.fileBody("go-\(version)-darwin-arm64.tar.gz"))
        }
        return data
    }

    static func answerRuby(_ http: FakeToolCacheHTTP, versions: [String]) {
        http.answer("https://api.github.com/repos/ruby/ruby-builder/releases?per_page=100&page=1", json: versions.map { version -> [String: Any] in
            let asset = "ruby-\(version)-darwin-arm64.tar.gz"
            return ["tag_name": "ruby-\(version)", "draft": false, "prerelease": false, "assets": [[
                "name": asset, "browser_download_url": "https://github.com/ruby/ruby-builder/releases/download/ruby-\(version)/\(asset)",
                "size": 4, "digest": "sha256:\(GitHubToolData.rubyDigest)",
            ]]]
        })
        for version in versions {
            http.answer("https://github.com/ruby/ruby-builder/releases/download/ruby-\(version)/ruby-\(version)-darwin-arm64.tar.gz", body: GitHubToolData.rubyBody)
        }
    }

    static func resolver(_ http: FakeToolCacheHTTP, lines: PlanLines = PlanLines()) -> ToolCacheResolver {
        ToolCacheResolver(fetcher: ToolCacheFetcher(http: http), log: { lines.add($0, $1) })
    }
}

private extension CycleRig {
    /// The rig's downloads and minimums widened to PlanData's versions.
    func planData() {
        PlanData.answer(data.http)
        minimums.update { table in
            for (key, minimum) in PlanData.minimums {
                let words = key.split(separator: " ")
                table["\(words[0])-\(words[1])-darwin-arm64.tar.gz"] = minimum
            }
        }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCachePlanTests {
    private func versions(_ plan: ToolCachePlan, _ tool: ToolCacheBuildSpec.Tool) -> [String] {
        plan.tools.filter { $0.tool == tool }.map(\.version)
    }

    // MARK: The union

    @Test func withMacOS14And15And26ServedGithubsUnionHoldsGo124To127AndRuby33To40() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)

        let plan = try await PlanData.resolver(http).resolve(spec(.init()), majors: [26, 14, 15], minimums: PlanData.minimums)

        #expect(plan.majors == [14, 15, 26])
        #expect(plan.toolsets == [14: "toolset-14.json", 15: "toolset-15.json", 26: "toolset-26.json"])
        #expect(versions(plan, .go) == ["1.24.13", "1.25.12", "1.26.9", "1.27.4"])
        #expect(versions(plan, .ruby) == ["3.3.9", "3.4.7", "4.0.10"])
        let go124 = try #require(plan.tools.first { $0.version == "1.24.13" })
        #expect(go124.calledForBy == [14] && go124.minimumOS == "11.0")
        let go127 = try #require(plan.tools.first { $0.version == "1.27.4" })
        #expect(go127.calledForBy == [15, 26] && go127.minimumOS == "13.0")
        #expect(plan.tools.first { $0.version == "4.0.10" }?.calledForBy == [15, 26])
        #expect(plan.tools.first { $0.tool == .python }?.minimumOS == "10.13")
        #expect(!plan.skipped.contains { $0.reason.hasPrefix("needs macOS") })
    }

    @Test func withOnlyMacOS14ServedRuby33To40AreRecordedSkipsWithTheirLine() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)
        let lines = PlanLines()

        let plan = try await PlanData.resolver(http, lines: lines).resolve(spec(.init()), majors: [14], minimums: PlanData.minimums)

        #expect(versions(plan, .ruby).isEmpty)
        #expect(versions(plan, .go) == ["1.24.13", "1.25.12", "1.26.9"])
        for version in PlanData.rubyVersions {
            #expect(plan.skipped.contains(.init(what: "Ruby \(version)", reason: "needs macOS 15.0, and the newest macOS served here is 14", minimumOS: "15.0")))
            #expect(lines.all.contains("[info] tool cache build: ruby \(version) needs macOS 15.0, and the newest macOS served here is 14"))
        }
        #expect(plan.toolsets == [14: "toolset-14.json"])
    }

    @Test func eachMajorReadsItsOwnToolsetTheNewestWhenNewerAndTheOldestWithAWarningWhenOlder() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)
        let lines = PlanLines()

        let plan = try await PlanData.resolver(http, lines: lines).resolve(spec(.init()), majors: [13, 27], minimums: PlanData.minimums)

        #expect(plan.toolsets == [13: "toolset-14.json", 27: "toolset-26.json"])
        #expect(lines.all.contains("[warning] tool cache build: GitHub's list has no toolset for macOS 13; toolset-14.json, the oldest, is used for it"))
        #expect(lines.all.contains("[info] tool cache build: GitHub's list at actions/runner-images@aaaaaaa (toolset-14.json, toolset-26.json)"))
        // macOS 13 runs Go 1.24 to 1.26 but not Ruby, which 27 runs.
        #expect(plan.tools.first { $0.version == "1.24.13" }?.calledForBy == [13])
        #expect(versions(plan, .ruby) == ["3.3.9", "3.4.7", "4.0.10"])
    }

    // MARK: What changes the image

    @Test func aNewlyServedMajorThatAddsNothingLeavesTheKeyAndOneThatAddsAVersionChangesIt() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)
        let resolver = PlanData.resolver(http)
        let tools = spec(.init(from: "none", tools: .init(add: ["node": ["24.*"], "ruby": ["3.4.*"]])))
        func key(_ majors: [Int]) async throws -> String {
            try await resolver.resolve(tools, majors: majors, minimums: PlanData.minimums).contentKey
        }

        #expect(try await key([15]) == key([15, 26]))
        // Ruby 3.4 needs macOS 15, so a Mac that served only 14 had it as a skip, and 15 adds it.
        #expect(try await key([14]) != key([14, 15]))

        let github = spec(.init())
        let fifteenAndTwentySix = try await resolver.resolve(github, majors: [15, 26], minimums: PlanData.minimums)
        let withFourteen = try await resolver.resolve(github, majors: [14, 15, 26], minimums: PlanData.minimums)
        #expect(fifteenAndTwentySix.contentKey != withFourteen.contentKey)
        let withTwentySeven = try await resolver.resolve(github, majors: [15, 26, 27], minimums: PlanData.minimums)
        #expect(fifteenAndTwentySix.contentKey == withTwentySeven.contentKey)
        #expect(fifteenAndTwentySix.fingerprint == withFourteen.fingerprint)
    }

    @Test func aServedMajorThatAddsVersionsRebuildsAndOneThatAddsNothingIsOnlyRecorded() async throws {
        let rig = try CycleRig()
        rig.planData()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the first build's host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        guard case .lock(let first) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        #expect(first.majors == [26])

        try rig.serve(.init(type: .local, image: nil, name: "next"), macOS: "27.0")
        try rig.serve(.init(type: .local, image: nil, name: "newest"), macOS: "28.0")
        let again = rig.builds()
        await again.start()
        #expect(await rig.phase(again) == .idle(nextCheck: Date(timeIntervalSince1970: 1_000_000 + 7 * 86_400)))
        guard case .lock(let recorded) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        #expect(recorded.majors == [26, 27, 28])
        #expect(recorded.builtAt == first.builtAt && recorded.contentKey == first.contentKey)
        #expect(rig.lines.count("\(rig.image): macOS 27 and 28 are now served, which adds nothing to it") == 1)

        // An image whose facts are gone, as after its refresh, drops nothing.
        try rig.serve(.init(type: .local, image: nil, name: "next"), macOS: nil)
        let unknown = rig.builds()
        await unknown.start()
        #expect(await rig.phase(unknown) == .idle(nextCheck: Date(timeIntervalSince1970: 1_000_000 + 7 * 86_400)))
        #expect(rig.lines.count("no longer served") == 0)

        try rig.serve(.init(type: .local, image: nil, name: "older"), macOS: "14.7.2")
        let third = rig.builds()
        await third.start()
        try await waitUntil("the rebuild's host work") { await rig.phase(third) == .ready }
        #expect(rig.lines.count("\(rig.image) is due: macOS 14 is now served") == 1)
        await third.cancelAll(reason: "the stop")
    }

    @Test func aNewVersionNoServedMacOSRunsIsRecordedAndBuildsNothing() async throws {
        let rig = try CycleRig()
        rig.planData()
        try rig.serve(rig.golden, macOS: "14.6")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the first build's host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        guard case .lock(var first) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        first.checkedAt = Date(timeIntervalSince1970: 1_000_000 - 8 * 86_400)
        try first.write(to: rig.files.lockFile)
        PlanData.answerRuby(rig.data.http, versions: ["4.0.11"] + PlanData.rubyVersions)
        rig.minimums.update { $0["ruby-4.0.11-darwin-arm64.tar.gz"] = "15.0" }

        let again = rig.builds()
        await again.start()
        try await waitUntil("the host work of the check") {
            if case .idle = await rig.phase(again) { return true }
            return false
        }

        guard case .lock(let kept) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        #expect(kept.builtAt == first.builtAt && kept.contentKey == first.contentKey && kept.image == first.image)
        #expect(kept.checkedAt == Date(timeIntervalSince1970: 1_000_000))
        #expect(kept.skipped.contains(.init(what: "Ruby 4.0.11", reason: "needs macOS 15.0, and the newest macOS served here is 14", minimumOS: "15.0")))
        #expect(rig.lines.count("\(rig.image) already holds what a build would install now, so it is not built again") == 1)
        #expect(rig.host.callCount("tart clone") == 1)
    }

    @Test func aChangeOfTheNewestMacOSAmongThoseThatCannotRunAVersionLeavesTheKey() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)
        let resolver = PlanData.resolver(http)

        let both = try await resolver.resolve(spec(.init()), majors: [13, 14], minimums: PlanData.minimums)
        let one = try await resolver.resolve(spec(.init()), majors: [13], minimums: PlanData.minimums)

        #expect(both.skipped.contains { $0.reason == "needs macOS 15.0, and the newest macOS served here is 14" })
        #expect(one.skipped.contains { $0.reason == "needs macOS 15.0, and the newest macOS served here is 13" })
        #expect(both.contentKey == one.contentKey)
    }

    @Test func aScriptCachesKeyFollowsTheMacOSItIsBuiltOn() async throws {
        let http = FakeToolCacheHTTP()
        PlanData.answer(http)
        let resolver = PlanData.resolver(http)
        func key(_ definition: Config.ToolCacheDefinition, _ majors: [Int]) async throws -> String {
            try await resolver.resolve(spec(definition), majors: majors, minimums: PlanData.minimums).contentKey
        }
        let script = Config.ToolCacheDefinition(from: "none", script: "make install")
        let both = Config.ToolCacheDefinition(from: "none", tools: .init(add: ["node": ["24.*"]]), script: "make install")

        #expect(try await key(script, [26]) != key(script, [14, 26]))
        #expect(try await key(script, [14, 26]) == key(script, [14, 15, 26]))
        #expect(try await key(both, [26]) == key(both, [14, 26]))
        #expect(try await key(both, [15]) != key(both, [15, 26]))
    }

    // MARK: The builder base

    @Test func theBuilderBaseIsTheNewestServedMajorForToolsAndTheOldestForOnlyAScript() async throws {
        let rig = try CycleRig()
        rig.planData()
        try rig.serve(.init(type: .local, image: nil, name: "older"), macOS: "15.6")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        #expect(await builds.baseSources(rig.image) == ["golden"])
        #expect(rig.lines.count("tool cache build: plan for macOS 15 and 26: ") == 1)
        #expect(rig.lines.count("; built on macOS 26") == 1)
        await builds.cancelAll(reason: "the stop")

        let script = try CycleRig(toolCache: .init(from: "none", script: "make install"))
        try script.serve(.init(type: .local, image: nil, name: "older"), macOS: "15.6")
        let scriptBuilds = script.builds()
        await scriptBuilds.start()
        try await waitUntil("the script cache's host work") { await script.phase(scriptBuilds) == .ready }
        #expect(await scriptBuilds.baseSources(script.image) == ["older"])
        #expect(script.lines.count("; built on macOS 15") == 1)
        await scriptBuilds.cancelAll(reason: "the stop")
    }

    @Test func aBaseMajorKnownOnlyFromTheLockFileIsNeverBuiltOnAnImageKnownToRunAnother() async throws {
        let rig = try CycleRig()
        rig.planData()
        try rig.serve(.init(type: .local, image: nil, name: "older"), macOS: "14.7")
        try rig.serve(rig.golden, macOS: nil)
        try await rig.built(fingerprint: "old", contentKey: "k", majors: [14, 26])
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }

        #expect(rig.lines.count("; built on macOS 26") == 1)
        #expect(await builds.baseSources(rig.image) == ["golden"])
        await builds.cancelAll(reason: "the stop")
    }

    @Test func basesWhoseFactsSayTheBuildersSudoWorksComeFirst() async throws {
        let rig = try CycleRig()
        let first = Config.VMSource(type: .local, image: nil, name: "first")
        let key = try rig.serve(first, macOS: "26.2")
        _ = rig.facts.update(key) { $0.sudo = false }
        rig.sources.set([first, rig.golden])
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }

        #expect(await builds.baseSources(rig.image) == ["golden", "first"])
        await builds.cancelAll(reason: "the stop")
    }

    @Test func theSchedulerBuildsOnARouteOfTheBaseMajorOnly() async throws {
        let rig = try CycleRig()
        rig.planData()
        try rig.serve(.init(type: .local, image: nil, name: "older"), macOS: "15.6")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let f = try await SchedulerFixture(yaml: """
            \(rig.hostCaches)
            runnerTypes:
              - name: macos-15
                vm: { source: { type: local, name: older }, toolCaches: [github] }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
              - name: macos-26
                vm: { source: { type: local, name: golden }, toolCaches: [github] }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            \(SchedulerFixture.defaultGitHub)
            """, toolCacheBuilds: builds)

        try await f.idle()
        try await waitUntil("the build") { FileManager.default.fileExists(atPath: rig.files.lockFile) }

        #expect(rig.lines.count("tool cache build: builder VM \(rig.builderVM) from golden in a free macOS slot") == 1)
        await f.scheduler.shutdown()
    }

    // MARK: The lock file and the guest

    @Test func theLockFileRecordsThePlatformMajorsToolsetsAndEachVersionsMinimumAndCallers() async throws {
        let rig = try CycleRig()
        let reads = Box(0)
        let lock = try await rig.build()

        #expect(lock.platform == "macos-arm64")
        #expect(lock.majors == [26])
        #expect(lock.toolsets == ["26": "toolset-26.json"])
        let node = try #require(lock.tools.first { $0.version == "24.23.0" })
        #expect(node.minimumOS == "13.5" && node.calledForBy == [26])
        #expect(lock.toolCache?.first { $0.entry == "node/24.23.0/arm64" } == .init(entry: "node/24.23.0/arm64", minimumOS: "13.5", madeBy: "tools"))
        #expect(lock.toolCache?.map(\.entry) == lock.tools.map { "\($0.tool.folder)/\($0.version)/arm64" })
        #expect(lock.toolCache?.first { $0.entry.hasPrefix("Python/") }?.minimumOS == "10.13")

        // The next build of the same versions reads no binary again.
        var environment = rig.environment()
        environment.readMinimum = { _, _ in
            reads.update { $0 += 1 }
            return "99.0"
        }
        let prepared = try await ToolCacheBuildCycle(target: rig.target, environment: environment).prepare(previous: lock)
        #expect(reads.get == 0)
        #expect(prepared.plan.tools.first { $0.version == "24.23.0" }?.minimumOS == "13.5")
        ToolCacheBuildCycle(target: rig.target, environment: environment).discard(prepared)
    }

    @Test func aBinaryWhoseMinimumCannotBeReadIsKeptWithoutOneAndSaidOnce() async throws {
        let rig = try CycleRig()
        rig.minimums.update { $0["go-1.27.4-darwin-arm64.tar.gz"] = nil }

        let lock = try await rig.build()

        #expect(lock.tools.first { $0.tool == .go }?.minimumOS == nil)
        #expect(lock.toolCache?.first { $0.entry == "go/1.27.4/arm64" }?.minimumOS == nil)
        #expect(rig.lines.count("tool cache build: cannot read the minimum macOS of Go 1.27.4 (no binary); every guest links it") == 1)
    }

    @Test func theGuestGetsEachEntryWithItsMinimumFromTheLockFile() async throws {
        let rig = try CycleRig()
        let lock = try await rig.build()
        let stamp = try #require(ToolCacheDisk.stamp(of: rig.image))

        let built = Config.ToolCache.built(rig.image)
        let cache = ToolCacheDisk.guestCache(built, lock: ToolCacheDisk.lock(of: built, image: rig.image, stamp: stamp), platform: .macOS)

        #expect(cache.entries?.contains("node/24.23.0/arm64@13.5") == true)
        #expect(cache.entries?.contains("Ruby/3.4.7/arm64@15.0") == true)
        #expect(cache.entries?.count == lock.toolCache?.count)
    }

    @Test func aBuildNeedsTheMacOSVersionOfAServedImage() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        let failure = await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.cycle().prepare(previous: nil)
        }
        #expect(failure?.step == "facts")
        #expect(failure?.reason == "sand has not read the macOS version of any served image that takes github yet; it reads it the first time a VM boots from one, and sand run then builds this cache when the Mac is idle, so nothing needs fixing")
        #expect(rig.data.http.requests.isEmpty)
    }

    // MARK: Names and folders

    @Test func theImagesStemIsMacOSArm64AndItsDownloadsAreOneFolderPerCache() async throws {
        let root = try TemporaryFolders.make("tool-cache").path
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(root) } }
            toolCaches:
              legacy: { tools: { add: { node: ["24.*"] } } }
            runnerTypes:
              - name: mac
                vm: { source: { type: local, name: golden }, guest: macos, toolCaches: [github, legacy] }
            \(SchedulerFixture.defaultGitHub)
            """).path)
        let images = try #require(config.resolvedRunnerTypes.first?.vm?.resolvedToolCaches.map(\.image))
        #expect(images == ["\(root)/github/macos-arm64.img", "\(root)/legacy/macos-arm64.img"])
        #expect(ToolCacheFiles(image: images[1]).downloads.path == "\(root)/legacy/downloads")

        let rig = try CycleRig()
        try FileManager.default.createDirectory(at: rig.files.oldDownloads, withIntermediateDirectories: true)
        let prepared = try await rig.cycle().prepare(previous: nil)
        #expect(!FileManager.default.fileExists(atPath: rig.files.oldDownloads.path))
        #expect(prepared.verified.values.allSatisfy { $0.path.hasPrefix(rig.files.folder.appendingPathComponent("downloads").path + "/") })
        rig.cycle().discard(prepared)
    }

    @Test func downloadsAnEarlierSandKeptBesideTheImageMoveAndAreNotDownloadedAgain() async throws {
        let rig = try CycleRig()
        let first = try await rig.cycle().prepare(previous: nil)
        rig.cycle().discard(first)
        try FileManager.default.moveItem(at: rig.files.downloads, to: rig.files.oldDownloads)
        let requests = rig.data.http.requests.count

        let again = try await rig.cycle().prepare(previous: nil)

        #expect(!FileManager.default.fileExists(atPath: rig.files.oldDownloads.path))
        let reused = again.verified.values.allSatisfy { $0.reused }
        #expect(reused)
        #expect(!rig.data.http.requests.dropFirst(requests).contains { request in first.items.contains { $0.url == request.url?.absoluteString } })
        #expect(rig.lines.count("moved the downloads an earlier sand kept in \(rig.files.oldDownloads.path)") == 1)
        rig.cycle().discard(again)
    }

    // MARK: Facts boots

    @Test func aFactsBootRunsBeforeAFirstBuildInAFreeSlot() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=26.1\nsudo=yes\n") }
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .due("missing"))
        #expect(await builds.factsWanted.map(\.resolvedSource) == ["golden"])
        let f = try await SchedulerFixture(yaml: """
            \(rig.hostCaches)
            runnerTypes:
              - name: macos-27
                vm: { source: { type: local, name: golden }, toolCaches: [github] }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }
            \(SchedulerFixture.defaultGitHub)
            """, toolCacheBuilds: builds)

        await f.scheduler.tick()
        try await waitUntil("the system check boot and then the host work") { await rig.phase(builds) == .ready }
        #expect(rig.host.callCount("tart clone") == 1)
        try await f.idle()
        try await waitUntil("the build") { FileManager.default.fileExists(atPath: rig.files.lockFile) }

        let facts = ImageFactsBoot.vmName(rig.golden)
        let runs = rig.host.tartRunArguments
        let factsRun = try #require(runs.firstIndex { $0.contains(facts) })
        let builderRun = try #require(runs.firstIndex { $0.contains(rig.builderVM) })
        #expect(factsRun < builderRun && runs.count == 2)
        #expect(!rig.host.isListed(facts))
        #expect(rig.lines.count("system check boot of image golden: macOS 26.1, sudo yes (") == 1)
        await f.scheduler.shutdown()
    }

    @Test func aFirstBuildStartsOnceAVMsOwnBootFindsOutTheFactsItWaitedFor() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        let builds = rig.builds(factsPoll: 0.01)
        await builds.start()
        #expect(await builds.factsWanted.map(\.resolvedSource) == ["golden"])
        #expect(await rig.phase(builds) == .due("missing"))

        try rig.serve(rig.golden, macOS: "26.1")

        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        #expect(rig.host.callCount("tart clone") == 0)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aFirstBuildWaitsAnHourAtMostForTheFactsOfAnImageNoFactsBootReaches() async throws {
        let rig = try CycleRig()
        try rig.serve(.init(type: .local, image: nil, name: "unpulled"), macOS: nil)
        let clock = Box(Date(timeIntervalSince1970: 1_000_000))
        let builds = rig.builds(factsPoll: 0.01, now: { clock.get })
        await builds.start()
        #expect(await builds.factsWanted.map(\.resolvedSource) == ["unpulled"])
        #expect(await rig.phase(builds) == .due("missing"))

        clock.set(Date(timeIntervalSince1970: 1_000_000 + ToolCacheBuilds.factsRetry))

        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        #expect(await builds.factsWanted.isEmpty)
        #expect(rig.lines.count("tool cache build: plan for macOS 26: ") == 1)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aFirstBuildWaitsWhileNoImageItServesHasKnownFacts() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        var target = rig.target
        target.warmSources = ["golden"]
        let builds = rig.builds(factsPoll: 0.01, target: target)
        await builds.start()

        #expect(await builds.factsWanted.isEmpty)
        #expect(await rig.phase(builds) == .due("missing"))
        try rig.serve(rig.golden, macOS: "26.1")
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func targetsTellWarmOnlyAndImplicitImagesApartAndTheDefaultLeavesOutImagesThatRefuseIt() throws {
        let rig = try CycleRig()
        func vm(_ name: String, listed: [String]?) -> Config.VM {
            Config.VM(
                source: .init(type: .local, image: nil, name: name), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                guest: "macos", toolCaches: listed, resolvedToolCaches: [.built(rig.image)]
            )
        }
        let targets = ToolCacheBuilds.targets(
            vms: [(vm("golden", listed: nil), nil), (vm("listed", listed: ["github"]), nil), (vm("nosudo", listed: nil), nil)],
            warm: [(vm("warm", listed: nil), nil), (vm("golden", listed: nil), nil)],
            guest: { _ in .macos }, token: { _ in nil }
        )
        let target = try #require(targets.first)
        #expect(target.sources.map(\.resolvedSource) == ["golden", "listed", "nosudo", "warm"])
        #expect(target.warmSources == ["warm"])
        #expect(target.implicitSources == ["golden", "nosudo", "warm"])

        _ = rig.facts.update(try rig.serve(.init(type: .local, image: nil, name: "nosudo"), macOS: "26.1")) { $0.sudo = false }
        _ = rig.facts.update(try rig.serve(.init(type: .local, image: nil, name: "listed"), macOS: "15.6")) { $0.sudo = false }
        try rig.serve(.init(type: .local, image: nil, name: "warm"), macOS: nil)
        let served = target.majors(facts: rig.facts, detector: GuestOSDetector(tartHome: rig.tartHome))
        #expect(served.map(\.source.resolvedSource) == ["golden", "listed", "warm"])
        #expect(target.servedMajors(facts: rig.facts, detector: GuestOSDetector(tartHome: rig.tartHome), recorded: []) == [15, 26])
    }

    @Test func aFactsBootVMAStoppedSandLeftIsRemovedAtStartAndOneAnotherSandHoldsIsNot() async throws {
        let rig = try CycleRig()
        let left = ImageFactsBoot.vmName(.init(type: .local, image: nil, name: "left"))
        let held = ImageFactsBoot.vmName(rig.golden)
        rig.host.place(left, running: true)
        rig.host.place(held, running: true)
        let lock = try #require(ImageFactsBootLock.acquire(root: rig.root, vm: held))
        let environment = rig.environment()

        await ToolCacheLeftovers(root: rig.root, tart: environment.tart, attachment: .flockOnly, logger: environment.logger).cleanAll(listed: nil)

        #expect(!rig.host.isListed(left))
        #expect(rig.host.isListed(held))
        #expect(rig.lines.count("tool cache build: removed the system check boot VM \(left), which a stopped sand left") == 1)
        #expect(await ImageFactsBoot(environment: environment, root: rig.root).run(base: rig.base) == nil)
        #expect(rig.host.callCount("tart clone") == 0)
        lock.release()
    }

    @Test func aFactsBootsCloneIsDeletedAfterItAlsoWhenSSHFails() async throws {
        let rig = try CycleRig()
        try rig.serve(rig.golden, macOS: nil)
        rig.host.onExec("os=%s") { _ in succeeded("os=Darwin\nversion=14.6.1\nsudo=no\n") }
        let boot = ImageFactsBoot(environment: rig.environment(), root: rig.root)
        let vm = ImageFactsBoot.vmName(rig.golden)

        let facts = await boot.run(base: rig.base)

        #expect(facts?.macOS == "14.6.1" && facts?.sudo == false)
        #expect(rig.host.callCount("tart clone") == 1 && !rig.host.isListed(vm))
        #expect(rig.lines.count("system check boot of image golden: macOS 14.6.1, sudo no (") == 1)
        let run = try #require(rig.host.runArguments(vm))
        #expect(!run.contains("--dir") && !run.contains("--disk"))

        let failing = try CycleRig()
        try failing.serve(failing.golden, macOS: nil)
        failing.host.onExec("true") { _ in throw ProcessRunnerError.failed(exitCode: 255, stdout: "", stderr: "Connection refused", command: ["ssh"]) }
        var base = failing.base
        base = Config.RunnerConfig(
            name: base.name,
            vm: Config.VM(source: base.vm.source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .init(user: "admin", password: "admin", port: 22, connectMaxRetries: 2, verify: .off), guest: "macos", toolCaches: []),
            provisioner: base.provisioner, preRun: nil, postRun: nil, stopAfter: nil, healthCheck: nil
        )

        #expect(await ImageFactsBoot(environment: failing.environment(), root: failing.root).run(base: base) == nil)

        #expect(failing.host.callCount("tart clone") == 1 && !failing.host.isListed(vm))
        #expect(failing.lines.count("system check boot of image golden failed: SSH to the VM did not answer (") == 1)
    }
}
