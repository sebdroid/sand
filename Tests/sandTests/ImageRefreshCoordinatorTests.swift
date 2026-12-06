import Foundation
import Synchronization
import Testing
@testable import sand

private actor FakeTart: ProcessRunning {
    enum Failure: Error {
        case pull
        case clone
    }

    private(set) var calls: [[String]] = []
    private(set) var overlaps: [String] = []
    private var cached: Set<String>
    private var failingPulls: Set<String> = []
    private var failingClones = false
    private var inFlight: [String: Int] = [:]
    private var gatedPulls: Set<String> = []
    private var startedPulls: Set<String> = []
    private var startedWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var gateWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(cached: Set<String> = []) {
        self.cached = cached
    }

    func failPulls(of image: String) {
        failingPulls.insert(image)
    }

    func failClones() {
        failingClones = true
    }

    func gatePulls(of image: String) {
        gatedPulls.insert(image)
    }

    func waitUntilPullStarted(of image: String) async {
        if startedPulls.contains(image) {
            return
        }
        await withCheckedContinuation { startedWaiters[image, default: []].append($0) }
    }

    func openGate(for image: String) {
        gatedPulls.remove(image)
        gateWaiters.removeValue(forKey: image)?.forEach { $0.resume() }
    }

    func count(_ command: String) -> Int {
        calls.filter { $0.first == command }.count
    }

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        calls.append(arguments)
        switch arguments.first {
        case "list" where arguments.contains("oci"):
            return ProcessResult(stdout: cached.sorted().joined(separator: "\n"), stderr: "", exitCode: 0)
        case "list":
            return ProcessResult(stdout: "[]", stderr: "", exitCode: 0)
        case "pull":
            let image = arguments[1]
            try await occupy(image) {
                startedPulls.insert(image)
                startedWaiters.removeValue(forKey: image)?.forEach { $0.resume() }
                if gatedPulls.contains(image) {
                    await withCheckedContinuation { gateWaiters[image, default: []].append($0) }
                }
                if failingPulls.contains(image) {
                    throw Failure.pull
                }
                cached.insert(image)
            }
        case "clone":
            try await occupy(arguments[1]) {
                if failingClones {
                    throw Failure.clone
                }
            }
        default:
            break
        }
        return ProcessResult(stdout: "", stderr: "", exitCode: 0)
    }

    nonisolated func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        throw ProcessRunnerError.invalidCommand
    }

    private func occupy(_ image: String, _ body: () async throws -> Void) async throws {
        if inFlight[image, default: 0] > 0 {
            overlaps.append(image)
        }
        inFlight[image, default: 0] += 1
        defer {
            inFlight[image, default: 0] -= 1
        }
        for _ in 0..<10 {
            await Task.yield()
        }
        try await body()
    }
}

private final class TestClock: Sendable {
    private let start = ContinuousClock.now
    private let elapsed = Mutex(0)

    func set(_ seconds: Int) {
        elapsed.withLock { $0 = seconds }
    }

    var now: @Sendable () -> ContinuousClock.Instant {
        { [self] in start + .seconds(elapsed.withLock { $0 }) }
    }
}

private let imageA = "ghcr.io/example/a:latest"
private let imageB = "ghcr.io/example/b:latest"
private let quiet = Logger(label: "test", minimumLevel: .critical)
private let listOCI = ["list", "--source", "oci", "--quiet"]

private func oci(_ image: String, refresh: String? = nil) -> Config.VMSource {
    Config.VMSource(type: .oci, image: image, name: nil, refresh: refresh)
}

private func quietTart(_ fake: FakeTart) -> Tart {
    Tart(processRunner: fake, logger: quiet)
}

private func coordinator(_ sources: [Config.VMSource], clock: TestClock = TestClock()) throws -> ImageRefreshCoordinator {
    try #require(ImageRefreshCoordinator(sources: sources, now: clock.now))
}

private func waitUntilQueued(_ coordinator: ImageRefreshCoordinator, _ image: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await waitUntil("a waiter queued for \(image)", sourceLocation: sourceLocation) { await coordinator.queuedCount(for: image) > 0 }
}

@Test(.removesTemporaryFolders) func noCoordinatorWhenNoImageRefreshes() {
    let sources = [
        oci(imageA, refresh: "never"),
        oci(imageB, refresh: "never"),
        Config.VMSource(type: .local, image: nil, name: "golden", refresh: "1d"),
    ]
    #expect(ImageRefreshCoordinator(sources: sources) == nil)
}

@Test(.removesTemporaryFolders) func onlyImagesWithARefreshGoThroughTheCoordinator() throws {
    let local = Config.VMSource(type: .local, image: nil, name: "golden", refresh: "always")
    let refresh = try coordinator([oci(imageA, refresh: "1d"), oci(imageB, refresh: "never"), local])
    #expect(refresh.refreshes(oci(imageA)))
    #expect(refresh.refreshes(oci("oci://\(imageA)")))
    #expect(!refresh.refreshes(oci(imageB)))
    #expect(!refresh.refreshes(local))
}

@Test(.removesTemporaryFolders) func alwaysPullsBeforeEveryCreation() async throws {
    let fake = FakeTart(cached: [imageA])
    let refresh = try coordinator([oci(imageA, refresh: "always")])
    for _ in 0..<3 {
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    #expect(await fake.calls == Array(repeating: ["pull", imageA], count: 3))
}

@Test(.removesTemporaryFolders) func intervalPullsOnFirstUseThenOnceDue() async throws {
    let fake = FakeTart(cached: [imageA])
    let clock = TestClock()
    let refresh = try coordinator([oci(imageA, refresh: "1d")], clock: clock)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(86_399)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(86_400)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.calls == [["pull", imageA], listOCI, ["pull", imageA]])
}

@Test(.removesTemporaryFolders) func notDueStillPullsAnImageThatWentMissing() async throws {
    let refresh = try coordinator([oci(imageA, refresh: "1d")])
    try await refresh.prepare(tart: quietTart(FakeTart(cached: [imageA])), source: imageA, logger: quiet)
    let evicted = FakeTart()
    try await refresh.prepare(tart: quietTart(evicted), source: imageA, logger: quiet)
    #expect(await evicted.calls == [listOCI, ["pull", imageA]])
}

@Test(.removesTemporaryFolders) func failedPullFallsBackToCachedImageAndRetriesAfterFiveMinutes() async throws {
    let fake = FakeTart(cached: [imageA])
    await fake.failPulls(of: imageA)
    let clock = TestClock()
    let refresh = try coordinator([oci(imageA, refresh: "1d")], clock: clock)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(299)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(300)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.calls == [["pull", imageA], listOCI, listOCI, ["pull", imageA], listOCI])
}

@Test(.removesTemporaryFolders) func retryAfterFailureIsNeverLaterThanTheInterval() async throws {
    let fake = FakeTart(cached: [imageA])
    await fake.failPulls(of: imageA)
    let clock = TestClock()
    let refresh = try coordinator([oci(imageA, refresh: "1m")], clock: clock)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(59)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.count("pull") == 1)
    clock.set(60)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.count("pull") == 2)
}

@Test(.removesTemporaryFolders) func alwaysFallsBackToCachedImageAndRetriesOnNextCreation() async throws {
    let fake = FakeTart(cached: [imageA])
    await fake.failPulls(of: imageA)
    let refresh = try coordinator([oci(imageA, refresh: "always")])
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.calls == [["pull", imageA], listOCI, ["pull", imageA], listOCI])
}

@Test(.removesTemporaryFolders) func failedPullWithoutCachedImageThrowsAndRetriesNextTime() async throws {
    let fake = FakeTart()
    await fake.failPulls(of: imageA)
    let refresh = try coordinator([oci(imageA, refresh: "1d")])
    await #expect(throws: FakeTart.Failure.pull) {
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    await #expect(throws: FakeTart.Failure.pull) {
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    #expect(await fake.calls == [["pull", imageA], listOCI, ["pull", imageA], listOCI])
}

@Test(.removesTemporaryFolders) func concurrentCreationsShareOneRefresh() async throws {
    let fake = FakeTart(cached: [imageA])
    let refresh = try coordinator([oci(imageA, refresh: "1d")])
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<12 {
            group.addTask {
                try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
            }
        }
        try await group.waitForAll()
    }
    #expect(await fake.count("pull") == 1)
    #expect(await fake.calls.filter { $0 == listOCI }.count == 11)
}

@Test(.removesTemporaryFolders) func pullAndCloneOfTheSameImageNeverOverlap() async throws {
    let fake = FakeTart(cached: [imageA, imageB])
    let refresh = try coordinator([oci(imageA, refresh: "always"), oci(imageB, refresh: "always")])
    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in 0..<24 {
            let image = index % 2 == 0 ? imageA : imageB
            group.addTask {
                try await refresh.prepare(tart: quietTart(fake), source: image, logger: quiet)
            }
            group.addTask {
                try await refresh.clone(tart: quietTart(fake), source: image, name: "vm-\(index)")
            }
        }
        try await group.waitForAll()
    }
    #expect(await fake.overlaps.isEmpty)
    #expect(await fake.count("pull") == 24)
    #expect(await fake.count("clone") == 24)
}

@Test(.removesTemporaryFolders) func pullOfOneImageBlocksOnlyClonesOfThatImage() async throws {
    let fake = FakeTart(cached: [imageA, imageB])
    await fake.gatePulls(of: imageA)
    let refresh = try coordinator([oci(imageA, refresh: "always"), oci(imageB, refresh: "always")])
    let pullA = Task {
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    await fake.waitUntilPullStarted(of: imageA)
    let cloneA = Task {
        try await refresh.clone(tart: quietTart(fake), source: imageA, name: "vm-a")
    }
    try await waitUntilQueued(refresh, imageA)
    try await refresh.clone(tart: quietTart(fake), source: imageB, name: "vm-b")
    try await refresh.clone(tart: quietTart(fake), source: "ghcr.io/example/other:latest", name: "vm-other")
    #expect(await !fake.calls.contains(["clone", imageA, "vm-a"]))
    await fake.openGate(for: imageA)
    try await pullA.value
    try await cloneA.value
    let calls = await fake.calls
    let pullIndex = try #require(calls.firstIndex(of: ["pull", imageA]))
    let cloneIndex = try #require(calls.firstIndex(of: ["clone", imageA, "vm-a"]))
    #expect(pullIndex < cloneIndex)
    #expect(calls.contains(["clone", imageB, "vm-b"]))
    #expect(await fake.overlaps.isEmpty)
}

@Test(.removesTemporaryFolders) func cancelledWaiterLeavesTheQueueWithoutTakingTheLock() async throws {
    let fake = FakeTart(cached: [imageA])
    await fake.gatePulls(of: imageA)
    let refresh = try coordinator([oci(imageA, refresh: "always")])
    let pull = Task {
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    await fake.waitUntilPullStarted(of: imageA)
    let waiter = Task {
        try await refresh.clone(tart: quietTart(fake), source: imageA, name: "cancelled")
    }
    try await waitUntilQueued(refresh, imageA)
    waiter.cancel()
    await #expect(throws: CancellationError.self) {
        try await waiter.value
    }
    #expect(await refresh.queuedCount(for: imageA) == 0)
    await fake.openGate(for: imageA)
    try await pull.value
    try await refresh.clone(tart: quietTart(fake), source: imageA, name: "next")
    #expect(await fake.calls == [["pull", imageA], ["clone", imageA, "next"]])
}

@Test(.removesTemporaryFolders) func cancelledBeforeAcquiringRunsNoCommands() async throws {
    let fake = FakeTart(cached: [imageA])
    let refresh = try coordinator([oci(imageA, refresh: "always")])
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    }
    await #expect(throws: CancellationError.self) {
        try await cancelled.value
    }
    #expect(await fake.calls.isEmpty)
    try await refresh.clone(tart: quietTart(fake), source: imageA, name: "next")
    #expect(await fake.calls == [["clone", imageA, "next"]])
}

@Test(.removesTemporaryFolders) func runnersSharingAnImageUseTheMostFrequentSetting() async throws {
    let fake = FakeTart(cached: [imageA])
    let clock = TestClock()
    let refresh = try coordinator([oci(imageA, refresh: "1d"), oci("oci://\(imageA)", refresh: "2h"), oci(imageA, refresh: "never")], clock: clock)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    clock.set(7_199)
    try await refresh.prepare(tart: quietTart(fake), source: "oci://\(imageA)", logger: quiet)
    clock.set(7_200)
    try await refresh.prepare(tart: quietTart(fake), source: imageA, logger: quiet)
    #expect(await fake.count("pull") == 2)

    let always = FakeTart(cached: [imageA])
    let alwaysWins = try coordinator([oci(imageA, refresh: "1d"), oci(imageA, refresh: "always")])
    try await alwaysWins.prepare(tart: quietTart(always), source: imageA, logger: quiet)
    try await alwaysWins.prepare(tart: quietTart(always), source: imageA, logger: quiet)
    #expect(await always.count("pull") == 2)
}

private func runCommands(source: Config.VMSource, imageRefresh: ImageRefreshCoordinator?, cached: Set<String>) async -> [[String]] {
    let fake = FakeTart(cached: cached)
    await fake.failClones()
    let tart = quietTart(fake)
    let vm = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
    let config = Config.RunnerConfig(name: "slot", vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil)
    let ending = firstFailureParking("slot", stopAfter: 1)
    let runner = Runner(
        tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(), config: config,
        shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
        control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil,
        imageRefresh: imageRefresh,
        budget: config.stopAfter.map { RunBudget(limit: $0) },
        parking: ending.parking, parkEndsRun: ending.parkEndsRun
    )
    #expect(await firstFailure(runner)?.hasPrefix("clone: ") == true)
    return await fake.calls
}

@Test(.removesTemporaryFolders) func runnerWithoutRefreshRunsTheSameCommandsAsBefore() async {
    let source = oci(imageA, refresh: "never")
    let imageRefresh = ImageRefreshCoordinator(sources: [source])
    #expect(imageRefresh == nil)
    let calls = await runCommands(source: source, imageRefresh: imageRefresh, cached: [imageA])
    #expect(calls == [listOCI, ["list", "--format", "json"], ["delete", "slot"], ["clone", imageA, "slot"]])
}

@Test(.removesTemporaryFolders) func runnerWithRefreshPullsBeforeCloning() async {
    let source = oci(imageA, refresh: "always")
    let calls = await runCommands(source: source, imageRefresh: ImageRefreshCoordinator(sources: [source]), cached: [imageA])
    #expect(calls == [["pull", imageA], ["list", "--format", "json"], ["delete", "slot"], ["clone", imageA, "slot"]])
}

@Test(.removesTemporaryFolders) func runnerWithLocalSourceNeverUsesTheCoordinator() async {
    let local = Config.VMSource(type: .local, image: nil, name: "golden", refresh: "always")
    let imageRefresh = ImageRefreshCoordinator(sources: [local, oci("golden", refresh: "always")])
    #expect(imageRefresh?.refreshes(local) == false)
    let calls = await runCommands(source: local, imageRefresh: imageRefresh, cached: [])
    #expect(calls == [["list", "--format", "json"], ["delete", "slot"], ["clone", "golden", "slot"]])
}

@Test(.removesTemporaryFolders) func aRefreshWithoutRoomForASecondCopyKeepsTheCachedImageAndPullsNothing() async throws {
    let lines = try LogLines()
    let logger = Logger(label: "test", minimumLevel: .info, sink: lines.sink)
    let fake = FakeTart(cached: [imageA])
    let tartHome = TemporaryFolders.path("tart")
    let cached = tartHome.appendingPathComponent("cache/OCIs/ghcr.io/example/a/latest")
    try FileManager.default.createDirectory(at: cached, withIntermediateDirectories: true)
    let reading = FakeDiskReading(freeBytes: DiskLimit.defaultReserveBytes + 10_000_000_000)
    reading.setAllocated(30_000_000_000, under: cached.resolvingSymlinksInPath())
    let disk = HostDisk(limit: DiskLimit(), reading: reading, tartHome: tartHome)
    let refresh = try coordinator([oci(imageA, refresh: "always")])

    try await refresh.prepare(tart: Tart(processRunner: fake, logger: quiet, pullGate: disk), source: imageA, logger: logger)

    #expect(await fake.count("pull") == 0)
    #expect(lines.count("refresh image \(imageA) failed: not pulling \(imageA) yet: a refresh needs 30 GB beside the cached copy, and /System/Volumes/Data has 10 GB free above host.disk.reserve 5 GB; using cached image") == 1)

    reading.set(freeBytes: DiskLimit.defaultReserveBytes + 40_000_000_000)
    try await refresh.prepare(tart: Tart(processRunner: fake, logger: quiet, pullGate: disk), source: imageA, logger: logger)
    #expect(await fake.count("pull") == 1)
}
