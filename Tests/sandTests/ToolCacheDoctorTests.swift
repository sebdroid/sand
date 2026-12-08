import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheDoctorTests {
    private static let host = HostFacts(physicalMb: 65_536, cores: 16)

    private func report(_ rig: CycleRig, caches: String = "{}", token: String? = nil) throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(rig.toolsRoot)\(token.map { ", dotComTokenPath: \($0)" } ?? "") } }
            toolCaches: { github: \(caches) }
            runnerTypes:
              - { name: box, vm: { source: { type: local, name: golden }, toolCaches: [github] } }
            script:
              - { name: slot, runnerType: box, run: ./job.sh }
            """).path)
        let doctor = ToolCacheDoctor(
            disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1_000_000_000_000 },
            host: Self.host
        )
        return doctor.report(config)
    }

    // A build keeps the larger of its own 10 GB and host.disk.reserve free beside what the volume holds.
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
            runnerTypes:
              - { name: box, vm: { source: { type: local, name: golden }, toolCaches: [github] } }
            script:
              - { name: slot, runnerType: box, run: ./job.sh }
            """).path)
        func issues(reserve: Int64) -> [String] {
            ToolCacheDoctor(
                disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome)), stateDirectory: rig.root.deletingLastPathComponent(),
                capacity: { _ in 20_000_000_000 }, diskReserve: reserve, host: Self.host
            ).report(config).issues.map(\.message).filter { $0.contains("free, less than") }
        }
        #expect(issues(reserve: 5_000_000_000).isEmpty)
        #expect(issues(reserve: 20_000_000_000) == ["tool cache image \(rig.image): its volume has 20.0 GB free, less than the last build used plus host.disk.reserve 20.0 GB (25.1 GB); the next build may fail for space."])

        lock.sizes = .init(hostedtoolcache: 0, frameworks: 0, actionarchivecache: 0, volume: 5_000_000)
        try lock.write(to: rig.files.lockFile)
        #expect(issues(reserve: 20_000_000_000) == ["tool cache image \(rig.image): its volume has 20.0 GB free, less than the last build used plus host.disk.reserve 20.0 GB (25.1 GB); the next build may fail for space."])
    }

    // With only warm runners served, no job holds a build back.
    @Test func anImageNotBuiltYetSaysWhenItWillBe() throws {
        let rig = try CycleRig()
        #expect(try report(rig).lines == ["tool cache image \(rig.image): \(ToolCacheDoctor.notBuiltYet(onDemand: false))"])
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: false) == "not built yet; sand builds it once, for 5 minutes in a row, a macOS slot is free of VMs and of what warm runners are owed, no macOS VM is coming up and no other build or system check boot runs; or now with sand prepare while sand is stopped")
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
        try Data("hand made".utf8).writeUnsynced(to: URL(fileURLWithPath: rig.image))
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
                             reason: "diskutil image create failed (exit status 1)", failures: 1, retryAt: Date(timeIntervalSince1970: 600), sandVersion: ImageFactsStore.runningSandVersion).write(rig.directory)
        let lines = try report(rig).lines
        #expect(lines.last == "tool cache image \(rig.image): last build failed at 1970-01-01T00:00:00Z while making the empty image: diskutil image create failed (exit status 1); next try at 1970-01-01T00:10:00Z; make the empty image once with: \(ToolCacheImageMaker.templateCommand(rig.files, name: "github")); sand then clones it and never runs diskutil")
    }

    @Test func aBuildThatWaitsForAMacOSVersionSaysWhatHappensNext() throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "facts",
                             reason: "sand has not read the macOS version of any served image that takes github yet; it reads it the first time a VM boots from one, and sand run then builds this cache when the Mac is idle, so nothing needs fixing",
                             failures: 1, retryAt: Date(timeIntervalSince1970: 600), sandVersion: ImageFactsStore.runningSandVersion).write(rig.directory)
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): not built yet, and nothing is wrong: sand first needs the macOS version of a VM image that uses this cache, which it reads the first time a VM boots from that image; sand run does that by itself and then builds the cache when the Mac is idle, or run sand prepare again while sand is stopped; next check at 1970-01-01T00:10:00Z")
    }

    @Test(arguments: [
        ("facts", "could not start yet"),
        ("empty image", "failed while making the empty image"),
        ("guard", "failed before it started"),
    ])
    func aBuildStillWaitingForAMacOSVersionIsNotSaidToHaveFailed(step: String, said: String) {
        #expect(ToolCacheBuildFailure.failed(step) == said)
    }

    @Test(arguments: [
        ("resolve", "while finding what to install"),
        ("install Python 3.12.10", "while installing Python 3.12.10"),
        ("download node-22.tar.gz", "while downloading node-22.tar.gz"),
        ("sealer share", "while making the folder it shares with the sealing builder"),
        ("sealer shutdown", "while shutting the sealing builder down"),
        ("something new", "at its something new step"),
    ])
    func aBuildStepIsSaidInPlainWords(step: String, phrase: String) {
        #expect(ToolCacheBuildFailure.phrase(step) == phrase)
    }

    @Test(arguments: [ImageFactsStore.runningSandVersion, "build-1-1", nil])
    func aParkedFailureIsSaidToHoldBackOnlyTheSandThatRecordedIt(sandVersion: String?) throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "python",
                             reason: "Python 3.12.10 does not run from the volume", failures: 4, retryAt: Date(timeIntervalSince1970: 600), contentKey: "k", parked: true,
                             sandVersion: sandVersion).write(rig.directory)
        let held = sandVersion == ImageFactsStore.runningSandVersion
            ? "it failed this way 4 times, so sand tries again only once GitHub's list or the config changes"
            : "another version of sand recorded it, so it does not hold this one back"
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): last build failed at 1970-01-01T00:00:00Z while setting up Python on the volume: Python 3.12.10 does not run from the volume; \(held)")
    }

    @Test func whatAStoppedBuildLeftIsNamed() throws {
        let rig = try CycleRig()
        try Data("half".utf8).writeUnsynced(to: URL(fileURLWithPath: rig.files.newImage("x")))
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): a stopped build left \(rig.files.stem).new-x.img; the next start removes them")
    }

    @Test func aBuildStoppedPartWayIsNamedAsOneTheNextBuildPicksUp() throws {
        let rig = try CycleRig()
        let newImage = rig.files.newImage("x")
        try Data().writeUnsynced(to: URL(fileURLWithPath: newImage))
        try Data().writeUnsynced(to: URL(fileURLWithPath: rig.files.newImage("y")))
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
        try Data().writeUnsynced(to: URL(fileURLWithPath: newImage))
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
        try Data("saved".utf8).writeUnsynced(to: state)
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
        try Data().writeUnsynced(to: URL(fileURLWithPath: newImage))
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
        try Data().writeUnsynced(to: URL(fileURLWithPath: newImage))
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
        #expect(try report(rig, caches: "{ script: make tools }").lines.last == "tool cache image \(rig.image): the last build was stopped part way at 1970-01-01T00:00:00Z in its script: the script step still held a network connection 1m after sand first had to refuse to suspend it; to build it with no job in the way, run sand prepare while sand is stopped")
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
        try Data(count: 4_096).writeUnsynced(to: URL(fileURLWithPath: rig.files.template))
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
            try Data().writeUnsynced(to: tools.appendingPathComponent(file))
        }
        for file in ["macos-arm64.img", "macos-arm64.lock.json", "notes.txt"] {
            try Data().writeUnsynced(to: oldDefault.appendingPathComponent(file))
        }
        try FileManager.default.createDirectory(at: oldDefault.appendingPathComponent("macos-arm64.downloads"), withIntermediateDirectories: true)
        let config = try Config.load(path: writeTempFile(contents: """
            host: { caches: { tools: \(tools.path) } }
            toolCaches: { legacy: { tools: { add: { node: ["20.*"] } } } }
            runnerTypes: []
            """, suffix: ".yml").path)
        let line = { (path: String) in "tool caches: \(path) belongs to no tool cache in this config; sand neither uses nor deletes it" }

        #expect(ToolCacheDoctor.unownedLines(config, oldDefaultRoot: oldDefault.path, guest: { $0.guestOverride }, facts: { _ in nil }) == [
            line(tools.appendingPathComponent("gone").path),
            line(tools.appendingPathComponent("macos-arm64.img").path),
            line(oldDefault.appendingPathComponent("macos-arm64.downloads").path),
            line(oldDefault.appendingPathComponent("macos-arm64.img").path),
            line(oldDefault.appendingPathComponent("macos-arm64.lock.json").path),
        ])
        #expect(ToolCacheDoctor.unownedLines(config, oldDefaultRoot: tools.path, guest: { $0.guestOverride }, facts: { _ in nil }) == [
            line(tools.appendingPathComponent("gone").path),
            line(tools.appendingPathComponent("macos-arm64.img").path),
        ])
    }

    // MARK: Linux

    // A script entry that keeps one VM of noble, the rig's Ubuntu 24.04 image, warm on a type that takes github, with
    // noble's facts where doctor reads them.
    private func linuxReport(_ rig: CycleRig, os: String? = "ubuntu 24.04", sudo: Bool? = true, hostOSBuild: String = "25A1") throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        try rig.serveUbuntu(os: os, sudo: sudo)
        try rig.copyFacts(of: CycleRig.noble, to: rig.root.deletingLastPathComponent())
        let doctor = ToolCacheDoctor(
            disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome), hostOSBuild: hostOSBuild), stateDirectory: rig.root.deletingLastPathComponent(),
            capacity: { _ in 1_000_000_000_000 }, host: Self.host
        )
        return doctor.report(try linuxConfig(rig))
    }

    private func linuxConfig(_ rig: CycleRig) throws -> Config {
        try Config.load(path: writeTempFile(contents: """
            \(rig.hostCaches)
            runnerTypes:
              - { name: u1-vm, vm: { source: { type: local, name: noble }, guest: linux, toolCaches: [github] } }
            script:
              - { name: u1, runnerType: u1-vm, run: ./job.sh }
            """).path)
    }

    @Test func aLinuxImageNotBuiltYetSaysWhenItWillBe() throws {
        let rig = try CycleRig()
        #expect(try linuxReport(rig).lines == ["tool cache image \(rig.ubuntuImage): \(ToolCacheDoctor.notBuiltYet(onDemand: false, platform: .ubuntu("24.04")))"])
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: false, platform: .ubuntu("24.04")) == "not built yet; sand builds it once, for 5 minutes in a row, no Linux VM is coming up and no other build or system check boot runs, and the host budget has room for its builder; or now with sand prepare while sand is stopped")
        #expect(ToolCacheDoctor.notBuiltYet(onDemand: true, platform: .ubuntu("24.04")) == "not built yet; sand builds it once, for 5 minutes in a row, no Linux VM is coming up, no job sand could boot a Linux VM for is queued and no other build or system check boot runs, and the host budget has room for its builder; or now with sand prepare while sand is stopped")
    }

    @Test func aBuiltLinuxImageSaysWhatIsOnItAndWhatJobsGet() throws {
        let rig = try CycleRig()
        try rig.builtUbuntu()
        #expect(try linuxReport(rig).lines == [
            "tool cache image \(rig.ubuntuImage): built 1970-01-12T13:46:40Z from github: Node 24.23.0; action archives v1.0.60; next refresh check 1970-01-19T13:46:40Z",
        ])
    }

    @Test func aLinuxBuildThatWaitsForItsBuilderWaitsForRoomInTheHostBudget() throws {
        let rig = try CycleRig()
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.ubuntuImage, now: Date(timeIntervalSince1970: 1_000)) else {
            throw CancellationError()
        }
        defer { held.release() }
        #expect(try linuxReport(rig).lines.first == "tool cache image \(rig.ubuntuImage): pid \(getpid()) holds it since 1970-01-01T00:16:40Z for a build whose builder has not started: it fetches what to install, or waits for an idle moment with room in the host budget")
    }

    enum Facts: String, CaseIterable, Sendable {
        case unknown, debian, noSudo
    }

    // A Linux image with no platform gets no line per cache, only the reason its VMs boot without them.
    @Test(arguments: Facts.allCases)
    func aLinuxImageWithNoPlatformSaysWhyItsVMsBootWithoutCaches(facts: Facts) throws {
        let rig = try CycleRig()
        let (os, sudo, line): (String?, Bool?, String) = switch facts {
        case .unknown:
            (nil, nil, "sand does not know yet which Linux image noble is; its VMs boot without tool caches until a boot of it finds out")
        case .debian:
            ("debian 12", true, "Linux tool caches need an Ubuntu guest, and image noble is debian 12; its VMs boot without them")
        case .noSudo:
            ("ubuntu 24.04", false, "image noble has no passwordless sudo, which a Linux guest needs to mount tool caches; its VMs boot without them")
        }
        #expect(try linuxReport(rig, os: os, sudo: sudo).lines == ["tool caches: \(line)"])
    }

    // The failure is kept for the image file and this Mac's macOS build as they were, so another build of either clears it.
    @Test func aCacheImageThatDidNotMountInAnImageIsNamedWhileItHolds() throws {
        let rig = try CycleRig()
        try rig.builtUbuntu()
        try rig.serveUbuntu()
        let stamp = try #require(ToolCacheDisk.stamp(of: rig.ubuntuImage))
        let key = try #require(ImageFactsStore.key(for: CycleRig.noble, detector: GuestOSDetector(tartHome: rig.tartHome)))
        _ = rig.facts.update(key) { $0.toolCacheMount = [rig.ubuntuImage: .init(result: "no disk with the UUID 6f1c2a7e appeared within 30s", image: stamp, hostOSBuild: "25A1")] }
        try rig.copyFacts(of: CycleRig.noble, to: rig.root.deletingLastPathComponent())
        let doctor = { (build: String) in
            ToolCacheDoctor(
                disk: ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome), hostOSBuild: build), stateDirectory: rig.root.deletingLastPathComponent(), capacity: { _ in 1 << 40 },
                host: Self.host
            ).report(try self.linuxConfig(rig)).lines
        }
        #expect(try doctor("25A1").last == "tool cache image \(rig.ubuntuImage): did not mount in VMs of image noble (no disk with the UUID 6f1c2a7e appeared within 30s); they boot without it until the image, the cache or this Mac's macOS changes")
        #expect(try doctor("25B1").count == 1)
    }

    @Test func aLinuxImageWithoutTheExt4MagicIsAWarning() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let state = rig.root.deletingLastPathComponent()
        try rig.copyFacts(of: CycleRig.noble, to: state)
        let disk = ToolCacheDisk(detector: GuestOSDetector(tartHome: rig.tartHome), volume: { _ in 1 })
        try Data(count: 4_096).writeUnsynced(to: URL(fileURLWithPath: rig.ubuntuImage))
        let report = { disk.doctorReport(try self.linuxConfig(rig), facts: .standard(stateDirectory: state)) }

        #expect(try report().issues.map(\.message).filter { $0.contains("ext4") } == [
            "tool cache image \(rig.ubuntuImage): it has no ext4 superblock magic at byte 1080, so it holds no ext4 file system, and a guest finds nothing to mount at /mnt/sand-tool-cache/github; delete it, and sand builds it again.",
        ])
        var bytes = Data(count: 4_096)
        bytes[1_080] = 0x53
        bytes[1_081] = 0xEF
        try bytes.writeUnsynced(to: URL(fileURLWithPath: rig.ubuntuImage))
        #expect(try report().issues.map(\.message).filter { $0.contains("ext4") }.isEmpty)
        #expect(try report().lines.first?.hasPrefix("tool cache image \(rig.ubuntuImage): exists") == true)
    }

    // An image for an Ubuntu version no Linux VM taking the cache runs stays on disk until the operator removes it.
    @Test func aLinuxImageNoServedUbuntuTakesIsListed() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        let folder = (rig.ubuntuImage as NSString).deletingLastPathComponent
        for name in ["linux-arm64-ubuntu22.04.img", "linux-arm64-ubuntu24.04.img", "linux-arm64-ubuntu22.04.img.lock.json"] {
            try Data().writeUnsynced(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
        }
        let config = try linuxConfig(rig)
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let lines = {
            ToolCacheDoctor.unownedLines(
                config, oldDefaultRoot: rig.toolsRoot, guest: { $0.guestOverride },
                facts: { source in ImageFactsStore.key(for: source, detector: detector).flatMap { rig.facts.load($0) } }
            )
        }

        #expect(lines() == ["tool caches: \(folder)/linux-arm64-ubuntu22.04.img is the image of github for Ubuntu 22.04, which no Linux VM that takes github runs; sand neither uses nor deletes it"])
        try rig.serveUbuntu(os: nil, sudo: nil)
        #expect(lines().isEmpty)
    }
}
