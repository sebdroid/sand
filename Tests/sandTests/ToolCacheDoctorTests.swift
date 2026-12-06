import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheDoctorTests {
    private func report(_ rig: CycleRig, caches: String = "{}", token: String? = nil) throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(rig.toolsRoot)\(token.map { ", dotComTokenPath: \($0)" } ?? "") } }
            toolCaches: { github: \(caches) }
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, toolCaches: [github] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path)
        let doctor = ToolCacheDoctor(disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1_000_000_000_000 })
        return doctor.report(config)
    }

    // A build keeps the larger of its own 10 GB and host.disk.reserve free beside what it writes.
    @Test func theRoomABuildNeedsCountsHostDiskReserveWhenItIsLarger() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k")
        guard case .lock(var lock) = ToolCacheLock.read(rig.files.lockFile) else {
            throw CancellationError()
        }
        lock.sizes = .init(hostedtoolcache: 5_000_000, frameworks: 0, actionarchivecache: 0)
        try lock.write(to: rig.files.lockFile)
        let config = try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, toolCaches: [github] }
                provisioner: { type: script, config: { run: ./job.sh } }
            """).path)
        func issues(reserve: Int64) -> [String] {
            ToolCacheDoctor(
                disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(),
                capacity: { _ in 20_000_000_000 }, diskReserve: reserve
            ).report(config).issues.map(\.message).filter { $0.contains("free, less than") }
        }
        #expect(issues(reserve: 5_000_000_000).isEmpty)
        #expect(issues(reserve: 20_000_000_000) == ["tool cache image \(rig.image): its volume has 20.0 GB free, less than the last build used plus host.disk.reserve 20.0 GB (25.1 GB); the next build may fail for space."])
    }

    // With only warm runners served, no job holds a build back.
    @Test func anImageNotBuiltYetSaysWhenItWillBe() throws {
        let rig = try CycleRig()
        #expect(try report(rig).lines == ["tool cache image \(rig.image): \(ToolCacheDoctor.notBuiltYet(onDemand: false))"])
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: false) == "not built yet; sand builds it once, for 5 minutes in a row, a macOS slot is free of VMs and of what warm runners are owed, no macOS VM is coming up and no other build or facts boot runs; or now with sand prepare while sand is stopped")
    }

    @Test func aBuiltImageSaysWhatIsOnItAndWhenItIsCheckedNext() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k")
        guard case .lock(var lock) = ToolCacheLock.read(rig.files.lockFile) else {
            throw CancellationError()
        }
        lock.defaults = .init(value: "github", repository: "actions/runner-images", commit: GitHubToolData.commit)
        lock.toolsets = ["26": "toolset-26.json"]
        lock.actions.archives = 7
        lock.actions.removed = ["github_codeql-action"]
        lock.actions.skipped = [.init(what: "acme/secret@v1", reason: "github.com: HTTP 404")]
        lock.majors = nil
        try lock.write(to: rig.files.lockFile)
        #expect(try report(rig).lines == [
            "tool cache image \(rig.image): built 1970-01-12T13:46:40Z from actions/runner-images@aaaaaaa (toolset-26.json): Node 24.23.0; action archives v1.0.60 (7 archives, 1 removed, 1 skipped); next refresh check 1970-01-19T13:46:40Z",
        ])
    }

    @Test func aBuiltImageNamesTheMacOSVersionsItWasMadeForAndTheirToolsets() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k", majors: [14, 26])
        guard case .lock(var lock) = ToolCacheLock.read(rig.files.lockFile) else {
            throw CancellationError()
        }
        lock.defaults = .init(value: "github", repository: "actions/runner-images", commit: GitHubToolData.commit)
        lock.toolsets = ["26": "toolset-26.json", "14": "toolset-14.json", "27": "toolset-26.json"]
        try lock.write(to: rig.files.lockFile)
        #expect(try report(rig).lines.first?.hasPrefix("tool cache image \(rig.image): built 1970-01-12T13:46:40Z from actions/runner-images@aaaaaaa (toolset-14.json, toolset-26.json) for macOS 14 and 26: Node 24.23.0;") == true)
    }

    @Test func aBuiltImageSaysPerServedImageWhichEntriesItsGuestsLeaveOut() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k", majors: [14, 26])
        guard case .lock(var lock) = ToolCacheLock.read(rig.files.lockFile) else {
            throw CancellationError()
        }
        lock.toolCache = [
            .init(entry: "node/24.23.0/arm64", minimumOS: "13.5", madeBy: "tools"),
            .init(entry: "Ruby/3.4.7/arm64", minimumOS: "15.0", madeBy: "tools"),
            .init(entry: "go/1.27.4/arm64", minimumOS: "14.7", madeBy: "tools"),
        ]
        try lock.write(to: rig.files.lockFile)
        let facts = ImageFactsStore.standard(stateDirectory: rig.root.deletingLastPathComponent())
        let key = try #require(ImageFactsStore.key(for: rig.golden, detector: GuestOSDetector(tartHome: rig.tartHome)))
        _ = facts.update(key) { $0.macOS = "14.6" }

        #expect(try report(rig).lines.last == "tool cache image \(rig.image): VMs of image golden (macOS 14.6) leave out Ruby 3.4.7 (needs 15.0), go 1.27.4 (needs 14.7)")
        _ = facts.update(key) { $0.macOS = "26.1" }
        #expect(try report(rig).lines.count == 1)
    }

    @Test func anImageWithoutALockFileIsTheOperatorsAndAChangedConfigRebuilds() async throws {
        let rig = try CycleRig()
        try Data("hand made".utf8).write(to: URL(fileURLWithPath: rig.image))
        #expect(try report(rig).lines == ["tool cache image \(rig.image): was not built by sand (no lock file); sand uses it as it is and never replaces it"])
        try await rig.built(fingerprint: "old", contentKey: "k")
        #expect(try report(rig).lines == ["tool cache image \(rig.image): the config changed since the last build; sand rebuilds it"])
    }

    @Test func aRunningBuildIsReadWithoutTakingItsGuard() throws {
        let rig = try CycleRig()
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image, now: Date(timeIntervalSince1970: 1_000)) else {
            throw CancellationError()
        }
        defer { held.release() }
        held.builderStarts()
        #expect(try report(rig).lines == ["tool cache image \(rig.image): a build is running in pid \(getpid()) (builder VM \(rig.builderVM), started 1970-01-01T00:16:40Z)"])
        guard case .busy = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("the guard must still be held by the build")
            return
        }
    }

    // sand run holds the guard from the downloads on, also while the build waits for an idle moment: that is no build
    // that runs, and the image is still not built.
    @Test func aGuardHeldBeforeTheBuilderStartsIsNoBuildThatRuns() throws {
        let rig = try CycleRig()
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image, now: Date(timeIntervalSince1970: 1_000)) else {
            throw CancellationError()
        }
        defer { held.release() }
        #expect(try report(rig).lines == [
            "tool cache image \(rig.image): pid \(getpid()) holds it since 1970-01-01T00:16:40Z for a build whose builder has not started: it fetches what to install, or waits for an idle moment with a free macOS slot",
            "tool cache image \(rig.image): \(ToolCacheDoctor.notBuiltYet(onDemand: false))",
        ])
    }

    @Test func aLastFailureAtTheEmptyImageGivesTheCommandForATemplate() throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "empty image",
                             reason: "diskutil image create failed (exit status 1)", failures: 1, retryAt: Date(timeIntervalSince1970: 600)).write(rig.directory)
        let lines = try report(rig).lines
        #expect(lines.last == "tool cache image \(rig.image): last build failed at empty image at 1970-01-01T00:00:00Z: diskutil image create failed (exit status 1); next try at 1970-01-01T00:10:00Z; make the empty image once with: \(ToolCacheImageMaker.templateCommand(rig.files, name: "github")); sand then clones it and never runs diskutil")
    }

    @Test func whatAStoppedBuildLeftIsNamed() throws {
        let rig = try CycleRig()
        try Data("half".utf8).write(to: URL(fileURLWithPath: rig.files.newImage("x")))
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): a stopped build left \(rig.files.stem).new-x.img; the next start removes them")
    }

    @Test func aBuildStoppedPartWayIsNamedAsOneTheNextBuildPicksUp() throws {
        let rig = try CycleRig()
        let newImage = rig.files.newImage("x")
        try Data().write(to: URL(fileURLWithPath: newImage))
        try Data().write(to: URL(fileURLWithPath: rig.files.newImage("y")))
        let record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: newImage, stepsDone: ["prepare", "tool 1", "tool 2"], stepRunning: "tool 3", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        try record.write(to: rig.files.buildRecord)
        #expect(try report(rig).lines.suffix(2) == [
            "tool cache image \(rig.image): a build stopped part way at tool 3 left \(rig.files.stem).new-x.img with 2 steps done; the next build picks it up from its build record",
            "tool cache image \(rig.image): a stopped build left \(rig.files.stem).new-y.img; the next start removes them",
        ])
        var other = record
        other.fingerprint = "another config"
        try other.write(to: rig.files.buildRecord)
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): a stopped build left \(rig.files.stem).build.json, \(rig.files.stem).new-x.img, \(rig.files.stem).new-y.img; the next start removes them")
    }

    // A drain to stop or a stop leaves the builder suspended with its share, which the next start resumes.
    /// A build record of a builder left suspended at tool 2, with its share and its saved state.
    @discardableResult
    private func leaveSuspended(_ rig: CycleRig) throws -> (share: URL, state: URL) {
        let newImage = rig.files.newImage("x")
        try Data().write(to: URL(fileURLWithPath: newImage))
        let share = rig.files.folder.appendingPathComponent("\(rig.files.stem).share-x")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        var record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: newImage, stepsDone: ["prepare", "tool 1"], stepRunning: "tool 2", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        record.suspended = true
        record.suspendedAt = Date(timeIntervalSince1970: 3_600)
        record.suspends = 2
        record.suspendedSeconds = 5_400
        record.share = share.path
        try record.write(to: rig.files.buildRecord)
        let state = ToolCacheSuspension.Order.stateFile(tartHome: rig.tartHome, vm: rig.builderVM)
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: state)
        return (share, state)
    }

    @Test func aBuilderLeftSuspendedIsNamedAndItsShareIsNotLeftover() throws {
        let rig = try CycleRig()
        let (share, state) = try leaveSuspended(rig)
        #expect(rig.files.isShare(share.lastPathComponent))

        #expect(try report(rig).lines.last == "tool cache image \(rig.image): the builder \(rig.builderVM) is suspended at tool 2 since 1970-01-01T01:00:00Z (2 suspends, 1h 30m suspended in all), with \(rig.files.stem).new-x.img and its saved state on disk; the next start resumes it")

        // Without its saved state the builder is booted afresh, and the share goes.
        try FileManager.default.removeItem(at: state)
        #expect(try report(rig).lines.suffix(2) == [
            "tool cache image \(rig.image): a build stopped part way at tool 2 left \(rig.files.stem).new-x.img with 1 steps done; the next build picks it up from its build record",
            "tool cache image \(rig.image): a stopped build left \(share.lastPathComponent); the next start removes them",
        ])
    }

    @Test func aSuspendedBuilderOfACacheWithAScriptSaysABuildThatCannotBeResumedStartsAgain() throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        try leaveSuspended(rig)

        #expect(try report(rig, caches: "{ script: make tools }").lines.last == "tool cache image \(rig.image): the builder \(rig.builderVM) is suspended at tool 2 since 1970-01-01T01:00:00Z (2 suspends, 1h 30m suspended in all), with \(rig.files.stem).new-x.img and its saved state on disk; the next start resumes it; a build that cannot be resumed starts again from an empty image, because github has a script, and sand cannot know what it had half written")
    }

    @Test func aRunningBuildWhoseBuilderIsSuspendedSaysSo() throws {
        let rig = try CycleRig()
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        defer { held.release() }
        held.builderStarts()
        var record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: rig.files.newImage("x"), startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        record.suspended = true
        record.suspendedAt = Date(timeIntervalSince1970: 3_600)
        try record.write(to: rig.files.buildRecord)

        #expect(try report(rig).lines.contains { $0.hasPrefix("tool cache image \(rig.image): a build is running in pid \(getpid()) (builder VM \(rig.builderVM), started ") && $0.hasSuffix(", suspended since 1970-01-01T01:00:00Z)") })
    }

    @Test func aRunningBuildPastItsFirstBuilderNamesTheSealingBuilder() throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            throw CancellationError()
        }
        defer { held.release() }
        held.builderStarts()
        var record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: rig.files.newImage("x"), startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        record.sealerVM = rig.sealerVM
        try record.write(to: rig.files.buildRecord)

        #expect(try report(rig, caches: "{ script: make tools }").lines.contains { $0.hasPrefix("tool cache image \(rig.image): a build is running in pid \(getpid()) (sealing builder VM \(rig.sealerVM), started ") })
    }

    @Test func aStoppedBuildOfACacheWithAScriptIsNamedAsOneThatStartsAgain() throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        let newImage = rig.files.newImage("x")
        try Data().write(to: URL(fileURLWithPath: newImage))
        let record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: newImage, stepsDone: ["prepare", "tool 1"], stepRunning: "script", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
        )
        try record.write(to: rig.files.buildRecord)
        #expect(try report(rig, caches: "{ script: make tools }").lines.last == "tool cache image \(rig.image): a build stopped part way at script left \(rig.files.stem).new-x.img; the next build starts again from an empty image, because github has a script, and sand cannot know what it had half written, and keeps the downloads")
    }

    @Test func aBuildStoppedBetweenItsTwoBuildersIsNamedAsOneThatIsSealedNext() throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        let newImage = rig.files.newImage("x")
        try Data().write(to: URL(fileURLWithPath: newImage))
        var record = ToolCacheBuildRecord(
            fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
            newImage: newImage, stepsDone: ["prepare", "tool 1", "script"], stepRunning: "actions", startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1,
            buildTimeout: 5_400
        )
        record.sealerVM = rig.sealerVM
        try record.write(to: rig.files.buildRecord)
        #expect(try report(rig, caches: "{ script: make tools }").lines.last == "tool cache image \(rig.image): a build stopped part way at actions left \(rig.files.stem).new-x.img after the builder that ran the script ended; the next build seals it in a fresh builder without running the script again")
    }

    // A stop for a step that held a connection comes again whenever a job arrives during that step.
    @Test func aBuildStoppedForAConnectionTheStepHeldPointsAtSandPrepare() throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(
            image: rig.image, state: .cancelled, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "script",
            reason: "the script step still held a network connection 1m after sand first had to refuse to suspend it", hint: ToolCacheBuildCycle.prepareHint
        ).write(rig.directory)
        #expect(try report(rig, caches: "{ script: make tools }").lines.last == "tool cache image \(rig.image): the last build was stopped part way at script at 1970-01-01T00:00:00Z: the script step still held a network connection 1m after sand first had to refuse to suspend it; to build it with no job in the way, run sand prepare while sand is stopped")
    }

    @Test func aTokenFileOthersCanReadIsAWarning() throws {
        let rig = try CycleRig()
        let token = try writeTempFile(contents: "ghp_x")
        chmod(token.path, 0o644)
        let issues = try report(rig, token: token.path).issues
        #expect(issues.map(\.message) == ["host.caches.dotComTokenPath \(token.path) can be read by group or others (mode 644); chmod 600 it."])
        chmod(token.path, 0o600)
        #expect(try report(rig, token: token.path).issues.isEmpty)
    }

    // The build checks a template the same way before it clones it, so doctor says so before a build fails on it.
    @Test func aTemplateThatIsNoEmptyImageIsAWarningWithTheCommand() throws {
        let rig = try CycleRig()
        try Data(count: 4_096).write(to: URL(fileURLWithPath: rig.files.template))
        let problem = try #require(ToolCacheImageMaker.problem(rig.files.template))
        #expect(try report(rig).issues.map(\.message) == [
            "tool cache image \(rig.image): the template is not an empty image sand can use: \(problem), so every build fails at the empty image; delete it and make it again with: \(ToolCacheImageMaker.templateCommand(rig.files, name: "github"))",
        ])
        try FileManager.default.removeItem(atPath: rig.files.template)
        #expect(try report(rig).issues.isEmpty)
    }

    // ToolCacheDisk's own doctor line covers a hand-made image, so the builder's report leaves it out.
    @Test func aHandMadeImageGetsNoBuilderLine() throws {
        let rig = try CycleRig()
        #expect(try report(rig, caches: "{ image: \(rig.image) }").lines == [])
    }

    // Built images moved from one image in the tools folder to a folder per cache. sand neither uses nor deletes what
    // no cache owns, so doctor names it.
    @Test func whatNoCacheOwnsIsListed() throws {
        let tools = try TemporaryFolders.make("tools")
        let oldDefault = try TemporaryFolders.make("old-default")
        for folder in ["github", "Legacy", "gone"] {
            try FileManager.default.createDirectory(at: tools.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in [".DS_Store", "macos-arm64.img"] {
            try Data().write(to: tools.appendingPathComponent(file))
        }
        for file in ["macos-arm64.img", "macos-arm64.lock.json", "notes.txt"] {
            try Data().write(to: oldDefault.appendingPathComponent(file))
        }
        try FileManager.default.createDirectory(at: oldDefault.appendingPathComponent("macos-arm64.downloads"), withIntermediateDirectories: true)
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(tools.path) } }
            toolCaches: { legacy: { tools: { add: { node: ["20.*"] } } } }
            runnerTypes: []
            """, suffix: ".yml").path)
        let line = { (path: String) in "tool caches: \(path) belongs to no tool cache in this config; sand neither uses nor deletes it" }

        #expect(ToolCacheDoctor.unownedLines(config, oldDefaultRoot: oldDefault.path) == [
            line(tools.appendingPathComponent("gone").path),
            line(tools.appendingPathComponent("macos-arm64.img").path),
            line(oldDefault.appendingPathComponent("macos-arm64.downloads").path),
            line(oldDefault.appendingPathComponent("macos-arm64.img").path),
            line(oldDefault.appendingPathComponent("macos-arm64.lock.json").path),
        ])
        #expect(ToolCacheDoctor.unownedLines(config, oldDefaultRoot: tools.path) == [
            line(tools.appendingPathComponent("gone").path),
            line(tools.appendingPathComponent("macos-arm64.img").path),
        ])
    }
}
