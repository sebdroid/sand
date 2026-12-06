import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheDoctorTests {
    private func report(_ rig: CycleRig, toolCache: String? = nil) throws -> (lines: [String], issues: [ConfigValidationIssue]) {
        let config = try Config.load(path: writeTempFile(contents: """
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, toolCache: \(toolCache ?? "{ image: \(rig.image), build: true }") }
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
            runners:
              - name: slot
                vm: { source: { type: local, name: golden }, toolCache: { image: \(rig.image), build: true } }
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

    @Test func anImageNotBuiltYetSaysWhenItWillBe() throws {
        let rig = try CycleRig()
        #expect(try report(rig).lines == ["tool cache image \(rig.image): not built yet; the first build starts when sand runs and a macOS slot is free"])
    }

    @Test func aBuiltImageSaysWhatIsOnItAndWhenItIsCheckedNext() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "k")
        guard case .lock(var lock) = ToolCacheLock.read(rig.files.lockFile) else {
            throw CancellationError()
        }
        lock.defaults = .init(value: "github", repository: "actions/runner-images", commit: GitHubToolData.commit, toolset: "images/macos/toolsets/toolset-26.json")
        lock.actions.archives = 7
        lock.actions.removed = ["github_codeql-action"]
        lock.actions.skipped = [.init(what: "acme/secret@v1", reason: "github.com: HTTP 404")]
        try lock.write(to: rig.files.lockFile)
        #expect(try report(rig).lines == [
            "tool cache image \(rig.image): built 1970-01-12T13:46:40Z from actions/runner-images@aaaaaaa (toolset-26.json): Node 24.23.0; action archives v1.0.60 (7 archives, 1 removed, 1 skipped); next refresh check 1970-01-19T13:46:40Z",
        ])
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
        #expect(try report(rig).lines == ["tool cache image \(rig.image): a build is running in pid \(getpid()) (builder VM \(rig.builderVM), started 1970-01-01T00:16:40Z)"])
        guard case .busy = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("the guard must still be held by the build")
            return
        }
    }

    @Test func aLastFailureAtTheEmptyImageGivesTheCommandForATemplate() throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "empty image",
                             reason: "diskutil image create failed (exit status 1)", failures: 1, retryAt: Date(timeIntervalSince1970: 600)).write(rig.directory)
        let lines = try report(rig).lines
        #expect(lines.last == "tool cache image \(rig.image): last build failed at empty image at 1970-01-01T00:00:00Z: diskutil image create failed (exit status 1); next try at 1970-01-01T00:10:00Z; make the empty image once with: \(ToolCacheImageMaker.templateCommand(rig.files)); sand then clones it and never runs diskutil")
    }

    @Test func whatAStoppedBuildLeftIsNamed() throws {
        let rig = try CycleRig()
        try Data("half".utf8).write(to: URL(fileURLWithPath: rig.files.newImage("x")))
        #expect(try report(rig).lines.last == "tool cache image \(rig.image): a stopped build left cache.new-x.img; the next start removes them")
    }

    @Test func aTokenFileOthersCanReadIsAWarning() throws {
        let rig = try CycleRig()
        let token = try writeTempFile(contents: "ghp_x")
        chmod(token.path, 0o644)
        let issues = try report(rig, toolCache: "{ image: \(rig.image), build: true, actions: { dotComTokenPath: \(token.path) } }").issues
        #expect(issues.map(\.message) == ["vm.toolCache.actions.dotComTokenPath \(token.path) can be read by group or others (mode 644); chmod 600 it."])
        chmod(token.path, 0o600)
        #expect(try report(rig, toolCache: "{ image: \(rig.image), build: true, actions: { dotComTokenPath: \(token.path) } }").issues.isEmpty)
    }

    // The build checks a template the same way before it clones it, so doctor says so before a build fails on it.
    @Test func aTemplateThatIsNoEmptyImageIsAWarningWithTheCommand() throws {
        let rig = try CycleRig()
        try Data(count: 4_096).write(to: URL(fileURLWithPath: rig.files.template))
        let problem = try #require(ToolCacheImageMaker.problem(rig.files.template))
        #expect(try report(rig).issues.map(\.message) == [
            "tool cache image \(rig.image): the template is not an empty image sand can use: \(problem), so every build fails at the empty image; delete it and make it again with: \(ToolCacheImageMaker.templateCommand(rig.files))",
        ])
        try FileManager.default.removeItem(atPath: rig.files.template)
        #expect(try report(rig).issues.isEmpty)
    }

    @Test func buildFalseIsSaid() throws {
        let rig = try CycleRig()
        #expect(try report(rig, toolCache: "{ image: \(rig.image), build: false }").lines == ["tool cache image \(rig.image): build: false; sand uses the image as it is"])
    }
}
