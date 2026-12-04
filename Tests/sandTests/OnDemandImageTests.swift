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

@Suite(.timeLimit(.minutes(1)))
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
}
