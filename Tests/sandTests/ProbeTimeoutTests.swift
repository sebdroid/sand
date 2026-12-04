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
private let threeProbeErrors = RestartReason.healthCheckFailed("probe failed 3 times in a row")
private let fastHealthCheck = Config.HealthCheck(command: "true", interval: 0.05, delay: 0)

@Suite(.timeLimit(.minutes(1)))
struct ProbeTimeoutTests {
    @Test func runWithTimeoutReturnsTheValue() async throws {
        let value = try await runWithTimeout(5) { 42 }
        #expect(value == 42)
    }

    @Test func runWithTimeoutCancelsSlowWork() async throws {
        let recorder = Recorder()
        let started = Date()

        let error = await #expect(throws: TimeoutError.self) {
            try await runWithTimeout(0.1) {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    recorder.recordCancellation()
                    throw error
                }
            }
        }

        #expect(error?.seconds == 0.1)
        #expect(recorder.cancellations == 1)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func runWithTimeoutTerminatesTheProcess() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: pidFile) }

        await #expect(throws: TimeoutError.self) {
            try await runWithTimeout(0.5) {
                try await SystemProcessRunner().run(
                    executable: "sh",
                    arguments: ["-c", "echo $$ > '\(pidFile)'; exec sleep 30"],
                    wait: true
                )
            }
        }

        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
        let pid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        var alive = true
        for _ in 0..<100 where alive {
            alive = kill(pid, 0) == 0
            if alive {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(!alive)
    }

    @Test func probeErrorsFailTheHealthCheckAfterThreeInARow() async {
        let host = FakeVMHost(vmName: "slot")
        let job = LongRunningCommand()
        host.onStart("run-job") { _ in job.handle() }
        host.onExec(healthCheckMarker) { _ in throw sshFailure(exitCode: 255) }
        let runner = makeRunner(host: host, provisionerRun: "run-job", healthCheck: fastHealthCheck)

        #expect(await earlyEndReason(runner) == threeProbeErrors)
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

        #expect(await earlyEndReason(runner) == threeProbeErrors)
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

        #expect(await earlyEndReason(runner) == threeProbeErrors)
        #expect(job.terminated)
        #expect(host.callCount(healthCheckMarker) == 0)
        let times = recorder.times
        try #require(times.count == 3)
        #expect(times[1].timeIntervalSince(times[0]) >= interval)
        #expect(times[2].timeIntervalSince(times[1]) >= interval)
    }

    @Test func aSuccessfulProbeResetsTheErrorCount() async {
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

        #expect(await earlyEndReason(runner) == threeProbeErrors)
        #expect(job.terminated)
        #expect(host.callCount(healthCheckMarker) == 6)
    }
}
