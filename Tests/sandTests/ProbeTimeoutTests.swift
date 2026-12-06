import Foundation
import Testing
@testable import sand

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellationsStorage = 0
    private var timesStorage: [Date] = []

    var cancellations: Int { lock.withLock { cancellationsStorage } }
    var times: [Date] { lock.withLock { timesStorage } }

    func recordCancellation() {
        lock.withLock { cancellationsStorage += 1 }
    }

    func recordTime() {
        lock.withLock { timesStorage.append(Date()) }
    }
}

private let healthCheckMarker = "__SAND_HEALTHCHECK_EXIT_CODE__"
private let threeProbeErrors = "health check: probe failed 3 times in a row"
private let fastHealthCheck = Config.HealthCheck(command: "true", interval: 0.05, delay: 0)

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ProbeTimeoutTests {
    @Test func runWithTimeoutReturnsTheValue() async throws {
        let value = try await runWithTimeout(5) { 42 }
        #expect(value == 42)
    }

    @Test func runWithTimeoutCancelsSlowWork() async throws {
        let recorder = Recorder()
        let started = ContinuousClock.now

        let error = await #expect(throws: TimeoutError.self) {
            try await runWithTimeout(0.1) {
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    recorder.recordCancellation()
                    throw error
                }
            }
        }

        #expect(error?.seconds == 0.1)
        #expect(recorder.cancellations == 1)
        #expect(ContinuousClock.now - started < .seconds(1_800))
    }

    // run(wait: true) is start and then waitAsync, split here so the timeout starts once the shell runs.
    @Test func runWithTimeoutTerminatesTheProcess() async throws {
        let pidFile = try TemporaryFolders.make("pid").appendingPathComponent("pid").path
        let handle = try SystemProcessRunner().start(executable: "sh", arguments: ["-c", "echo $$ > '\(pidFile)'; exec sleep 600"])
        var pid: pid_t?
        try await waitUntil("the shell's pid", every: .milliseconds(10)) {
            pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }

        await #expect(throws: TimeoutError.self) {
            try await runWithTimeout(0.5) { try await handle.waitAsync() }
        }

        let shell = try #require(pid)
        try await waitUntil("the process to be gone", every: .milliseconds(10)) { kill(shell, 0) != 0 }
    }

    @Test func probeErrorsFailTheHealthCheckAfterThreeInARow() async {
        let host = FakeVMHost(vmName: "slot")
        let job = LongRunningCommand()
        host.onStart("run-job") { _ in job.handle() }
        host.onExec(healthCheckMarker) { _ in throw sshFailure(exitCode: 255) }
        let runner = makeRunner(host: host, provisionerRun: "run-job", healthCheck: fastHealthCheck)

        #expect(await firstFailure(runner) == threeProbeErrors)
        #expect(job.terminated)
        #expect(host.callCount(healthCheckMarker) == 3)
    }

    @Test func probesThatHangAreTimedOutAndCounted() async {
        let host = FakeVMHost(vmName: "slot")
        let job = LongRunningCommand()
        let recorder = Recorder()
        host.onStart("run-job") { _ in job.handle() }
        host.onExec(healthCheckMarker) { _ in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                recorder.recordCancellation()
                throw error
            }
            return succeeded()
        }
        let runner = makeRunner(
            host: host,
            provisionerRun: "run-job",
            healthCheck: fastHealthCheck,
            healthCheckProbeTimeout: 0.1
        )

        #expect(await firstFailure(runner) == threeProbeErrors)
        #expect(job.terminated)
        #expect(host.callCount(healthCheckMarker) == 3)
        #expect(recorder.cancellations == 3)
    }

    @Test func ipFailuresCountAndWaitTheInterval() async throws {
        let host = FakeVMHost(vmName: "slot")
        let job = LongRunningCommand()
        let recorder = Recorder()
        let interval: TimeInterval = 0.2
        host.onStart("run-job") { _ in job.handle() }
        host.onIP(wait: 5) { _ in
            recorder.recordTime()
            throw ProcessRunnerError.failed(exitCode: 1, stdout: "", stderr: "no IP", command: ["tart"])
        }
        let runner = makeRunner(
            host: host,
            provisionerRun: "run-job",
            healthCheck: Config.HealthCheck(command: "true", interval: interval, delay: 0)
        )

        #expect(await firstFailure(runner) == threeProbeErrors)
        #expect(job.terminated)
        #expect(host.callCount(healthCheckMarker) == 0)
        let times = recorder.times
        try #require(times.count == 3)
        #expect(times[1].timeIntervalSince(times[0]) >= interval)
        #expect(times[2].timeIntervalSince(times[1]) >= interval)
    }

    @Test func aSuccessfulProbeResetsTheErrorCount() async throws {
        let host = FakeVMHost(vmName: "slot")
        let job = LongRunningCommand()
        host.onStart("run-job") { _ in job.handle() }
        host.onExec(healthCheckMarker) { call in
            if call == 3 {
                return succeeded("\(healthCheckMarker):0\n")
            }
            throw sshFailure(exitCode: 255)
        }
        let runner = makeRunner(host: host, provisionerRun: "run-job", healthCheck: fastHealthCheck)

        // The VM passed a probe, so its failure parks nothing, and the loop waits out its backoff of a second before
        // the next VM, which the test does not need.
        let task = Task { try await runner.run() }
        try await waitUntil("the VM to end on its health check") { job.terminated }
        task.cancel()
        _ = await task.result
        #expect(host.callCount(healthCheckMarker) == 6)
    }
}
