import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct RestartBackoffTests {
    @Test func backoffIncreasesForSameReason() async {
        let policy = RestartBackoffPolicy(baseDelay: 1, maxDelay: 8, multiplier: 2)
        let backoff = RestartBackoff(policy: policy)
        let first = await backoff.schedule(reason: .sshNotReady)
        let second = await backoff.schedule(reason: .sshNotReady)
        let third = await backoff.schedule(reason: .sshNotReady)
        let fourth = await backoff.schedule(reason: .sshNotReady)
        let fifth = await backoff.schedule(reason: .sshNotReady)
        #expect(first == 1)
        #expect(second == 2)
        #expect(third == 4)
        #expect(fourth == 8)
        #expect(fifth == 8)
    }

    @Test func backoffResetsOnReasonChange() async {
        let policy = RestartBackoffPolicy(baseDelay: 1, maxDelay: 60, multiplier: 2)
        let backoff = RestartBackoff(policy: policy)
        let first = await backoff.schedule(reason: .sshNotReady)
        let second = await backoff.schedule(reason: .sshNotReady)
        let third = await backoff.schedule(reason: .stageFailed("preRun"))
        #expect(first == 1)
        #expect(second == 2)
        #expect(third == 1)
    }

    @Test func takePendingClearsDelay() async {
        let policy = RestartBackoffPolicy(baseDelay: 1, maxDelay: 60, multiplier: 2)
        let backoff = RestartBackoff(policy: policy)
        _ = await backoff.schedule(reason: .sshNotReady)
        let pending = await backoff.takePending()
        let next = await backoff.takePending()
        #expect(pending.0 == 1)
        #expect(next.0 == 0)
    }

    @Test func provisionerExitDoesNotBackOff() async {
        let policy = RestartBackoffPolicy(baseDelay: 1, maxDelay: 60, multiplier: 2)
        let backoff = RestartBackoff(policy: policy)
        let first = await backoff.schedule(reason: .provisionerExited)
        let second = await backoff.schedule(reason: .provisionerExited)
        let third = await backoff.schedule(reason: .sshNotReady)
        #expect(first == 0)
        #expect(second == 0)
        #expect(third == 1)
    }
}
