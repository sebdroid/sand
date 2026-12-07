import Foundation
import Synchronization
import Testing
@testable import sand

private let summary = """
    SAND_TC volume mounted=by-itself waited=2s
    SAND_TC linked tools=1 python=1 frameworks=1 actions=1 kept=0 failed=0
    SAND_TC folder tools /Users/runner/hostedtoolcache
    SAND_TC folder actions /Users/runner/actionarchivecache
    SAND_TC appended /Users/admin/.bash_profile

    """

/// A warm runner over the fake host, with a Tart home, an image and a log.
private struct WarmStep {
    let tartHome: URL
    let image: String
    let lines: LogLines
    let log = EventLog()
    let host: FakeVMHost

    init() throws {
        tartHome = try TemporaryFolders.make("tart")
        image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try Data("image".utf8).write(to: URL(fileURLWithPath: image))
        lines = try LogLines()
        host = FakeVMHost(vmName: "slot", tartHome: tartHome, log: log)
        host.onExec("echo pre") { [log] _ in
            log.append("preRun")
            return succeeded()
        }
        host.onStart("job.sh") { [log] _ in
            log.append("job")
            return ProcessHandle(waitAsync: { succeeded() }, terminate: {})
        }
    }

    func onStep(_ answer: @escaping @Sendable () throws -> ProcessResult) {
        host.onExec("SAND_TC_ROOT") { [log] _ in
            log.append("tool cache step")
            return try answer()
        }
    }

    func run(guest: String? = nil, image: String? = nil) async throws {
        try await makeRunner(
            host: host, provisionerRun: "./job.sh", preRun: "echo pre", logLevel: .debug, logSink: lines.sink,
            guest: guest, toolCache: Config.ToolCache(image: image ?? self.image)
        ).run()
    }

    var stepCommands: [String] {
        host.execCommands.filter { $0.contains("SAND_TC_ROOT") }
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ToolCacheGuestStepTests {
    @Test func theFixedScriptRunsOnceSSHAnswersAndBeforePreRun() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run()

        let order = ["tart run slot", "tool cache step", "preRun", "job"].map { w.log.first($0) }
        #expect(order.allSatisfy { $0 != nil })
        #expect(order.compactMap { $0 } == order.compactMap { $0 }.sorted())
        let escaped = ToolCacheGuest.script.replacingOccurrences(of: "'", with: "'\"'\"'")
        #expect(w.stepCommands == ["/bin/bash -lc '\(escaped)'"])
    }

    @Test func whatTheStepLinkedIsLoggedAsCounts() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("SAND_TC note python skipped: sudo -n does not work for this user\n" + summary) }

        try await w.run()

        #expect(w.lines.count("[info] host.slot VM slot tool cache volume: mounted=by-itself waited=2s") == 1)
        #expect(w.lines.count("[info] host.slot VM slot tool cache linked: tools 1, python 1, frameworks 1, actions 1, kept 0, failed 0 (") == 1)
        #expect(w.lines.count("[info] host.slot VM slot tool cache folders: tools /Users/runner/hostedtoolcache, actions /Users/runner/actionarchivecache; exports appended to /Users/admin/.bash_profile") == 1)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache: python skipped: sudo -n does not work for this user") == 1)
    }

    @Test func entriesThatCouldNotBeLinkedAreAWarning() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("SAND_TC linked tools=1 python=0 frameworks=0 actions=0 kept=0 failed=2\n") }

        try await w.run()

        #expect(w.lines.count("[warning] host.slot VM slot tool cache: 2 entries could not be linked; those download as before") == 1)
    }

    @Test func aFailingStepIsOneWarningWithItsReasonAndTheJobStillRuns() async throws {
        let w = try WarmStep()
        w.onStep {
            throw ProcessRunnerError.failed(exitCode: 3, stdout: "", stderr: "SandToolCache did not appear within 30s\n", command: ["ssh"])
        }

        // stopAfter 1: a run that failed or charged a backoff would end run() with an error.
        try await w.run()

        #expect(w.log.first("job") != nil)
        #expect(w.lines.count("[warning] host.slot VM slot tool cache is not available for this job: the volume SandToolCache is not mounted in the guest (SandToolCache did not appear within 30s); setup actions download as before") == 1)
        #expect(w.lines.lines.filter { $0.contains("[warning]") && $0.contains("tool cache") }.count == 1)
    }

    @Test func aStepThatPrintsNoSummaryIsOneWarning() async throws {
        let w = try WarmStep()
        w.onStep { succeeded("") }

        try await w.run()

        #expect(w.lines.count("[warning] host.slot VM slot tool cache is not available for this job: the guest step printed no summary; setup actions download as before") == 1)
        #expect(w.log.first("job") != nil)
    }

    @Test func aStepThatACancelledBootStopsIsNoWarning() async throws {
        let w = try WarmStep()
        w.onStep { throw CancellationError() }

        try await w.run()

        #expect(w.lines.lines.filter { $0.contains("[warning]") && $0.contains("tool cache") }.isEmpty)
        #expect(w.lines.count("[debug] host.slot VM slot tool cache step stopped: the boot was cancelled") == 1)
    }

    @Test func aLinuxGuestGetsNoStep() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run(guest: "linux")

        #expect(w.stepCommands.isEmpty)
        #expect(w.lines.count("tool cache") == 0)
    }

    @Test func aVMThatBootsWithoutTheCloneGetsNoStep() async throws {
        let w = try WarmStep()
        w.onStep { succeeded(summary) }

        try await w.run(image: w.image + ".missing")

        #expect(w.stepCommands.isEmpty)
        #expect(w.log.first("job") != nil)
    }

    @Test func anOnDemandVMRunsTheStepBeforeItsRunner() async throws {
        let tartHome = try TemporaryFolders.make("tart")
        let image = try TemporaryFolders.make("images").appendingPathComponent("tool-cache.img").path
        try Data("image".utf8).write(to: URL(fileURLWithPath: image))
        let f = try await OnDemandFixture(tartHome: tartHome, toolCache: Config.ToolCache(image: image))
        f.host.onExec("SAND_TC_ROOT") { [log = f.log] _ in
            log.append("tool cache step")
            return succeeded(summary)
        }

        try await f.startListening()

        let step = try f.index("tool cache step")
        #expect(try f.index("tart run \(OnDemandFixture.vm)") < step)
        #expect(step < (try f.index("run.sh started")))
        #expect(f.host.execCommands.filter { $0.contains("SAND_TC_ROOT") }.count == 1)
    }
}
