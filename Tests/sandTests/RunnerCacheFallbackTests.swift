import Foundation
import Testing
@testable import sand

// The way a VM gets the runner cache: its own tag first, the default tag for an image that cannot mount the own tag
// without root, and the copy, chosen from what earlier boots of the image showed.
@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct RunnerCacheFallbackTests {
    private static let vm = OnDemandFixture.vm
    private static let macOS = "Darwin\narm64\n"
    private static let linux = "Linux\naarch64\n"
    private static let copied = "admin@10.0.0.2:actions-runner.tar.gz"
    private static let imageWritten = Date(timeIntervalSince1970: 1_800_000_000)

    private let cache: URL
    private let facts: ImageFactsStore

    init() async throws {
        cache = try await runnerArchiveCache(in: try TemporaryFolders.make("cache"), platforms: ["osx-arm64", "linux-arm64"])
        facts = ImageFactsStore(directory: try TemporaryFolders.make("images"), sandVersion: "test")
    }

    // Every fixture's source image has the same config.json time, so its boots share one facts file.
    private func fixture(guest: String = "macos", mounts: [Config.DirectoryMount] = [], lines: LogLines) async throws -> OnDemandFixture {
        let f = try await OnDemandFixture(
            cache: cache,
            runnerCache: .linked,
            guest: guest,
            mounts: mounts,
            uname: guest == "macos" ? Self.macOS : Self.linux,
            facts: facts,
            logSink: lines.sink
        )
        let config = f.detectorHome.appendingPathComponent("vms/golden/config.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"os":"\#(guest == "macos" ? "darwin" : "linux")"}"#.utf8).writeUnsynced(to: config)
        try FileManager.default.setAttributes([.modificationDate: Self.imageWritten], ofItemAtPath: config.path)
        return f
    }

    private var key: String {
        "golden-\(Int(Self.imageWritten.timeIntervalSince1970))"
    }

    private func tree(_ platform: String = "osx-arm64") throws -> String {
        let tarball = try verifiedTarball(in: cache, platform: platform)
        return cache.appendingPathComponent(RunnerCache.treeName(platform: platform, version: tarball.version, digest: tarball.digest)).path
    }

    private func runUntilListening(_ fixture: OnDemandFixture) async throws {
        let task = await fixture.start()
        try await fixture.waitFor("run.sh") { [log = fixture.log] in log.count("run.sh started") == 1 }
        fixture.listener.end(exitCode: 0)
        await task.value
    }

    private func failMount(_ fixture: OnDemandFixture, code: Int32, stderr: String) {
        fixture.host.onExec(RunnerShare.name) { _ in
            throw ProcessRunnerError.failed(exitCode: code, stdout: "", stderr: stderr, command: ["ssh"])
        }
    }

    private func store(_ mount: ImageFacts.RunnerCache.Mount, message: String = "mounting the runner share needs root in this guest, and it has no passwordless sudo") {
        _ = facts.update(key) {
            $0.runnerCache = .init(mount: mount, code: 8, message: message, since: Date(), sandVersion: "test", failures: 2)
        }
    }

    @Test func aMacOSVMGetsTheTreeOnItsOwnTagEvenWithAWritableFolder() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let data = try TemporaryFolders.make("data")
        store(.ownTag)
        let f = try await fixture(mounts: [.init(hostPath: data.path, name: "data", mode: .rw)], lines: lines)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics", "--dir", "data:\(data.path)", "--dir", "\(try tree()):ro,tag=sand-actions-runner"]])
        #expect(f.host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos))'"))
        #expect(!f.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("VM \(Self.vm) runner linked from the runner cache (own tag) in ") == 1)
        #expect(lines.count("runner cache:") == 0)
    }

    @Test func defaultTagFactsGiveTheNamedFolderToAVMWithoutAWritableFolder() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        store(.defaultTag)
        let f = try await fixture(mounts: [.init(hostPath: try TemporaryFolders.make("tools").path, name: "tools", mode: .ro)], lines: lines)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments.first?.last == "sand-actions-runner:\(try tree()):ro")
        #expect(f.host.remoteCommands.contains("/bin/bash -lc '\(RunnerShare.assembleCommand(guest: .macos, attachment: .defaultTag))'"))
        #expect(!f.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("VM \(Self.vm) runner linked from the runner cache (default tag) in ") == 1)
    }

    @Test func defaultTagFactsGiveTheCopyToAVMWithAWritableFolder() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let data = try TemporaryFolders.make("data")
        store(.defaultTag)
        let f = try await fixture(mounts: [.init(hostPath: data.path, name: "data", mode: .rw)], lines: lines)

        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics", "--dir", "data:\(data.path)"]])
        #expect(f.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: VM \(Self.vm) cannot mount the runner cache on its own tag (mounting the runner share needs root in this guest, and it has no passwordless sudo) and has the writable mount \(data.path); sand copies the runner in rather than put the runner cache on the same device as a writable folder") == 1)
    }

    // An image whose shared folder on the default tag never appears gets the copy after two such boots in a row, so
    // later boots do not wait for it; a boot that links from it starts the count again.
    @Test func twoDefaultTagBootsWithoutTheFolderStoreTheCopy() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        store(.defaultTag)
        let reason = "the runner share is not readable in the guest (no /Volumes/My Shared Files after 30 seconds)"
        let line = "runner cache: VM \(Self.vm) cannot use the runner cache (\(reason)); copying the runner in"

        let first = try await fixture(lines: lines)
        failMount(first, code: 3, stderr: "no /Volumes/My Shared Files after 30 seconds\n")
        try await runUntilListening(first)
        #expect(facts.load(key)?.runnerCache?.mount == .defaultTag)
        #expect(facts.load(key)?.runnerCache?.defaultTagFailures == 1)

        let linked = try await fixture(lines: lines)
        try await runUntilListening(linked)
        #expect(facts.load(key)?.runnerCache?.defaultTagFailures == nil)

        for _ in 0..<2 {
            let f = try await fixture(lines: lines)
            failMount(f, code: 3, stderr: "no /Volumes/My Shared Files after 30 seconds\n")
            try await runUntilListening(f)
        }
        let stored = try #require(facts.load(key)?.runnerCache)
        #expect(stored.mount == .copy)
        #expect(stored.message == reason)
        #expect(lines.count(line) == 3)
        #expect(lines.count("\(line). sand copies for image golden until it changes") == 1)

        let copied = try await fixture(lines: lines)
        try await runUntilListening(copied)
        #expect(copied.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        #expect(copied.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("\(line). sand copies for image golden until it changes") == 2)
    }

    @Test func aTagTheGuestDoesNotSeeIsTheMacsFaultAndIsNotRemembered() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(lines: lines)
        failMount(f, code: 7, stderr: "mount_virtiofs: fs_tag sand-actions-runner not found\n")
        f.host.onExec("AppleVirtIOFSTag") { _ in succeeded("|   \"AppleVirtIOFSTag\" = \"com.apple.virtio-fs.automount\"\n") }

        try await runUntilListening(f)

        #expect(f.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("runner cache:") == 1)
        #expect(lines.count("runner cache: VM \(Self.vm) did not see the device sand-actions-runner (fs_tag not found); this is a fault on the Mac's side, so nothing is remembered about the image. Tags the guest sees: com.apple.virtio-fs.automount") == 1)
        let stored = try #require(facts.load(key)?.runnerCache)
        #expect(stored.mount == .ownTag)
        #expect(stored.failures == 0)
    }

    @Test func twoBootsThatNeedRootStoreTheDefaultTagForTheImage() async throws {
        let refused = "mount_virtiofs: Operation not permitted\n"
        let reason = "mounting the runner share needs root in this guest, and it has no passwordless sudo (mount_virtiofs: Operation not permitted)"

        let firstLines = try LogLines()
        defer { firstLines.remove() }
        let first = try await fixture(lines: firstLines)
        failMount(first, code: 8, stderr: refused)
        try await runUntilListening(first)
        #expect(firstLines.count("runner cache: VM \(Self.vm) cannot use the runner cache (\(reason)); copying the runner in") == 1)
        #expect(facts.load(key)?.runnerCache?.mount == .ownTag)
        #expect(facts.load(key)?.runnerCache?.failures == 1)

        let secondLines = try LogLines()
        defer { secondLines.remove() }
        let second = try await fixture(lines: secondLines)
        failMount(second, code: 8, stderr: refused)
        try await runUntilListening(second)
        #expect(secondLines.count("runner cache: VM \(Self.vm) cannot mount the runner cache on its own tag (\(reason)); image golden uses the shared folder on the default tag until it changes") == 1)
        #expect(second.host.remoteCommands.contains(Self.copied))
        #expect(facts.load(key)?.runnerCache?.mount == .defaultTag)

        let thirdLines = try LogLines()
        defer { thirdLines.remove() }
        let third = try await fixture(lines: thirdLines)
        try await runUntilListening(third)
        #expect(third.host.tartRunArguments.first?.last == "sand-actions-runner:\(try tree()):ro")
        #expect(!third.host.remoteCommands.contains(Self.copied))
    }

    @Test func anotherFailureInBetweenStartsTheCountAgain() async throws {
        for (code, stderr) in [(Int32(8), "mount_virtiofs: Operation not permitted\n"), (3, "head: no such file\n"), (8, "mount_virtiofs: Operation not permitted\n")] {
            let lines = try LogLines()
            defer { lines.remove() }
            let f = try await fixture(lines: lines)
            failMount(f, code: code, stderr: stderr)
            try await runUntilListening(f)
            #expect(f.host.tartRunArguments.first?.last?.hasSuffix(":ro,tag=sand-actions-runner") == true)
        }
        #expect(facts.load(key)?.runnerCache?.mount == .ownTag)
        #expect(facts.load(key)?.runnerCache?.failures == 1)
    }

    @Test func twoLinuxBootsWithoutPasswordlessSudoStoreTheCopy() async throws {
        for _ in 0..<2 {
            let lines = try LogLines()
            defer { lines.remove() }
            let f = try await fixture(guest: "linux", lines: lines)
            failMount(f, code: 5, stderr: "sudo: a password is required\n")
            try await runUntilListening(f)
        }
        #expect(facts.load(key)?.runnerCache?.mount == .copy)

        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(guest: "linux", lines: lines)
        try await runUntilListening(f)

        #expect(f.host.tartRunArguments == [["run", Self.vm, "--no-graphics"]])
        #expect(f.host.remoteCommands.contains(Self.copied))
        #expect(lines.count("runner cache: VM \(Self.vm) cannot use the runner cache (mounting the runner share needs passwordless sudo in the guest (sudo: a password is required)); copying the runner in. sand copies for image golden until it changes") == 1)
    }

    // The type failures reported up to the runner's Listening for Jobs, which is the VM's success.
    private func typeFailuresUntilListening(_ fixture: OnDemandFixture) async throws -> [RunnerReport] {
        let task = await fixture.start()
        try await fixture.waitFor("run.sh") { [log = fixture.log] in log.count("run.sh started") == 1 }
        fixture.listener.print("√ Listening for Jobs")
        try await fixture.waitForPhase("listening")
        let failures = fixture.reports.all.filter { if case .typeFailed = $0 { true } else { false } }
        fixture.listener.end(exitCode: 0)
        await task.value
        return failures
    }

    // A refused mount on the own tag leaves the VM booting with the copy, so nothing fails and nothing counts toward
    // a park.
    @Test(arguments: [(Int32(8), "mount_virtiofs: Operation not permitted\n"), (7, "mount_virtiofs: fs_tag sand-actions-runner not found\n"), (6, "mount_virtiofs: failed\n")])
    func aRefusedOwnTagCopiesTheRunnerAndCountsNothing(code: Int32, stderr: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(lines: lines)
        failMount(f, code: code, stderr: stderr)

        #expect(try await typeFailuresUntilListening(f).isEmpty)
        #expect(f.host.remoteCommands.contains(Self.copied))
    }

    // What the guest says only informs later boots of the image, so a facts step that fails neither fails the boot nor
    // counts toward a park.
    @Test func aFactsStepThatFailsNeverFailsTheBoot() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(lines: lines)
        f.host.onExec("sw_vers") { _ in
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "sw_vers: not found\n", command: ["ssh"])
        }

        #expect(try await typeFailuresUntilListening(f).isEmpty)
        #expect(f.host.callCount("sw_vers") == 1)
        #expect(facts.load(key)?.macOS == nil)
    }

    @Test func eachBootRecordsWhatTheGuestSays() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(lines: lines)
        f.host.onExec("sw_vers") { _ in succeeded("os=Darwin\nversion=26.6.2\nsudo=yes\n") }

        try await runUntilListening(f)

        let stored = try #require(facts.load(key))
        #expect(stored.macOS == "26.6.2")
        #expect(stored.sudo == true)
        #expect(facts.lastSystem(for: Config.VMSource(type: .local, image: nil, name: "golden")) == .init(macOS: "26.6.2", os: nil))
        let remote = f.host.remoteCommands
        let step = try #require(remote.firstIndex(of: "/bin/bash -lc '\(ImageFacts.stepCommand)'"))
        #expect(step < (remote.firstIndex { $0.contains(RunnerShare.name) } ?? -1))
    }

    // A new copy of the image that lands while a VM of the older one boots never gets the older one's system.
    @Test func aBootRecordsWhatTheGuestSaysForTheCopyItWasClonedFrom() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(lines: lines)
        let config = f.detectorHome.appendingPathComponent("vms/golden/config.json")
        let pulled = Self.imageWritten.addingTimeInterval(3_600)
        f.host.onTart("ip") { _ in try? FileManager.default.setAttributes([.modificationDate: pulled], ofItemAtPath: config.path) }
        f.host.onExec("sw_vers") { _ in succeeded("os=Darwin\nversion=26.6.2\nsudo=yes\n") }

        try await runUntilListening(f)

        #expect(facts.load(key)?.macOS == "26.6.2")
        #expect(facts.load("golden-\(Int(pulled.timeIntervalSince1970))")?.macOS == nil)
    }
}
