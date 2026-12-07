import Foundation
import Synchronization
import Testing
@testable import sand

private actor RecordingTart: ProcessRunning {
    enum Failure: Error {
        case clone
    }

    private(set) var calls: [[String]] = []
    private let cached: Set<String>

    init(cached: Set<String>) {
        self.cached = cached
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
        case "clone":
            throw Failure.clone
        default:
            return ProcessResult(stdout: "", stderr: "", exitCode: 0)
        }
    }

    nonisolated func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        throw ProcessRunnerError.invalidCommand
    }
}

private final class ManualClock: Sendable {
    private let start = ContinuousClock.now
    private let elapsed = Mutex(0)

    func set(_ seconds: Int) {
        elapsed.withLock { $0 = seconds }
    }

    var now: @Sendable () -> ContinuousClock.Instant {
        { [self] in start + .seconds(elapsed.withLock { $0 }) }
    }
}

private let image = "ghcr.io/example/a:latest"
private let quiet = Logger(label: "test", minimumLevel: .critical)

private func oci(refresh: String?) -> Config.VMSource {
    Config.VMSource(type: .oci, image: image, name: nil, refresh: refresh)
}

private func runner(_ name: String, _ source: Config.VMSource) -> Config.RunnerConfig {
    let vm = Config.VM(source: source, hardware: nil, mounts: [], run: .default, diskSizeGb: nil, ssh: .standard)
    return Config.RunnerConfig(name: name, vm: vm, provisioner: .init(type: .script, script: .init(run: "true"), github: nil), preRun: nil, postRun: nil, stopAfter: 1, healthCheck: nil)
}

// Each type gets a script entry of its own, so every type keeps a VM warm.
private func issues(_ types: [(name: String, source: String)]) throws -> [ConfigValidationIssue] {
    let yaml = "runnerTypes:\n" + types.map { "  - { name: \($0.name), vm: { source: \($0.source) } }\n" }.joined()
        + "script:\n" + types.map { "  - { name: \($0.name)-slot, runnerType: \($0.name), run: \"true\" }\n" }.joined()
    return ConfigValidator().validate(try Config.load(data: Data(yaml.utf8)))
}

private func ociText(refresh: String?) -> String {
    "{ type: oci, image: \(image)" + (refresh.map { ", refresh: \($0)" } ?? "") + " }"
}

private func firstRunCommands(source: Config.VMSource) async -> [[String]] {
    let fake = RecordingTart(cached: [image])
    let tart = Tart(processRunner: fake, logger: quiet)
    let imageRefresh = ImageRefreshCoordinator(sources: [source])
    let ending = firstFailureParking("slot", stopAfter: 1)
    let slot = Runner(
        tart: tart, github: nil, provisioner: GitHubProvisioner(), runnerVersionResolver: GitHubRunnerVersionResolver(),
        runnerCache: RunnerCache(), config: runner("slot", source),
        shutdownCoordinator: VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: quiet), logger: quiet),
        control: RunnerControl(), vmName: "slot", logLabel: "slot", logLevel: .critical, logSink: nil,
        imageRefresh: imageRefresh?.refreshes(source) == true ? imageRefresh : nil,
        budget: RunBudget(limit: 1), parking: ending.parking, parkEndsRun: ending.parkEndsRun
    )
    #expect(await firstFailure(slot)?.hasPrefix("clone: ") == true)
    return await fake.calls
}

@Test(.removesTemporaryFolders) func unsetRefreshPullsBeforeCloning() async {
    let calls = await firstRunCommands(source: oci(refresh: nil))
    #expect(calls == [["pull", image], ["list", "--format", "json"], ["delete", "slot"], ["clone", image, "slot"]])
}

@Test(.removesTemporaryFolders) func neverRestoresThePullOnlyWhenMissingPath() async {
    #expect(ImageRefreshCoordinator(sources: [oci(refresh: "never")]) == nil)
    let calls = await firstRunCommands(source: oci(refresh: "never"))
    #expect(calls == [["list", "--source", "oci", "--quiet"], ["list", "--format", "json"], ["delete", "slot"], ["clone", image, "slot"]])
}

@Test(.removesTemporaryFolders) func unsetRefreshPullsAgainEveryHour() async throws {
    let fake = RecordingTart(cached: [image])
    let tart = Tart(processRunner: fake, logger: quiet)
    let clock = ManualClock()
    let refresh = try #require(ImageRefreshCoordinator(sources: [oci(refresh: nil)], now: clock.now))
    try await refresh.prepare(tart: tart, source: image, logger: quiet)
    clock.set(3_599)
    try await refresh.prepare(tart: tart, source: image, logger: quiet)
    #expect(await fake.count("pull") == 1)
    clock.set(3_600)
    try await refresh.prepare(tart: tart, source: image, logger: quiet)
    #expect(await fake.count("pull") == 2)
}

@Test(.removesTemporaryFolders) func unsetRefreshOnALocalSourceDoesNotWarn() throws {
    #expect(try issues([("slot", "{ type: local, name: golden }")]).isEmpty)
    #expect(ImageRefreshCoordinator(sources: [Config.VMSource(type: .local, image: nil, name: "golden", refresh: nil)]) == nil)
    #expect(try issues([("slot", "{ type: local, name: golden, refresh: 1h }")]) == [
        .init(severity: .warning, message: "runnerType slot: vm.source.refresh only applies to oci sources and is ignored for local sources."),
    ])
}

@Test(.removesTemporaryFolders) func unsetRefreshNextToAnHourlyRunnerDoesNotWarn() throws {
    #expect(try issues([("a", ociText(refresh: nil)), ("b", ociText(refresh: "1h"))]).isEmpty)
    #expect(try issues([("a", ociText(refresh: nil)), ("b", ociText(refresh: "60m"))]).isEmpty)
}

@Test(.removesTemporaryFolders, arguments: ["1d", "never"])
func unsetRefreshNextToADifferentValueWarns(other: String) throws {
    #expect(try issues([("a", ociText(refresh: nil)), ("b", ociText(refresh: other))]) == [
        .init(
            severity: .warning,
            message: "runners sharing image \(image) set different vm.source.refresh values (a: 1h, b: \(other)); they share one schedule, so the most frequent one applies to all of them."
        ),
    ])
}
