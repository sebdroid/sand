import Foundation
import Synchronization
import Testing
@testable import sand

/// Every `tart pull` waits until the test lets that image finish, and the order and overlap of pulls are kept.
private final class Pulls: Sendable {
    private struct State {
        var started: [String] = []
        var inFlight = 0
        var mostAtOnce = 0
        var finished: Set<String> = []
        var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    }

    private let state = Mutex(State())

    var started: [String] {
        state.withLock { $0.started }
    }

    var mostAtOnce: Int {
        state.withLock { $0.mostAtOnce }
    }

    func pull(_ arguments: [String]) async {
        let image = arguments.dropFirst().first ?? ""
        state.withLock {
            $0.started.append(image)
            $0.inFlight += 1
            $0.mostAtOnce = max($0.mostAtOnce, $0.inFlight)
        }
        await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                if state.finished.contains(image) {
                    return true
                }
                state.waiters[image, default: []].append(continuation)
                return false
            }
            if done {
                continuation.resume()
            }
        }
        state.withLock { $0.inFlight -= 1 }
    }

    func finish(_ images: String...) {
        let waiters = state.withLock { state in
            images.flatMap { image in
                state.finished.insert(image)
                return state.waiters.removeValue(forKey: image) ?? []
            }
        }
        waiters.forEach { $0.resume() }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandImageTests {
    private static let imageA = "ghcr.io/acme/macos-a:latest"
    private static let imageB = "ghcr.io/acme/macos-b:latest"
    private static let imageC = "ghcr.io/acme/macos-c:latest"

    private static func types(_ names: [String]) -> String {
        "runnerTypes:\n" + names.map { name in
            """
              - name: macos-\(name)
                vm:
                  source: { type: oci, image: ghcr.io/acme/macos-\(name):latest }
                  cache: { host: CACHE }
                healthCheck: { command: probe-health, interval: 3600, delay: 3600 }

            """
        }.joined()
    }

    private static func fixture(_ names: [String] = ["a", "b"], cached: [String] = []) async throws -> (SchedulerFixture, Pulls) {
        let f = try await SchedulerFixture(yaml: types(names) + SchedulerFixture.defaultGitHub)
        let pulls = Pulls()
        f.host.cacheOCI(cached)
        f.host.onTart("pull", pulls.pull)
        return (f, pulls)
    }

    private static func job(_ f: SchedulerFixture, _ id: Int, image name: String, route: Int, queuedFor age: TimeInterval = 60) -> DemandJob {
        f.job(id, queuedFor: age, labels: ["self-hosted", "macos-\(name)"], route: route)
    }

    @Test func anImageOnDiskIsUsedWhileAnotherDownloads() async throws {
        let (f, pulls) = try await Self.fixture(cached: [Self.imageB])
        f.demand.setJobs([Self.job(f, 7001, image: "b", route: 1)])

        await f.scheduler.tick()
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageA] }
        try await f.listen(session: 1, vm: "macos-b-od1")

        #expect(pulls.started == [Self.imageA])
        pulls.finish(Self.imageA)
    }

    // The first `tart list` is the check of the first image in config order, since nothing boots before the checks end.
    @Test func aFailedCheckStopsNoOtherCheckAndItsImageOnDiskIsStillServedWithoutAPull() async throws {
        let (f, pulls) = try await Self.fixture(["b", "c", "a"], cached: [Self.imageA, Self.imageB])
        f.host.failTart("list", times: 1)
        f.demand.setJobs([Self.job(f, 7001, image: "b", route: 0), Self.job(f, 7002, image: "a", route: 2)])

        await f.scheduler.tick()
        try await f.waitFor("two run.sh sessions") { f.sessions.count >= 2 }
        try await f.sessions.session(1).print("√ Listening for Jobs")
        try await f.sessions.session(2).print("√ Listening for Jobs")
        try await f.waitForPhase("macos-a-od1", "listening")
        try await f.waitForPhase("macos-b-od1", "listening")

        try await f.waitFor("the pull of c") { pulls.started == [Self.imageC] }
        pulls.finish(Self.imageC)
        #expect(pulls.started == [Self.imageC])
    }

    @Test func withNoJobWaitingImagesDownloadInConfigOrderOneAtATime() async throws {
        let (f, pulls) = try await Self.fixture(["a", "b", "c"])

        await f.scheduler.tick()
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageA] }
        pulls.finish(Self.imageA)
        try await f.waitFor("the pull of b") { pulls.started == [Self.imageA, Self.imageB] }
        pulls.finish(Self.imageB)
        try await f.waitFor("the pull of c") { pulls.started == [Self.imageA, Self.imageB, Self.imageC] }
        pulls.finish(Self.imageC)

        #expect(pulls.mostAtOnce == 1)
        #expect(f.lines.count(" first: job ") == 0)
    }

    @Test func theImageAWaitingJobNeedsIsDownloadedFirstAndItsJobBootsTheMomentItIsReady() async throws {
        let (f, pulls) = try await Self.fixture()
        f.demand.setJobs([Self.job(f, 7001, image: "b", route: 1)])
        await f.scheduler.step()
        try await f.waitFor("the job to wait for its image") {
            f.lines.count("job 7001: image \(Self.imageB) is not pulled yet") >= 1
        }

        await f.scheduler.tick()
        try await f.waitFor("the pull of b") { pulls.started == [Self.imageB] }
        #expect(f.lines.count("prepare image \(Self.imageB) first: job 7001 is waiting for it") == 1)
        #expect(f.log.count("tart clone") == 0)

        pulls.finish(Self.imageB)
        try await f.listen(session: 1, vm: "macos-b-od1")
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageB, Self.imageA] }
        pulls.finish(Self.imageA)

        #expect(pulls.mostAtOnce == 1)
    }

    @Test func aJobThatArrivesDuringADownloadGetsItsImageNext() async throws {
        let (f, pulls) = try await Self.fixture(["a", "b", "c"])
        await f.scheduler.tick()
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageA] }

        f.demand.setJobs([Self.job(f, 7001, image: "c", route: 2)])
        try await f.advance(.seconds(30))
        try await f.waitFor("the job to wait for its image") {
            f.lines.count("job 7001: image \(Self.imageC) is not pulled yet") >= 1
        }
        #expect(pulls.started == [Self.imageA])

        pulls.finish(Self.imageA)
        try await f.waitFor("the pull of c") { pulls.started == [Self.imageA, Self.imageC] }
        #expect(f.lines.count("prepare image \(Self.imageC) first: job 7001 is waiting for it") == 1)
        pulls.finish(Self.imageC)
        try await f.listen(session: 1, vm: "macos-c-od1")
        try await f.waitFor("the pull of b") { pulls.started == [Self.imageA, Self.imageC, Self.imageB] }
        pulls.finish(Self.imageB)

        #expect(pulls.mostAtOnce == 1)
    }

    @Test func aFailedDownloadDoesNotHoldUpAnImageAJobWaitsFor() async throws {
        let (f, pulls) = try await Self.fixture()
        f.host.failTart("pull", times: 1)
        f.demand.setJobs([Self.job(f, 7001, image: "a", route: 0, queuedFor: 120), Self.job(f, 7002, image: "b", route: 1)])
        await f.scheduler.step()
        try await f.waitFor("both jobs to wait for their images") {
            f.lines.count("job 7001: image \(Self.imageA) is not pulled yet") >= 1
                && f.lines.count("job 7002: image \(Self.imageB) is not pulled yet") >= 1
        }

        await f.scheduler.tick()
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageA] }
        #expect(f.lines.count("prepare image \(Self.imageA) first: job 7001 is waiting for it") == 1)
        pulls.finish(Self.imageA)

        try await f.waitFor("the pull of b") { pulls.started == [Self.imageA, Self.imageB] }
        #expect(f.lines.count("prepare image \(Self.imageA) failed") == 1)
        #expect(f.lines.count("prepare image \(Self.imageB) first: job 7002 is waiting for it") == 1)
        pulls.finish(Self.imageB)
        try await f.listen(session: 1, vm: "macos-b-od1")

        #expect(pulls.started == [Self.imageA, Self.imageB])
        #expect(pulls.mostAtOnce == 1)
        #expect(f.lines.count("job 7001: image \(Self.imageA) is not pulled yet") >= 1)
    }

    @Test func aRetryThatComesDueDuringADownloadGoesBeforeImagesNoJobNeeds() async throws {
        let (f, pulls) = try await Self.fixture(["a", "b", "c"])
        f.host.failTart("pull", times: 1)
        f.demand.setJobs([Self.job(f, 7001, image: "a", route: 0)])
        await f.scheduler.step()
        try await f.waitFor("the job to wait for its image") {
            f.lines.count("job 7001: image \(Self.imageA) is not pulled yet") >= 1
        }

        await f.scheduler.tick()
        try await f.waitFor("the pull of a") { pulls.started == [Self.imageA] }
        pulls.finish(Self.imageA)
        try await f.waitFor("the pull of b") { pulls.started == [Self.imageA, Self.imageB] }
        #expect(f.lines.count("prepare image \(Self.imageA) failed") == 1)

        try await f.advance(OnDemandScheduler.imageRetry + .seconds(1))
        #expect(pulls.started == [Self.imageA, Self.imageB])
        pulls.finish(Self.imageB)
        try await f.waitFor("the retry of a, then the pull of c") { pulls.started.count == 4 }
        #expect(pulls.started == [Self.imageA, Self.imageB, Self.imageA, Self.imageC])
        #expect(f.lines.count("prepare image \(Self.imageA) first: job 7001 is waiting for it") == 2)
        try await f.listen(session: 1, vm: "macos-a-od1")
        pulls.finish(Self.imageC)
        #expect(pulls.mostAtOnce == 1)
    }
}
