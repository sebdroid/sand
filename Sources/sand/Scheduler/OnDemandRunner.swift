import Foundation

enum RegistrationNext: Sendable, Equatable {
    case run(JITRunner)
    case retry
    case end
}

// What one on-demand runner reports, in order. The answers decide whether it goes on.
protocol OnDemandRunnerEvents: Sendable {
    func rechecked(_ answer: JobRecheck) async -> Bool
    func booting() async
    func failed(stage: String, error: String) async
    // A failure outside the VM, such as github.com out of the guest's reach, or a boot Apple's limit refused beside a
    // suspended builder of sand's own, which never counts toward a park.
    func failedOutsideTheVM(stage: String, error: String) async
    func refused(_ refusal: TartSizeRefusal) async
    func pullRefused(_ refusal: PullRefused) async
    func healthCheckFailed(_ message: String) async
    func registering(name: String) async -> Bool
    func registering(name: String, labels: [String]) async -> Bool
    func registered(_ answer: RegistrationAnswer) async -> RegistrationNext
    func marker(_ marker: RunnerMarker) async
    func sessionEnded(exitCode: Int32?) async
}

extension OnDemandRunnerEvents {
    func registering(name: String, labels: [String]) async -> Bool {
        await registering(name: name)
    }

    func failedOutsideTheVM(stage: String, error: String) async {
        await failed(stage: stage, error: error)
    }
}

struct OnDemandRegistration: Sendable {
    let apiURL: String
    let app: GitHubApp
    let scope: RunnerScope
    let runnerGroup: String?
    let nameBase: String
    let labels: RunnerLabels
}

enum OnDemandRunnerError: LocalizedError, CustomStringConvertible {
    case ipNotReady
    case sshNotReady
    case untrusted(String)
    case refusedBesideSuspendedBuilder

    var description: String {
        switch self {
        case .ipNotReady:
            return "the VM got no IP address"
        case .sshNotReady:
            return "SSH to the VM did not become ready"
        case .untrusted(let reason):
            return "the VM could not be verified: \(reason)"
        case .refusedBesideSuspendedBuilder:
            return "Apple's limit of running macOS VMs refused the VM although a suspended tool cache build had left a macOS slot free"
        }
    }

    var errorDescription: String? {
        description
    }
}

// One on-demand VM from the recheck of its job to the end of run.sh. It reports each step and decides nothing.
// The runner registers once it is in the guest, so the registration exists for the shortest time.
struct OnDemandRunner: Sendable {
    let vm: String
    let job: QueuedJob
    let demand: JobDemandSource
    let lifecycle: VMLifecycle
    let provisioner: GitHubProvisioner
    let registrations: RunnerRegistrations
    let registration: OnDemandRegistration
    let events: OnDemandRunnerEvents

    func run() async {
        guard await events.rechecked(await demand.recheck(job)) else {
            return
        }
        var stage = "prepare"
        var healthCheck: Task<Void, Never>?
        do {
            try await lifecycle.prepareSource()
            let share = try await lifecycle.prepareRunnerShare(name: vm)
            stage = "clone"
            var attachments = try await lifecycle.cloneFresh(name: vm, deleteLeftover: false)
            attachments.mounts += share.map { [$0.mount] } ?? []
            await events.booting()
            stage = "boot"
            let ssh: SSHClient
            switch try await lifecycle.boot(name: vm, attachments: attachments) {
            case let .ready(_, _, readySSH):
                ssh = readySSH
            case .ipNotReady:
                throw OnDemandRunnerError.ipNotReady
            case .sshNotReady:
                throw OnDemandRunnerError.sshNotReady
            case .untrusted(let reason):
                throw OnDemandRunnerError.untrusted(reason)
            case .refusedBesideSuspendedBuilder:
                await lifecycle.limitRefusals.refusedBesideSuspendedBuilder()
                throw OnDemandRunnerError.refusedBesideSuspendedBuilder
            }
            stage = "preRun"
            try await lifecycle.runPreRun(ssh: ssh)
            let healthCheckState = HealthCheckState()
            healthCheck = lifecycle.startHealthCheck(name: vm, state: healthCheckState, identity: ssh.identity) { [events] message in
                await events.healthCheckFailed(message)
            }
            stage = "install runner"
            let install = try await lifecycle.installRunner(name: vm, ssh: ssh, share: share)
            if !install.assembled {
                stage = "extract"
                if case let .failed(error) = await lifecycle.runCommands(provisioner.extractCommands, ssh: ssh, healthCheckState: healthCheckState, healthCheckWait: .ignored) {
                    throw error
                }
            }
            guard let runner = await register(install) else {
                healthCheck?.cancel()
                return
            }
            let exitCode = await listen(runner, ssh: ssh, healthCheckState: healthCheckState)
            healthCheck?.cancel()
            await events.sessionEnded(exitCode: exitCode)
        } catch let refusal as TartSizeRefusal {
            await events.refused(refusal)
        } catch let refusal as PullRefused {
            await events.pullRefused(refusal)
        } catch let download as RunnerDownloadError where download.isOutage {
            healthCheck?.cancel()
            await events.failedOutsideTheVM(stage: stage, error: download.localizedDescription)
        } catch OnDemandRunnerError.refusedBesideSuspendedBuilder {
            await events.failedOutsideTheVM(stage: stage, error: OnDemandRunnerError.refusedBesideSuspendedBuilder.localizedDescription)
        } catch {
            healthCheck?.cancel()
            await events.failed(stage: stage, error: error.localizedDescription)
        }
    }

    private func register(_ install: RunnerInstall) async -> JITRunner? {
        let labels = registration.labels.resolved(RunnerFacts(platform: install.platform, system: install.system))
        while true {
            let name = GitHubProvisioner.uniqueRunnerName(base: registration.nameBase)
            guard await events.registering(name: name, labels: labels) else {
                return nil
            }
            let answer = await registrations.register(
                apiURL: registration.apiURL,
                app: registration.app,
                scope: registration.scope,
                name: name,
                labels: labels,
                runnerGroup: registration.runnerGroup
            )
            switch await events.registered(answer) {
            case .run(let runner):
                return runner
            case .retry:
                continue
            case .end:
                return nil
            }
        }
    }

    // Only the two markers leave the guest's output. A health check failure neither ends the wait nor kills run.sh,
    // because the registration must be deleted first.
    private func listen(_ runner: JITRunner, ssh: SSHClient, healthCheckState: HealthCheckState) async -> Int32? {
        let stream = RunnerMarkerStream()
        let forwarding = Task { [events] in
            for await marker in stream.markers {
                await events.marker(marker)
            }
        }
        let outcome = await lifecycle.runCommands(
            [GitHubProvisioner.runCommand],
            ssh: ssh,
            healthCheckState: healthCheckState,
            secrets: [runner.encodedConfig],
            lines: stream.lines,
            input: GitHubProvisioner.jitConfigInput(runner.encodedConfig),
            healthCheckWait: .ignored
        )
        stream.finish()
        await forwarding.value
        switch outcome {
        case .completed:
            return 0
        case .failed(ProcessRunnerError.failed(let exitCode, _, _, _)):
            return exitCode
        case .failed, .healthCheckFailed:
            return nil
        }
    }
}
