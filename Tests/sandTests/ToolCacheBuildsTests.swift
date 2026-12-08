import Foundation
import Synchronization
import Testing
@testable import sand

extension CycleRig {
    func builds(
        elsewherePoll: TimeInterval = 60, limits: ToolCacheLimits = ToolCacheLimits(), status: ToolCacheBuildStatus = ToolCacheBuildStatus(),
        factsPoll: TimeInterval = 60, now: (@Sendable () -> Date)? = nil, target: ToolCacheBuildTarget? = nil
    ) -> ToolCacheBuilds {
        var environment = environment(limits: limits)
        if let now {
            environment.now = now
        }
        return ToolCacheBuilds(targets: [target ?? self.target], environment: environment, root: root, status: status, elsewherePoll: elsewherePoll, factsPoll: factsPoll)
    }

    var directory: URL {
        ToolCacheGuard.directory(root: root, image: image)
    }

    /// An image and lock file as a finished build leaves them, checked at `checkedAt`.
    func built(fingerprint: String? = nil, contentKey: String? = nil, checkedAt: Date = Date(timeIntervalSince1970: 1_000_000), writer: ToolCacheLock.Writer = .init(pid: getpid(), config: "/etc/sand.yml"), majors: [Int] = [26]) async throws {
        try Data("built".utf8).writeUnsynced(to: URL(fileURLWithPath: image))
        let key: String
        if let contentKey {
            key = contentKey
        } else {
            key = try await ToolCacheResolver(fetcher: ToolCacheFetcher(http: data.http)).resolve(spec, majors: [26]).contentKey
        }
        try ToolCacheLock(
            fingerprint: fingerprint ?? spec.fingerprint, contentKey: key, image: toolCacheFileIdentity(image)!, builtAt: checkedAt, checkedAt: checkedAt,
            writer: writer, builder: .init(source: "golden", vm: builderVM), defaults: .init(value: "github"),
            tools: [.init(tool: .node, version: "24.23.0", pattern: "24.*", from: "defaults", url: GitHubToolData.downloadURL("node", "24.23.0"), bytes: 1, sha256: "s", digestChecked: false)],
            removed: [], skipped: [], actions: .init(release: .init(tag: "v1.0.60", url: "u", bytes: 1, sha256: "s", digestChecked: true), removed: [], added: [], skipped: []),
            platform: ToolCachePlatform.macOS.stem, majors: majors
        ).write(to: files.lockFile)
    }

    func phase(_ builds: ToolCacheBuilds) async -> ToolCacheBuilds.Phase? {
        await builds.phase(image)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuildsTests {
    // MARK: When a build runs

    // MARK: Linux targets

    // Script entries that each keep one VM warm, on a type of their own named <entry>-vm.
    private func linuxConfig(_ rig: CycleRig, _ entries: [(name: String, source: String, guest: String)], caches: String = "", takes: String = "") throws -> Config {
        let types = entries.map { "  - { name: \($0.name)-vm, vm: { source: { type: local, name: \($0.source) }, guest: \($0.guest)\(takes) } }" }
        let scripts = entries.map { "  - { name: \($0.name), runnerType: \($0.name)-vm, run: ./job.sh }" }
        return try Config.load(data: Data("\(rig.hostCaches)\n\(caches)runnerTypes:\n\(types.joined(separator: "\n"))\nscript:\n\(scripts.joined(separator: "\n"))\n".utf8))
    }

    private func images(_ rig: CycleRig, _ config: Config) -> [String] {
        ToolCacheBuilds.targets(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: GuestOSDetector(tartHome: rig.tartHome), token: { _ in nil })
            .map { String($0.image.dropFirst(rig.toolsRoot.count + 1)) }
    }

    @Test func aLinuxImageBecomesATargetOnceItsFactsSayUbuntuWithSudo() throws {
        let rig = try CycleRig()
        let config = try linuxConfig(rig, [("mac", "golden", "macos"), ("ubuntu", "noble", "linux")])
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let (vms, warm) = ToolCacheBuilds.served(config: config, only: [], guest: { $0.guestOverride })
        let key = try rig.serveUbuntu(os: nil, sudo: nil)

        #expect(images(rig, config) == ["github/macos-arm64.img"])
        #expect(ToolCacheBuilds.unknownLinux(vms: vms, warm: warm, guest: { $0.guestOverride }, facts: rig.facts, detector: detector).map { "\($0.source.resolvedSource) \($0.warmOnly)" } == ["noble true"])

        _ = rig.facts.update(key) { $0.os = "debian 12"; $0.sudo = true }
        #expect(images(rig, config) == ["github/macos-arm64.img"])
        #expect(ToolCacheBuilds.unknownLinux(vms: vms, warm: warm, guest: { $0.guestOverride }, facts: rig.facts, detector: detector).isEmpty)

        _ = rig.facts.update(key) { $0.os = "ubuntu 24.04"; $0.sudo = false }
        #expect(images(rig, config) == ["github/macos-arm64.img"])

        _ = rig.facts.update(key) { $0.sudo = true }
        #expect(images(rig, config) == ["github/macos-arm64.img", "github/linux-arm64-ubuntu24.04.img"])
        let target = try #require(ToolCacheBuilds.targets(config: config, only: [], guest: { $0.guestOverride }, facts: rig.facts, detector: detector, token: { _ in nil }).last)
        #expect(target.spec.platform == .ubuntu("24.04"))
        #expect(target.sources.map(\.resolvedSource) == ["noble"])
    }

    @Test func eachCachesImagesComeMacOSFirstThenEachUbuntuByVersion() throws {
        let rig = try CycleRig()
        try rig.serveUbuntu()
        try rig.serveUbuntu(.init(type: .local, image: nil, name: "jammy"), os: "ubuntu 22.04")
        let config = try linuxConfig(
            rig, [("ubuntu", "noble", "linux"), ("old", "jammy", "linux"), ("mac", "golden", "macos")],
            caches: "toolCaches:\n  apps: { tools: { add: { node: [\"24.*\"] } } }\n", takes: ", toolCaches: [github, apps]"
        )

        #expect(images(rig, config) == [
            "github/macos-arm64.img", "github/linux-arm64-ubuntu22.04.img", "github/linux-arm64-ubuntu24.04.img",
            "apps/macos-arm64.img", "apps/linux-arm64-ubuntu22.04.img", "apps/linux-arm64-ubuntu24.04.img",
        ])
    }

    @Test func aRunWorksOutALinuxTargetAgainOnceItsFactsArriveAndWantsItsFactsBootUntilThen() async throws {
        let rig = try CycleRig()
        let config = try linuxConfig(rig, [("ubuntu", "noble", "linux")])
        let detector = GuestOSDetector(tartHome: rig.tartHome)
        let key = try rig.serveUbuntu(os: nil, sudo: nil)
        let (onDemand, warm) = ToolCacheBuilds.served(config: config, only: [], guest: { $0.guestOverride })
        let vms = onDemand + warm
        let source = ToolCacheBuilds.TargetSource(
            targets: { [facts = rig.facts] in ToolCacheBuilds.targets(vms: vms, guest: { $0.guestOverride }, facts: facts, detector: detector, token: { _ in nil }) },
            unknownLinux: { [facts = rig.facts] in ToolCacheBuilds.unknownLinux(vms: vms, warm: [], guest: { $0.guestOverride }, facts: facts, detector: detector) }
        )
        let builds = ToolCacheBuilds(targets: source.targets(), source: source, environment: rig.environment(), root: rig.root)

        await builds.refreshTargets()
        #expect(await builds.images.isEmpty)
        #expect(await builds.factsWanted.map(\.resolvedSource) == ["noble"])

        _ = rig.facts.update(key) { $0.os = "ubuntu 24.04"; $0.sudo = true }
        await builds.refreshTargets()
        #expect(await builds.images == [rig.ubuntuImage])
        #expect(await builds.spec(rig.ubuntuImage)?.platform == .ubuntu("24.04"))
        #expect(await builds.factsWanted.isEmpty)
    }

    @Test func aMissingImageIsDueAndBecomesReadyOnlyAfterTheHostWork() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work to finish") { await rig.phase(builds) == .ready }
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.lines.count("tool cache build: \(rig.image) is due: missing") == 1)
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .running)
        #expect(await builds.statusLine(rig.image) == "the image is being built")
        await builds.cancelAll(reason: "the stop")
    }

    @Test func anImageWithoutALockFileIsUsedAndNeverBuilt() async throws {
        let rig = try CycleRig()
        try Data("hand made".utf8).writeUnsynced(to: URL(fileURLWithPath: rig.image))
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .operatorImage)
        #expect(rig.lines.count("was not built by sand (it has no lock file); sand uses it as it is and never replaces it") == 1)
        #expect(rig.data.http.requests.isEmpty)
    }

    @Test func anImageReplacedByHandIsUsedAndNeverBuiltOver() async throws {
        let rig = try CycleRig()
        try await rig.built()
        try FileManager.default.removeItem(atPath: rig.image)
        try Data("replaced".utf8).writeUnsynced(to: URL(fileURLWithPath: rig.image))
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .replacedByHand)
        #expect(rig.lines.count("so it was replaced by hand; sand uses it as it is and never builds over it") == 1)
    }

    @Test func anImageAnotherProcessIsRenamingIsLookedAtAgainNotTakenAsReplacedByHand() async throws {
        let rig = try CycleRig()
        try await rig.built()
        guard case .lock(let lock) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        try FileManager.default.removeItem(atPath: rig.image)
        try Data("the old image".utf8).writeUnsynced(to: URL(fileURLWithPath: rig.image))
        try StateFile.prepare(rig.directory, privateParent: true)
        guard case .held(let other) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("expected to hold the guard as the other process")
            return
        }
        defer { other.release() }
        try ToolCacheAttempt(image: rig.image, state: .running, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "rename", newImage: rig.image + ".new", newInode: lock.image.inode).write(rig.directory)
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .elsewhere(1))
        #expect(rig.lines.count("replaced by hand") == 0)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aChangedConfigIsDue() async throws {
        let rig = try CycleRig()
        try await rig.built(fingerprint: "another config")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        #expect(rig.lines.count("is due: config changed") == 1)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func anImageAnotherLiveSandBuiltWithOtherSettingsIsLeftToIt() async throws {
        let rig = try CycleRig()
        try await rig.built(fingerprint: "another config", writer: .init(pid: 1, config: "/other.yml"))
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .otherProcess(1))
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aRefreshCheckThatFindsNothingNewOnlyMovesCheckedAt() async throws {
        let rig = try CycleRig()
        try await rig.built(checkedAt: Date(timeIntervalSince1970: 1_000_000 - 8 * 86_400))
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .idle(nextCheck: Date(timeIntervalSince1970: 1_000_000 + 7 * 86_400)))
        guard case .lock(let lock) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("the lock file must stay readable")
            return
        }
        #expect(lock.checkedAt == Date(timeIntervalSince1970: 1_000_000))
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.diskutil.calls.isEmpty)
        #expect(rig.lines.count("refresh check found nothing new") == 1)
    }

    @Test func aRefreshCheckThatFindsANewVersionIsDueAndSaysWhatMoved() async throws {
        let rig = try CycleRig()
        try await rig.built(contentKey: "an older list", checkedAt: Date(timeIntervalSince1970: 1_000_000 - 8 * 86_400))
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        #expect(rig.lines.count("is due: GitHub's list moved (Node 22.23.5 added") == 1)
        await builds.cancelAll(reason: "the stop")
    }

    @Test func refreshNeverChecksOnlyTheConfigAndTheFile() async throws {
        let rig = try CycleRig(toolCache: .init(refresh: "never"))
        try await rig.built(contentKey: "k", checkedAt: Date(timeIntervalSince1970: 0))
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .idle(nextCheck: nil))
        #expect(rig.data.http.requests.isEmpty)
    }

    @Test func aFailedRefreshCheckKeepsTheImageAndBacksOff() async throws {
        let rig = try CycleRig()
        try await rig.built(checkedAt: Date(timeIntervalSince1970: 0))
        rig.data.http.answer("https://api.github.com/repos/actions/runner-images/commits/main", status: 503, text: "")
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .waiting(until: Date(timeIntervalSince1970: 1_000_600)))
        #expect(try String(contentsOfFile: rig.image, encoding: .utf8) == "built")
        #expect(rig.lines.count("the image stays in use") == 1)
    }

    @Test func aFailureOfThisConfigWaitsOutItsBackoff() async throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 999_000), pid: 1, builderVM: rig.builderVM, step: "empty image", failures: 2, retryAt: Date(timeIntervalSince1970: 1_001_000), sandVersion: ImageFactsStore.runningSandVersion).write(rig.directory)
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .waiting(until: Date(timeIntervalSince1970: 1_001_000)))
        #expect(rig.data.http.requests.isEmpty)
        await builds.cancelAll(reason: "the stop")
    }

    private func parkedAttempt(_ rig: CycleRig, sandVersion: String?) throws {
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(
            image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 999_000), pid: 1, builderVM: rig.builderVM,
            step: "empty image", failures: 4, retryAt: Date(timeIntervalSince1970: 1_021_600), contentKey: "k", parked: true, sandVersion: sandVersion
        ).write(rig.directory)
    }

    @Test func aParkedFailureThisSandRecordedKeepsItParked() async throws {
        let rig = try CycleRig()
        try parkedAttempt(rig, sandVersion: ImageFactsStore.runningSandVersion)
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .parked)
        #expect(rig.data.http.requests.isEmpty)
        await builds.cancelAll(reason: "the stop")
    }

    @Test(arguments: [String?.none, "build-1-1"])
    func aFailureAnotherSandRecordedNeitherHoldsThisOneBackNorCounts(sandVersion: String?) async throws {
        let rig = try CycleRig()
        rig.diskutil.behaviour = .fails(exitCode: 1, stderr: "Operation not permitted")
        try parkedAttempt(rig, sandVersion: sandVersion)
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")

        #expect(await rig.phase(builds) == .waiting(until: Date(timeIntervalSince1970: 1_000_600)))
        let attempt = try #require(ToolCacheAttempt.read(rig.directory))
        #expect(attempt.failures == 1 && !attempt.parked && attempt.sandVersion == ImageFactsStore.runningSandVersion)
    }

    @Test func aBuildRunningWhenSandStoppedBacksOffAtTheNextStart() async throws {
        let rig = try CycleRig()
        try StateFile.prepare(rig.directory, privateParent: true)
        try Data(rig.image.utf8).writeUnsynced(to: rig.directory.appendingPathComponent("image"))
        try ToolCacheAttempt(image: rig.image, state: .running, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 999_000), pid: 1, builderVM: rig.builderVM, step: "install Node 24.23.0", sandVersion: ImageFactsStore.runningSandVersion).write(rig.directory)
        let builds = rig.builds()
        await builds.start()
        #expect(await rig.phase(builds) == .waiting(until: Date(timeIntervalSince1970: 1_000_600)))
        #expect(ToolCacheAttempt.read(rig.directory)?.reason == "sand stopped during the build")
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aBuildAnotherProcessRunsIsWaitedForAndTakenOverOnceItsGuardIsFree() async throws {
        let rig = try CycleRig()
        guard case .held(let other) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("the test must hold the guard")
            return
        }
        let builds = rig.builds(elsewherePoll: 0.05)
        await builds.start()
        try await waitUntil("the wait for the other build") { if case .elsewhere = await rig.phase(builds) { true } else { false } }
        #expect(rig.lines.count("is being built by pid \(getpid()); this process waits for it") == 1)
        other.release()
        try await waitUntil("the guard to be taken over") { await rig.phase(builds) == .ready }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aBuildAnotherProcessFinishedWhileThisOneWaitedIsUsedAndNotBuiltAgain() async throws {
        let rig = try CycleRig()
        guard case .held(let other) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("the test must hold the guard")
            return
        }
        let builds = rig.builds(elsewherePoll: 0.05)
        await builds.start()
        try await waitUntil("the wait for the other build") { if case .elsewhere = await rig.phase(builds) { true } else { false } }
        try await rig.built(checkedAt: Date(timeIntervalSince1970: 1_000_000))
        other.release()
        try await waitUntil("the other build to be picked up") { if case .idle = await rig.phase(builds) { true } else { false } }
        #expect(rig.diskutil.calls.isEmpty)
        await builds.cancelAll(reason: "the stop")
    }

    // MARK: A whole build through a claim

    @Test func aClaimedBuildWritesTheLockFileClearsTheAttemptAndSchedulesTheNextCheck() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: "slot"))
        #expect(await builds.claim(image: rig.image, by: "other") == nil)
        await builds.build(claim, base: rig.base, slot: "in the macOS slot of slot")
        #expect(await rig.phase(builds) == .idle(nextCheck: Date(timeIntervalSince1970: 1_000_000 + 7 * 86_400)))
        #expect(ToolCacheAttempt.read(rig.directory) == nil)
        #expect(ToolCacheGuard.holder(rig.directory) == nil)
        guard case .lock(let lock) = ToolCacheLock.read(rig.files.lockFile) else {
            Issue.record("expected a lock file")
            return
        }
        #expect(lock.image.inode == toolCacheFileIdentity(rig.image)?.inode)
    }

    @Test func aFailedBuildBacksOffAndSaysWhyWithTheTemplateCommandForDiskutil() async throws {
        let rig = try CycleRig()
        rig.diskutil.behaviour = .fails(exitCode: 1, stderr: "Operation not permitted")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        #expect(await rig.phase(builds) == .waiting(until: Date(timeIntervalSince1970: 1_000_600)))
        let attempt = try #require(ToolCacheAttempt.read(rig.directory))
        #expect(attempt.state == .failed && attempt.step == "empty image" && attempt.failures == 1)
        #expect(rig.lines.count("tool cache build failed while making the empty image: diskutil image create failed (exit status 1: Operation not permitted)") == 1)
        #expect(rig.lines.count("To make the empty image once in a terminal: \(ToolCacheImageMaker.templateCommand(rig.files, name: "github")); sand then clones it and never runs diskutil") == 1)
        #expect(ToolCacheGuard.holder(rig.directory) == nil)
    }

    @Test func fourFailuresAtOneStepForOneListParkTheTargetUntilTheListMoves() async throws {
        let rig = try CycleRig()
        var plan = try await ToolCacheResolver(fetcher: ToolCacheFetcher(http: rig.data.http)).resolve(rig.spec, majors: [26])
        _ = plan.applyMinimums(["node 22.23.5": "11.0", "node 24.23.0": "13.5", "go 1.27.4": "13.0", "ruby 3.4.7": "15.0"])
        try StateFile.prepare(rig.directory, privateParent: true)
        try ToolCacheAttempt(image: rig.image, state: .failed, fingerprint: rig.spec.fingerprint, startedAt: Date(timeIntervalSince1970: 0), pid: 1, builderVM: rig.builderVM, step: "python", failures: 3, retryAt: Date(timeIntervalSince1970: 1), contentKey: plan.contentKey, sandVersion: ImageFactsStore.runningSandVersion).write(rig.directory)
        rig.fail("SAND_TCB_STEP=python", exitCode: 9, stderr: "Python 3.12.10 does not run from the volume")
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        #expect(await rig.phase(builds) == .parked)
        #expect(ToolCacheAttempt.read(rig.directory)?.parked == true)
        await builds.cancelAll(reason: "the stop")
    }

    // MARK: Drains and stops

    @Test func aCancelDuringTheBuildCleansUpWithNoBackoffAndNoClaimWhileDraining() async throws {
        let rig = try CycleRig()
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { _ in
            reached.set(true)
            try await Task.sleep(for: .seconds(60))
            return succeeded()
        } }
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        let base = rig.base
        let building = Task { await builds.build(claim, base: base, slot: "in a free macOS slot") }
        try await waitUntil("the tools step") { reached.get }
        await builds.cancelAll(reason: "the reload")
        await building.value
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        #expect(ToolCacheAttempt.read(rig.directory)?.retryAt == nil)
        #expect(!rig.host.isListed(rig.builderVM))
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(rig.leftovers == [URL(fileURLWithPath: record.newImage).lastPathComponent])
        #expect(rig.lines.count("tool cache build: cancelled for the reload; it starts again after the restart if still due") == 1)
        #expect(await rig.phase(builds) == .due("cancelled"))
        #expect(await builds.claim(image: rig.image, by: rig.builderVM) == nil)
        await builds.endDrain()
        try await waitUntil("the host work again after the reload was called off") { await rig.phase(builds) == .ready }
        await builds.cancelAll(reason: "the stop")
    }

    @Test func aClaimTakenBeforeTheDrainDoesNotBuildAfterIt() async throws {
        let rig = try CycleRig()
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.cancelAll(reason: "the reload")
        await builds.build(claim, base: rig.base, slot: "in a free macOS slot")
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(rig.diskutil.calls.isEmpty)
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        #expect(ToolCacheGuard.holder(rig.directory) == nil)
        #expect(rig.leftovers.isEmpty)
        #expect(await rig.phase(builds) == .due("cancelled"))
    }

    @Test func aClaimThatArrivesWhileTheDrainWaitsIsRefused() async throws {
        let rig = try CycleRig()
        // Another cache's image, with a downloads folder of its own.
        let other = URL(fileURLWithPath: rig.toolsRoot).appendingPathComponent("other/macos-arm64.img").path
        let otherTarget = ToolCacheBuildTarget(spec: ToolCacheBuildSpec(.built(other))!, sources: rig.sources.get)
        let downloads = Box(0)
        let held = Box(false)
        let sawCancel = Box(false)
        let release = Box(false)
        // The second image's download outlives its cancel, so the drain is still waiting on it when the claim comes.
        rig.data.http.hold(GitHubToolData.downloadURL("go", "1.27.4")) {
            downloads.update { $0 += 1 }
            guard downloads.get > 1 else {
                return
            }
            held.set(true)
            while !release.get {
                if Task.isCancelled {
                    sawCancel.set(true)
                }
                await pauseIgnoringCancellation(for: .milliseconds(5))
            }
            throw CancellationError()
        }
        let builds = ToolCacheBuilds(targets: [rig.target, otherTarget], environment: rig.environment(), root: rig.root)
        await builds.start()
        try await waitUntil("the first image's host work and the second one's held download") {
            await rig.phase(builds) == .ready && held.get
        }
        let draining = Task { await builds.cancelAll(reason: "the reload") }
        try await waitUntil("the drain to cancel the second image's host work") { sawCancel.get }
        #expect(await rig.phase(builds) == .ready)
        #expect(await builds.claim(image: rig.image, by: rig.builderVM) == nil)
        release.set(true)
        await draining.value
        #expect(await rig.phase(builds) == .due("cancelled"))
        #expect(rig.host.callCount("tart clone") == 0)
        #expect(ToolCacheGuard.holder(rig.directory) == nil)
    }

    @Test func aCancelDuringTheHostWorkLeavesNoShare() async throws {
        let rig = try CycleRig()
        let gate = Box(false)
        rig.data.http.hold(GitHubToolData.downloadURL("go", "1.27.4")) {
            gate.set(true)
            try await Task.sleep(for: .seconds(60))
        }
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the downloads") { gate.get }
        await builds.cancelAll(reason: "the drain to stop")
        #expect(rig.leftovers.isEmpty)
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        #expect(ToolCacheGuard.holder(rig.directory) == nil)
    }

    // MARK: buildTimeout

    // The limit is not in the fingerprint, so a change applies to the next build and rebuilds nothing.
    @Test func buildTimeoutIs90mByDefaultAndACachesOwnValueOtherwise() throws {
        let rig = try CycleRig()
        let byDefault = try #require(ToolCacheBuildSpec(.built(rig.image)))
        let own = try #require(ToolCacheBuildSpec(.built(rig.image, definition: .init(buildTimeout: "3h"))))
        #expect(byDefault.buildTimeout == 5_400)
        #expect(own.buildTimeout == 10_800)
        #expect(own.fingerprint == byDefault.fingerprint)
        #expect(ToolCacheBuildSpec.durationText(byDefault.buildTimeout) == "90m")
        #expect(ToolCacheBuildSpec.durationText(own.buildTimeout) == "3h")
    }

    // MARK: Targets

    @Test func oneTargetForEachImageAndOnlyForMacOSVMsThatBuild() {
        let built = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                              toolCache: .built("/images/a.img"))
        let handMade = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                                 toolCache: .handMade("/images/b.img"))
        let linux = Config.VM(source: .init(type: .local, image: nil, name: "noble"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, guest: "linux",
                              toolCache: .built("/images/c.img"))
        let targets = ToolCacheBuilds.targets(vms: [(built, nil), (built, nil), (handMade, nil), (linux, nil)], guest: { $0.guestOverride }, token: { _ in nil })
        #expect(targets.map(\.image) == ["/images/a.img"])
    }

    // A cache only warm VMs take is built too, in a slot no warm runner is owed, and its images count as warm only.
    @Test func aCacheOnlyWarmVMsTakeIsATarget() {
        let warm = Config.VM(source: .init(type: .local, image: nil, name: "warm"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                             toolCache: .built("/images/warm.img"))
        let onDemand = Config.VM(source: .init(type: .local, image: nil, name: "golden"), hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard,
                                 toolCache: .built("/images/a.img"))
        let targets = ToolCacheBuilds.targets(vms: [(onDemand, nil)], warm: [(warm, nil)], guest: { _ in .macos }, token: { _ in nil })
        #expect(targets.map(\.image) == ["/images/a.img", "/images/warm.img"])
        #expect(targets.last?.warmSources == ["warm"])
    }

    @Test func everyCacheAVMTakesIsATargetTheDefaultGithubIncluded() {
        let source = Config.VMSource(type: .local, image: nil, name: "golden")
        let listed = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, toolCaches: ["legacy", "tools"],
                               resolvedToolCaches: [.built("/images/legacy.img", name: "legacy", definition: .init(tools: .init(add: ["node": ["20.*"]]))), .handMade("/images/tools.img")])
        let byDefault = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard, resolvedToolCaches: [.built("/images/github.img")])

        let targets = ToolCacheBuilds.targets(vms: [(listed, nil), (byDefault, nil)], guest: { _ in .macos }, token: { _ in nil })

        #expect(targets.map(\.spec.name) == ["legacy", "github"])
    }
}
