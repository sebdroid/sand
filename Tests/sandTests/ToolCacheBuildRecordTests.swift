import Foundation
import Testing
@testable import sand

extension CycleRig {
    /// A build stopped while the step that `match` answers runs its `call`th time, as a stop of sand leaves it: the
    /// builder goes, the half-built image and the build record stay. Later calls answer `stdout`.
    @discardableResult
    func stopPartWay(at match: String, call: Int, stdout: String = "SAND_TCB installed Tool 1.0 4\n") async throws -> ToolCacheBuildRecord {
        let reached = Box(false)
        answers.update { $0[match] = { n in
            if n == call {
                reached.set(true)
                try await Task.sleep(for: .seconds(60))
            }
            return succeeded(stdout)
        } }
        let cycle = cycle()
        let base = base
        let prepared = try await cycle.prepare(previous: nil)
        let building = Task { try await cycle.build(prepared, base: base, slot: "in a free macOS slot") }
        try await waitUntil("the build to reach the step it is stopped at") { reached.get }
        building.cancel()
        do {
            _ = try await building.value
            Issue.record("expected the build to stop")
        } catch {
            #expect(error is CancellationError)
        }
        answers.update { $0[match] = nil }
        return try #require(ToolCacheBuildRecord.read(files.buildRecord))
    }

    var prepareTexts: [String] {
        guest.texts.filter { $0.contains("SAND_TCB_STEP=prepare") }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheBuildRecordTests {
    // MARK: The record during a build

    @Test func theRecordIsWrittenAtEachStepBoundaryAndGoesOnceTheImageIsInPlace() async throws {
        let rig = try CycleRig()
        let seen = Box<[String]>([])
        for (match, stdout) in [("SAND_TCB_STEP=prepare", "SAND_TCB user admin uid=501 gid=20\n"), ("SAND_TCB_STEP=tool", "SAND_TCB installed Tool 1.0 4\n"), ("SAND_TCB_STEP=python", ""), ("SAND_TCB_STEP=actions", ""), ("SAND_TCB_STEP=finish", "")] {
            rig.answers.update { $0[match] = { [files = rig.files] _ in
                let record = ToolCacheBuildRecord.read(files.buildRecord)
                seen.update { $0.append("\(record?.stepsDone.joined(separator: ",") ?? "none") > \(record?.stepRunning ?? "none")") }
                return succeeded(stdout)
            } }
        }
        let snapshot = Box<ToolCacheBuildRecord?>(nil)
        rig.answers.update { $0["SAND_TCB_STEP=finish"] = { [files = rig.files] _ in
            snapshot.set(ToolCacheBuildRecord.read(files.buildRecord))
            return succeeded()
        } }

        _ = try await rig.build()

        #expect(seen.get == [
            " > prepare", "prepare > tool 1", "prepare,tool 1 > tool 2", "prepare,tool 1,tool 2 > tool 3", "prepare,tool 1,tool 2,tool 3 > tool 4",
            "prepare,tool 1,tool 2,tool 3,tool 4 > tool 5", "prepare,tool 1,tool 2,tool 3,tool 4,tool 5 > python",
            "prepare,tool 1,tool 2,tool 3,tool 4,tool 5,python > actions",
        ])
        let record = try #require(snapshot.get)
        #expect(record.fingerprint == rig.spec.fingerprint)
        #expect(record.builderVM == rig.builderVM)
        #expect(record.base == "golden")
        #expect(record.platform == "macos-arm64")
        #expect(record.majors == [26])
        #expect(record.guestAddress == "10.0.0.2")
        #expect(record.buildTimeout == 5_400)
        #expect(record.startedAt == Date(timeIntervalSince1970: 1_000_000))
        #expect(record.stepRunning == "finish")
        #expect(record.stepReports["tool 1"] == "SAND_TCB installed Tool 1.0 4\n")
        #expect(URL(fileURLWithPath: record.newImage).lastPathComponent.hasPrefix("macos-arm64.new-"))
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
    }

    @Test func onSuccessTheBuildsTimesMoveIntoTheLockFile() async throws {
        let rig = try CycleRig()
        let lock = try await rig.build()
        #expect(lock.startedAt == Date(timeIntervalSince1970: 1_000_000))
        #expect((lock.downloadSeconds ?? -1) >= 0)
        #expect((lock.runningSeconds ?? 0) > 0)
        #expect(lock.suspendedSeconds == 0)
        #expect(lock.suspends == 0)
        #expect(lock.addressChanges == 0)
        #expect(lock.buildTimeout == 5_400)
        #expect(lock.tools.allSatisfy { $0.seconds != nil })
        #expect(ToolCacheLock.read(rig.files.lockFile) == .lock(lock))
    }

    // MARK: Picking a build up

    @Test func aBuildStoppedPartWayIsPickedUpOnItsImageAfterTheCleanup() async throws {
        let rig = try CycleRig()
        let stopped = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 3)
        #expect(stopped.stepsDone == ["prepare", "tool 1", "tool 2"])
        #expect(stopped.stepRunning == "tool 3")
        let halfBuilt = try #require(toolCacheFileIdentity(stopped.newImage))
        let firstSteps = rig.guest.steps.count

        let lock = try await rig.build()

        #expect(rig.diskutil.calls.count == 1)
        #expect(Array(rig.stepNames.dropFirst(firstSteps)) == ["prepare", "cleanup", "tool3", "tool4", "tool5", "python", "actions", "checks", "finish"])
        #expect(rig.prepareTexts.last?.contains("SAND_TCB_PICKUP=1\n") == true)
        #expect(rig.guest.texts.last { $0.contains("SAND_TCB_STEP=cleanup") }?.contains("SAND_TCB_LINES='3 4 5'\n") == true)
        #expect(toolCacheFileIdentity(rig.image)?.inode == halfBuilt.inode)
        #expect(lock.tools.count == 5)
        #expect(lock.startedAt == stopped.startedAt)
        #expect((lock.downloadSeconds ?? 0) >= stopped.downloadSeconds)
        #expect((lock.runningSeconds ?? 0) >= stopped.runningSeconds)
        #expect(lock.tools.prefix(2).allSatisfy { $0.seconds != nil })
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(rig.leftovers.isEmpty)
        #expect(rig.lines.count("tool cache build: picks up the build stopped part way at tool 3 on \(stopped.newImage); the 2 steps it finished stay done") == 1)
    }

    @Test func aBuildStoppedAgainAfterAPickUpCountsEachStepOnceAndNotTheCleanup() async throws {
        let rig = try CycleRig()
        try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 3)
        let again = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 5)
        #expect(again.stepsDone == ["prepare", "tool 1", "tool 2", "tool 3"])
        #expect(again.stepRunning == "tool 4")
    }

    // diskutil verifyVolume may run twice on a half-built image, each with a wait of its own, so prepare's own limit
    // does not end it first.
    @Test func aPickUpsPrepareMayTakeBothVerifyWaits() async throws {
        let rig = try CycleRig()
        try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 3)
        let ahead = Box(Duration.zero)
        rig.answers.update { $0["SAND_TCB_STEP=prepare"] = { _ in
            ahead.set(.seconds(Int(ToolCacheLimits().guestStep + ToolCacheBuilderGuest.verifyWait)))
            return succeeded("SAND_TCB user admin uid=501 gid=20\n")
        } }
        var environment = rig.environment()
        let start = ContinuousClock.now
        environment.clock = { start + ahead.get }
        let cycle = ToolCacheBuildCycle(target: rig.target, environment: environment)
        let prepared = try await cycle.prepare(previous: nil)
        _ = try await cycle.build(prepared, base: rig.base, slot: "in a free macOS slot")
        #expect(FileManager.default.fileExists(atPath: rig.image))
    }

    // A Python version's framework was on the stopped builder's own disk, so it installs again until the framework
    // step has copied it onto the volume.
    @Test func pythonVersionsInstallAgainOnAFreshBuilderUntilTheFrameworkStepRan() async throws {
        let rig = try CycleRig()
        try await rig.stopPartWay(at: "SAND_TCB_STEP=python", call: 1, stdout: "SAND_TCB python 3.12.10 pip=25.1 certifi=2025.1.31 OpenSSL 3.0.15\n")
        let firstSteps = rig.guest.steps.count

        let lock = try await rig.build()

        #expect(Array(rig.stepNames.dropFirst(firstSteps)) == ["prepare", "cleanup", "tool4", "python", "actions", "checks", "finish"])
        #expect(rig.guest.texts.last { $0.contains("SAND_TCB_STEP=cleanup") }?.contains("SAND_TCB_LINES='4'\n") == true)
        #expect(lock.python == .init(pip: "25.1", certifi: "2025.1.31"))
    }

    @Test func aRubyTheStoppedBuilderLeftOutStaysLeftOutWhenTheBuildIsPickedUp() async throws {
        let rig = try CycleRig()
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            succeeded(call == 5 ? "SAND_TCB skipped Ruby 3.4.7 needs Homebrew openssl@4, which this builder does not have\n" : "SAND_TCB installed Tool 1.0 4\n")
        } }
        try await rig.stopPartWay(at: "SAND_TCB_STEP=actions", call: 1, stdout: "SAND_TCB actions repositories=2 archives=2\n")
        let lock = try await rig.build()
        #expect(!lock.tools.contains { $0.tool == .ruby })
        #expect(lock.skipped.contains { $0.what == "Ruby 3.4.7" })
    }

    @Test func aCacheWithAScriptStartsAgainFromAnEmptyImageKeepingTheDownloads() async throws {
        let rig = try CycleRig(toolCache: .init(script: "make tools"))
        let stopped = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 2)
        let requests = rig.data.http.requested("https://github.com/").count

        _ = try await rig.build()

        #expect(rig.diskutil.calls.count == 2)
        #expect(!FileManager.default.fileExists(atPath: stopped.newImage))
        #expect(rig.prepareTexts.allSatisfy { !$0.contains("SAND_TCB_PICKUP=1\n") })
        #expect(rig.data.http.requested("https://github.com/").count == requests)
        #expect(rig.lines.count("tool cache build: the build stopped part way at tool 2 starts again from an empty image: github has a script, and sand cannot know what it had half written; the downloads stay") == 1)
    }

    @Test func aBuildWhoseListMovedSinceItStoppedStartsAgainFromAnEmptyImage() async throws {
        let rig = try CycleRig()
        var stopped = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 2)
        stopped.contentKey = "an older list"
        try stopped.write(to: rig.files.buildRecord)

        _ = try await rig.build()

        #expect(rig.diskutil.calls.count == 2)
        #expect(!FileManager.default.fileExists(atPath: stopped.newImage))
        #expect(rig.lines.count("starts again from an empty image: what the image would hold changed; the downloads stay") == 1)
    }

    @Test func aHalfBuiltImageThatFailsVerifyVolumeStartsAgainFromAnEmptyImageInTheSameSlot() async throws {
        let rig = try CycleRig()
        let stopped = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 2)
        rig.answers.update { $0["SAND_TCB_STEP=prepare"] = { call in
            guard call != 2 else {
                throw ProcessRunnerError.failed(exitCode: 15, stdout: "", stderr: "SandToolCache-github did not pass diskutil verifyVolume: invalid extent", command: ["ssh"])
            }
            return succeeded("SAND_TCB user admin uid=501 gid=20\n")
        } }

        let lock = try await rig.build()

        #expect(rig.diskutil.calls.count == 2)
        #expect(rig.prepareTexts.count == 3)
        #expect(rig.prepareTexts[1].contains("SAND_TCB_PICKUP=1\n") && !rig.prepareTexts[2].contains("SAND_TCB_PICKUP=1\n"))
        #expect(!FileManager.default.fileExists(atPath: stopped.newImage))
        #expect(lock.image.inode == toolCacheFileIdentity(rig.image)?.inode)
        #expect(rig.lines.count("tool cache build: the half-built image \(stopped.newImage) did not pass diskutil verifyVolume (SandToolCache-github did not pass diskutil verifyVolume: invalid extent); the build starts again from an empty image") == 1)
    }

    @Test func aFailedBuildRemovesItsRecordAndItsImage() async throws {
        let rig = try CycleRig()
        try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 2)
        rig.fail("SAND_TCB_STEP=python", exitCode: 9, stderr: "Python 3.12.10 does not run from the volume")
        await #expect(throws: ToolCacheBuildFailure.self) {
            try await rig.build()
        }
        #expect(rig.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
    }

    // MARK: Through ToolCacheBuilds

    @Test func aDrainKeepsTheRecordAndTheBuildIsPickedUpWhenItIsDueAgain() async throws {
        let rig = try CycleRig()
        let reached = Box(false)
        rig.answers.update { $0["SAND_TCB_STEP=tool"] = { call in
            if call == 2 {
                reached.set(true)
                try await Task.sleep(for: .seconds(60))
            }
            return succeeded("SAND_TCB installed Tool 1.0 4\n")
        } }
        let builds = rig.builds()
        await builds.start()
        try await waitUntil("the host work") { await rig.phase(builds) == .ready }
        let claim = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        let base = rig.base
        let building = Task { await builds.build(claim, base: base, slot: "in a free macOS slot") }
        try await waitUntil("the second tool step") { reached.get }
        await builds.cancelAll(reason: "the drain to stop")
        await building.value
        #expect(ToolCacheAttempt.read(rig.directory)?.state == .cancelled)
        let record = try #require(ToolCacheBuildRecord.read(rig.files.buildRecord))
        #expect(rig.leftovers == [URL(fileURLWithPath: record.newImage).lastPathComponent])

        rig.answers.update { $0["SAND_TCB_STEP=tool"] = nil }
        await builds.endDrain()
        try await waitUntil("the host work again") { await rig.phase(builds) == .ready }
        #expect(ToolCacheBuildRecord.read(rig.files.buildRecord) == record)
        let again = try #require(await builds.claim(image: rig.image, by: rig.builderVM))
        await builds.build(again, base: base, slot: "in a free macOS slot")
        #expect(rig.prepareTexts.last?.contains("SAND_TCB_PICKUP=1\n") == true)
        #expect(rig.diskutil.calls.count == 1)
        #expect(toolCacheFileIdentity(rig.image) != nil)
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
    }

    @Test func aRecordOfAnotherConfigIsDiscardedWithItsImageWhenSandStarts() async throws {
        let rig = try CycleRig()
        var stopped = try await rig.stopPartWay(at: "SAND_TCB_STEP=tool", call: 2)
        stopped.fingerprint = "another config"
        try stopped.write(to: rig.files.buildRecord)
        guard case .held(let held) = ToolCacheGuard.acquire(root: rig.root, image: rig.image) else {
            Issue.record("expected the guard")
            return
        }
        held.release()
        let builds = rig.builds()
        await builds.start()
        #expect(!FileManager.default.fileExists(atPath: rig.files.buildRecord))
        #expect(!FileManager.default.fileExists(atPath: stopped.newImage))
        await builds.cancelAll(reason: "the stop")
    }

    // MARK: The claim

    private struct Leftover {
        let rig: CycleRig
        let record: ToolCacheBuildRecord

        init() throws {
            rig = try CycleRig()
            let newImage = rig.files.newImage("abc")
            try Data("half".utf8).writeUnsynced(to: URL(fileURLWithPath: newImage))
            try FileManager.default.createDirectory(at: rig.files.share("abc"), withIntermediateDirectories: true)
            record = ToolCacheBuildRecord(
                fingerprint: rig.spec.fingerprint, contentKey: "k", builderVM: rig.builderVM, base: "golden", platform: "macos-arm64", majors: [26],
                newImage: newImage, stepsDone: ["prepare", "tool 1"], startedAt: Date(timeIntervalSince1970: 0), downloadSeconds: 1, buildTimeout: 5_400
            )
            try record.write(to: rig.files.buildRecord)
            try StateFile.prepare(rig.directory, privateParent: true)
            try Data(rig.image.utf8).writeUnsynced(to: rig.directory.appendingPathComponent("image"))
        }

        var leftovers: ToolCacheLeftovers {
            ToolCacheLeftovers(root: rig.root, tart: Tart(processRunner: rig.host, logger: Logger(label: "test", minimumLevel: .critical)), attachment: .flockOnly, logger: rig.environment().logger)
        }

        var kept: (image: Bool, record: Bool, builder: Bool, share: Bool) {
            (
                FileManager.default.fileExists(atPath: record.newImage), FileManager.default.fileExists(atPath: rig.files.buildRecord),
                rig.host.isListed(rig.builderVM), FileManager.default.fileExists(atPath: rig.files.share("abc").path)
            )
        }
    }

    @Test func theCleanupKeepsAMatchingRecordsImageAndDeletesABuilderThatRunsWithNoGuardHeld() async throws {
        let l = try Leftover()
        l.rig.host.place(l.rig.builderVM, running: true)
        await l.leftovers.cleanAll(listed: nil) { _ in .matching(l.rig.spec.fingerprint) }
        #expect(l.kept == (true, true, false, false))
    }

    @Test func theCleanupKeepsASuspendedBuilderForAMatchingRecord() async throws {
        let l = try Leftover()
        l.rig.host.placeSuspended(l.rig.builderVM)
        await l.leftovers.cleanAll(listed: nil) { _ in .matching(l.rig.spec.fingerprint) }
        #expect(l.kept == (true, true, true, false))
    }

    @Test func aRecordOfAnotherFingerprintIsDiscardedWithItsImageAndItsSuspendedBuilder() async throws {
        let l = try Leftover()
        l.rig.host.placeSuspended(l.rig.builderVM)
        await l.leftovers.cleanAll(listed: nil) { _ in .matching("another config") }
        #expect(l.kept == (false, false, false, false))
        #expect(l.rig.lines.count("removed what a stopped build left: VM \(l.rig.builderVM), file \(l.record.newImage), folder \(l.rig.files.share("abc").path), file \(l.rig.files.buildRecord)") == 1)
    }

    @Test func aRecordWhoseImageIsGoneIsRemoved() async throws {
        let l = try Leftover()
        unlink(l.record.newImage)
        await l.leftovers.cleanAll(listed: nil) { _ in .matching(l.rig.spec.fingerprint) }
        #expect(!FileManager.default.fileExists(atPath: l.rig.files.buildRecord))
    }

    // sand destroy is another writer: it leaves an image alone only while the record's builder is suspended.
    @Test(arguments: [true, false])
    func anotherWriterLeavesAClaimedImageAlone(suspended: Bool) async throws {
        let l = try Leftover()
        if suspended {
            l.rig.host.placeSuspended(l.rig.builderVM)
        } else {
            l.rig.host.place(l.rig.builderVM, running: false)
        }
        await l.leftovers.cleanAll(listed: nil) { _ in .claims }
        #expect(l.kept == (suspended, suspended, suspended, false))
    }

    @Test func tartListsASuspendedVM() async throws {
        let host = FakeVMHost(vmName: "slot", tracksClones: true)
        host.placeSuspended("sand-tool-cache-0123456789ab")
        host.place("other", running: true)
        let listed = try await Tart(processRunner: host, logger: Logger(label: "test", minimumLevel: .critical)).list()
        #expect(listed == [.init(name: "other", running: true), .init(name: "sand-tool-cache-0123456789ab", running: false, suspended: true)])
    }
}
