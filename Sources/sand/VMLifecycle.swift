import Foundation

enum BootOutcome: Sendable {
    case ready(tartRun: ProcessHandle, ip: String, ssh: SSHClient)
    case ipNotReady
    case sshNotReady
}

// What a fresh clone boots with: the vm.mounts shares, and the tool cache clone when there is one.
struct BootAttachments: Sendable, Equatable {
    var mounts: [Tart.DirectoryMount] = []
    var toolCache: ToolCacheDisk.Attached?
}

private enum TartStart {
    case resolved(tartRun: ProcessHandle, ip: String)
    case endedEarly(ProcessHandle)
    case failed(Error)
}

enum HealthCheckWait: Sendable {
    case endsCommand
    case ignored
}

enum ProvisionerOutcome: Sendable {
    case completed(ProcessResult)
    case failed(Error)
    case healthCheckFailed(String)
}

enum ProvisionerSequenceOutcome: Sendable {
    case completed
    case failed(Error)
    case healthCheckFailed(String)
}

struct VMLifecycle: Sendable {
    let tart: Tart
    let config: Config.RunnerConfig
    let imageRefresh: ImageRefreshCoordinator?
    let runnerVersionResolver: GitHubRunnerVersionResolver
    let runnerCache: RunnerCache
    let coordinator: VMShutdownCoordinator
    let control: RunnerControl
    let toolCache: ToolCacheDisk
    let sshRetryDelays: [TimeInterval]
    let sshWaitInterval: TimeInterval
    let healthCheckProbeTimeout: TimeInterval
    let logger: Logger
    let vmLogger: Logger
    private static let healthCheckExitMarker = "__SAND_HEALTHCHECK_EXIT_CODE__"

    func prepareSource() async throws {
        let vm = config.vm
        let source = vm.source.resolvedSource
        if vm.source.type == .oci {
            logger.info("prepare source \(source)")
            do {
                if let imageRefresh {
                    try await imageRefresh.prepare(tart: tart, source: source, logger: logger)
                } else {
                    try await tart.prepare(source: source)
                }
            } catch {
                logger.error("prepare source \(source) failed: \(String(describing: error))")
                throw error
            }
        } else {
            logger.info("local source \(source); skipping registry pull")
        }
    }

    func cloneFresh(name: String, deleteLeftover: Bool) async throws -> BootAttachments {
        let vm = config.vm
        let source = vm.source.resolvedSource
        do {
            if try await tart.isRunning(name: name) {
                logger.info("VM \(name) already running, stopping before boot")
                try await tart.stop(name: name)
            }
        } catch {
            logger.warning("preflight cleanup failed: \(String(describing: error))")
        }
        // Before cloning, so a bad mount path doesn't leave a cloned VM behind on every retry.
        let directoryMounts = try buildDirectoryMounts(vm: vm)
        if deleteLeftover {
            // Leftover from a crash or a failed clone: tart clone refuses to overwrite it.
            do {
                try await tart.delete(name: name)
                logger.warning("deleted leftover VM \(name)")
            } catch {
                logger.debug("delete leftover VM \(name) skipped: \(String(describing: error))")
            }
        }
        // The preflight stop and leftover delete above swallow cancellation.
        try Task.checkCancellation()
        logger.info("clone VM \(name) from \(source)")
        do {
            if let imageRefresh, vm.source.type == .oci {
                try await imageRefresh.clone(tart: tart, source: source, name: name)
            } else {
                try await tart.clone(source: source, name: name)
            }
        } catch {
            logger.error("clone VM \(name) from \(source) failed: \(String(describing: error))")
            throw error
        }
        await coordinator.activate(name: name, started: false)
        do {
            try await applyVMConfigIfNeeded(name: name, vm: vm)
        } catch {
            await coordinator.cleanup(reason: "apply VM config failed")
            throw TartSizeRefusal(error) ?? error
        }
        let disk = toolCache.prepare(vm: name, config: vm, logger: logger)
        if Task.isCancelled {
            await coordinator.cleanup(reason: "cancelled before boot")
            throw CancellationError()
        }
        return BootAttachments(mounts: directoryMounts, toolCache: disk)
    }

    func boot(name: String, attachments: BootAttachments) async throws -> BootOutcome {
        var attachments = attachments
        var started = try await start(name: name, attachments: attachments)
        // Tart ends at once when it refuses a disk image. Only a start without the disk that gets further shows the
        // disk was the cause, so only then is the image left off for later boots.
        if case let .endedEarly(refused) = started, let disk = attachments.toolCache {
            if Task.isCancelled {
                await logTartRunExit(refused, name: name)
            } else {
                let output = await tartRunOutput(refused)
                logger.warning("VM \(name) boots without the tool cache: tart run ended before the VM had an address with \(disk.path) attached (\(output)); starting \(name) again without it")
                try? FileManager.default.removeItem(atPath: disk.path)
                attachments.toolCache = nil
                started = try await start(name: name, attachments: attachments)
                if case .resolved = started, toolCache.refusals.record(disk) {
                    logger.warning("tool cache image \(disk.image): Tart refused it as a disk, so macOS VMs boot without the tool cache until the file changes or sand starts again")
                }
            }
        }
        let tartRun: ProcessHandle
        let ip: String
        switch started {
        case let .resolved(handle, address):
            tartRun = handle
            ip = address
        case .endedEarly:
            logger.warning("resolve VM IP failed; scheduling restart: \(String(describing: Runner.RunnerError.vmExitedBeforeIP))")
            return .ipNotReady
        case let .failed(error):
            logger.warning("resolve VM IP failed; scheduling restart: \(String(describing: error))")
            return .ipNotReady
        }
        logger.info("VM IP \(ip)")
        await logVMStatusAfterBoot(name: name)
        let ssh = SSHClient(processRunner: tart.processRunner, host: ip, config: config.vm.ssh)
        guard await waitForSSH(ssh: ssh, name: name) else {
            logger.debug("waitForSSH failed; scheduling restart")
            return .sshNotReady
        }
        if attachments.toolCache != nil {
            await linkToolCache(name: name, ssh: ssh)
        }
        return .ready(tartRun: tartRun, ip: ip, ssh: ssh)
    }

    private func start(name: String, attachments: BootAttachments) async throws -> TartStart {
        let vm = config.vm
        let softnetLists = SoftnetHostBlock.lists(for: vm.run)
        let runOptions = Tart.RunOptions(
            directoryMounts: attachments.mounts,
            noAudio: vm.hardware?.audio == false,
            noGraphics: vm.run.noGraphics,
            noClipboard: vm.run.noClipboard,
            nested: vm.run.nested,
            rootDiskOpts: vm.run.rootDiskOpts,
            softnet: vm.run.softnet,
            softnetAllow: softnetLists.allow,
            softnetBlock: softnetLists.block,
            disks: attachments.toolCache.map { [$0.path] } ?? []
        )
        logRunOptions(name: name, options: runOptions)
        logger.info("boot VM \(name)")
        await coordinator.starting()
        let tartRun: ProcessHandle
        do {
            tartRun = try tart.run(name: name, options: runOptions)
        } catch {
            logger.error("tart run failed for \(name): \(String(describing: error))")
            await coordinator.cleanup(reason: "tart run failed")
            throw error
        }
        // With a disk attached, an early end is boot's to report, so Tart's output is logged once.
        let watchExit: () -> Void = {
            _ = Task {
                await logTartRunExit(tartRun, name: name)
            }
        }
        if attachments.toolCache == nil {
            watchExit()
        }
        logger.info("wait for VM IP")
        do {
            let ip = try await resolveIP(name: name, whileRunning: tartRun)
            if attachments.toolCache != nil {
                watchExit()
            }
            return .resolved(tartRun: tartRun, ip: ip)
        } catch Runner.RunnerError.vmExitedBeforeIP {
            return .endedEarly(tartRun)
        } catch {
            if attachments.toolCache != nil {
                watchExit()
            }
            return .failed(error)
        }
    }

    private func tartRunOutput(_ tartRun: ProcessHandle) async -> String {
        do {
            let result = try await tartRun.waitAsync(terminateOnCancel: false)
            return ProcessRunnerError.failed(exitCode: 0, stdout: "", stderr: result.stderr, command: ["tart"]).localizedDescription
        } catch {
            return error.localizedDescription
        }
    }

    // Never fails the boot: without the cache, the setup actions download as they always have.
    private func linkToolCache(name: String, ssh: SSHClient) async {
        let started = ContinuousClock.now
        let without = "VM \(name) tool cache is not available for this job"
        let stdout: String
        do {
            stdout = try await execWithRetry(command: ToolCacheGuest.script, ssh: ssh, stage: "tool cache")?.stdout ?? ""
        } catch {
            // A shutdown or a reload stopped the boot, so no job will miss the cache.
            if error is CancellationError || Task.isCancelled {
                logger.debug("VM \(name) tool cache step stopped: the boot was cancelled")
                return
            }
            let reason = switch error {
            case let ProcessRunnerError.failed(exitCode, _, stderr, _):
                ToolCacheGuest.reason(exitCode: exitCode, stderr: stderr)
            default:
                error.localizedDescription
            }
            logger.warning("\(without): \(reason); setup actions download as before")
            return
        }
        let report = ToolCacheGuest.Report(stdout: stdout)
        guard let linked = report.linkedLine else {
            logger.warning("\(without): the guest step printed no summary; setup actions download as before")
            return
        }
        let seconds = (ContinuousClock.now - started).seconds
        logger.info("VM \(name) tool cache volume: \(report.mounted ?? "unknown")")
        logger.info("VM \(name) tool cache linked: \(linked) (\(String(format: "%.1f", seconds))s)")
        var folders = "VM \(name) tool cache folders: tools \(report.toolFolder ?? "unknown"), actions \(report.actionFolder ?? "unknown")"
        if let appended = report.appended {
            folders += "; exports appended to \(appended)"
        }
        logger.info("\(folders)")
        for note in report.notes {
            logger.warning("VM \(name) tool cache: \(note)")
        }
        if report.count("failed") > 0 {
            logger.warning("VM \(name) tool cache: \(report.count("failed")) entries could not be linked; those download as before")
        }
    }

    func runPreRun(ssh: SSHClient) async throws {
        guard let preRun = config.preRun else {
            return
        }
        logger.info("run preRun")
        logScript(preRun)
        let result = try await execWithRetry(command: preRun, ssh: ssh, stage: "preRun")
        if let result {
            logIfNonEmpty(label: "stdout", text: result.stdout)
            logIfNonEmpty(label: "stderr", text: result.stderr)
        }
        logger.info("preRun finished")
    }

    func runPostRun(ssh: SSHClient) async throws {
        guard let postRun = config.postRun else {
            return
        }
        logger.info("run postRun")
        logScript(postRun)
        let result = try await execWithRetry(command: postRun, ssh: ssh, stage: "postRun")
        if let result {
            logIfNonEmpty(label: "stdout", text: result.stdout)
            logIfNonEmpty(label: "stderr", text: result.stderr)
        }
        logger.info("postRun finished")
    }

    func installRunner(ssh: SSHClient) async throws -> String {
        let platform = try await resolveRunnerPlatform(ssh: ssh)
        let directory = config.vm.cache?.hostPath ?? Config.expandPath(Config.Cache.defaultHostPath)
        try ensureDirectoryExists(directory)
        let tarball: String
        do {
            let release = try await runnerVersionResolver.latestRelease()
            let asset = RunnerAsset(platform: platform, version: release.version)
            guard let digest = release.digests[asset.name] else {
                throw RunnerCacheError.missingDigest(asset.name)
            }
            tarball = try await runnerCache.verifiedTarball(directory: directory, asset: asset, digest: digest)
            logger.info("runner \(release.version) verified at \(tarball)")
        } catch {
            guard let cached = RunnerCache.newestVerifiedTarball(directory: directory, platform: platform) else {
                logger.error("failed to obtain a verified Actions runner: \(String(describing: error))")
                throw error
            }
            logger.warning("failed to obtain the latest Actions runner; using verified cached \(cached.version): \(String(describing: error))")
            tarball = cached.path
        }
        _ = try await ssh.copy(localPath: tarball, remotePath: GitHubProvisioner.tarballRemotePath)
        return platform
    }

    func startHealthCheck(
        name vmName: String,
        state: HealthCheckState,
        onFailure: @escaping @Sendable (String) async -> Void
    ) -> Task<Void, Never> {
        let healthCheck = config.healthCheck ?? .standard
        let ssh = config.vm.ssh
        logger.info("healthCheck starting in \(healthCheck.delay)s")
        return Task {
            if healthCheck.delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: Self.nanos(from: healthCheck.delay))
                } catch {
                    self.logger.debug("healthCheck delay sleep cancelled")
                    return
                }
            }
            guard !Task.isCancelled else {
                self.logger.debug("healthCheck task cancelled before activation")
                return
            }
            logger.info("healthCheck active (interval: \(healthCheck.interval)s)")
            let activationTime = Date()
            var sawSuccess = false
            let startupGrace = max(healthCheck.interval, 10)
            let healthCheckLabel = commandSummary(healthCheck.command)
            let healthCheckDescriptor = healthCheckLabel.isEmpty ? "healthCheck" : "healthCheck (\(healthCheckLabel))"
            logger.info("healthCheck command: \(healthCheck.command)")
            let maxProbeErrors = Runner.healthCheckMaxProbeErrors
            var consecutiveProbeErrors = 0
            while !Task.isCancelled {
                self.logger.debug("healthCheck tick (vm=\(vmName))")
                do {
                    let status = try await tart.status(name: vmName)
                    self.logger.debug("healthCheck VM status: \(statusLabel(status))")
                    if status != .running {
                        let message: String
                        switch status {
                        case .missing:
                            message = "vm missing"
                        case .stopped:
                            message = "vm stopped"
                        case .running:
                            message = "vm running"
                        }
                        logger.warning("VM \(vmName) not running (\(message)), marking healthCheck failed")
                        await state.markFailed(message: message)
                        await onFailure(message)
                        return
                    }
                } catch {
                    logger.warning("Failed to check VM \(vmName) running state: \(String(describing: error))")
                }
                do {
                    let ip = try await resolveHealthCheckIP(name: vmName, interval: healthCheck.interval)
                    self.logger.debug("healthCheck resolved IP: \(ip)")
                    let probe = SSHClient(processRunner: tart.processRunner, host: ip, config: ssh)
                    let probeCommand = wrapHealthCheckCommand(healthCheck.command)
                    let result = try await runWithTimeout(healthCheckProbeTimeout) {
                        try await probe.exec(command: probeCommand)
                    }
                    consecutiveProbeErrors = 0
                    let output = result?.stdout ?? ""
                    let exitCode = parseHealthCheckExitCode(output: output) ?? 1
                    self.logger.debug("healthCheck exit code \(exitCode)")
                    if exitCode == 0 {
                        sawSuccess = true
                        self.logger.debug("healthCheck success")
                    } else {
                        let filteredOutput = stripHealthCheckMarker(output: output)
                        let outputLabel = healthCheckLabel.isEmpty ? "healthCheck output" : "healthCheck output (\(healthCheckLabel))"
                        logIfNonEmpty(label: outputLabel, text: filteredOutput)
                        let message = "exit code \(exitCode)"
                        let inStartupGrace = !sawSuccess && Date().timeIntervalSince(activationTime) < startupGrace
                        if inStartupGrace {
                            logger.warning("\(healthCheckDescriptor) failed with \(message) during startup grace, retrying")
                        } else {
                            logger.warning("\(healthCheckDescriptor) failed with \(message), marking healthCheck failed")
                            await state.markFailed(message: message)
                            await onFailure(message)
                            return
                        }
                    }
                } catch {
                    if Task.isCancelled {
                        return
                    }
                    consecutiveProbeErrors += 1
                    let count = "\(consecutiveProbeErrors)/\(maxProbeErrors)"
                    if consecutiveProbeErrors >= maxProbeErrors {
                        logger.warning("\(healthCheckDescriptor) error (\(count)), marking healthCheck failed: \(String(describing: error))")
                        let message = "probe failed \(maxProbeErrors) times in a row"
                        await state.markFailed(message: message)
                        await onFailure(message)
                        return
                    }
                    logger.warning("\(healthCheckDescriptor) error (\(count), will retry): \(String(describing: error))")
                }
                do {
                    try await Task.sleep(nanoseconds: Self.nanos(from: healthCheck.interval))
                } catch {
                    self.logger.debug("healthCheck interval sleep cancelled")
                    return
                }
            }
            self.logger.debug("healthCheck task cancelled (vm=\(vmName))")
        }
    }

    func runCommands(
        _ commands: [String],
        ssh: SSHClient,
        healthCheckState: HealthCheckState,
        secrets: [String] = [],
        lines: OutputLines? = nil,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerSequenceOutcome {
        for command in commands {
            let outcome = await runCommand(command, ssh: ssh, healthCheckState: healthCheckState, secrets: secrets, lines: lines, healthCheckWait: healthCheckWait)
            switch outcome {
            case .completed:
                continue
            case let .failed(error):
                return .failed(error)
            case let .healthCheckFailed(message):
                return .healthCheckFailed(message)
            }
        }
        return .completed
    }

    private func runCommand(
        _ command: String,
        ssh: SSHClient,
        healthCheckState: HealthCheckState,
        secrets: [String],
        lines: OutputLines?,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerOutcome {
        let displayCommand = Runner.redact(command, secrets: secrets)
        logScript(displayCommand)
        let commandLabel = commandSummary(displayCommand)
        let labeledCommand = commandLabel.isEmpty ? "provisioner command" : "provisioner command (\(commandLabel))"
        logger.debug("\(labeledCommand) starting")
        let handle: ProcessHandle
        do {
            handle = try ssh.start(command: command, lines: lines)
        } catch {
            return .failed(error)
        }
        await control.setProvisioningHandle(handle)
        logger.debug("\(labeledCommand) started; awaiting completion or healthCheck failure")
        let outcome = await awaitCommand(handle: handle, healthCheckState: healthCheckState, healthCheckWait: healthCheckWait)
        switch outcome {
        case let .completed(result):
            let stdoutLabel = commandLabel.isEmpty ? "stdout" : "stdout (\(commandLabel))"
            let stderrLabel = commandLabel.isEmpty ? "stderr" : "stderr (\(commandLabel))"
            logIfNonEmpty(label: stdoutLabel, text: result.stdout)
            logIfNonEmpty(label: stderrLabel, text: result.stderr)
            logger.info("\(labeledCommand) completed with exit code \(result.exitCode)")
            if isRunnerCommand(command) {
                if result.exitCode == 0 {
                    logger.info("github runner exited with code 0")
                } else {
                    logger.warning("github runner exited with code \(result.exitCode)")
                }
            }
            await control.clearProvisioningHandle(handle)
            return .completed(result)
        case let .failed(error):
            await control.clearProvisioningHandle(handle)
            return .failed(error)
        case let .healthCheckFailed(message):
            logger.warning("healthCheck failed; terminating provisioner command wait: \(message)")
            await control.terminateProvisioning()
            Task.detached {
                _ = try? await handle.waitAsync()
            }
            await control.clearProvisioningHandle(handle)
            return .healthCheckFailed(message)
        }
    }

    private func awaitCommand(
        handle: ProcessHandle,
        healthCheckState: HealthCheckState,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerOutcome {
        if healthCheckWait == .ignored {
            do {
                return .completed(try await handle.waitAsync(terminateOnCancel: false))
            } catch {
                return .failed(error)
            }
        }
        return await withTaskGroup(of: ProvisionerOutcome?.self) { group in
            group.addTask {
                do {
                    let result = try await handle.waitAsync()
                    return .completed(result)
                } catch {
                    return .failed(error)
                }
            }
            group.addTask {
                do {
                    let message = try await healthCheckState.waitForFailure()
                    return .healthCheckFailed(message)
                } catch is CancellationError {
                    return nil
                } catch {
                    return .failed(error)
                }
            }
            while let outcome = await group.next() {
                if let outcome {
                    logger.debug("provisioner outcome received: \(provisionerOutcomeLabel(outcome))")
                    group.cancelAll()
                    return outcome
                }
            }
            return .failed(ProcessRunnerError.invalidCommand)
        }
    }

    func logIfNonEmpty(label: String, text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        for line in "[\(label)] \(text)".split(whereSeparator: \.isNewline) {
            vmLogger.log(.info, "\(line)")
        }
    }

    static func nanos(from seconds: TimeInterval) -> UInt64 {
        if seconds <= 0 {
            return 0
        }
        let nanos = seconds * 1_000_000_000
        if nanos >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(nanos)
    }

    private func applyVMConfigIfNeeded(name: String, vm: Config.VM) async throws {
        let hardware = vm.hardware
        let display: Tart.Display? = hardware?.display.map {
            Tart.Display(width: $0.width, height: $0.height, unit: $0.unit?.rawValue)
        }
        let displayRefit = hardware?.display?.refit
        let memoryMb = hardware?.ramGb.map { $0 * 1024 }
        let cpuCores = hardware?.cpuCores
        let diskSizeGb = vm.diskSizeGb
        guard cpuCores != nil || memoryMb != nil || display != nil || displayRefit != nil || diskSizeGb != nil else {
            return
        }
        try await tart.set(
            name: name,
            cpuCores: cpuCores,
            memoryMb: memoryMb,
            display: display,
            displayRefit: displayRefit,
            diskSizeGb: diskSizeGb
        )
    }

    private func resolveRunnerPlatform(ssh: SSHClient) async throws -> String {
        let output = try await execWithRetry(command: "uname -s; uname -m", ssh: ssh, stage: "runner platform")?.stdout ?? ""
        guard let platform = Runner.runnerPlatform(unameOutput: output) else {
            throw Runner.RunnerError.unsupportedRunnerPlatform(output)
        }
        return platform
    }

    private func waitForSSH(ssh: SSHClient, name vmName: String) async -> Bool {
        var attempt = 0
        var stoppedChecks = 0
        let maxRetries = ssh.config.resolvedConnectMaxRetries
        var lastStatus: Tart.VMStatus?
        var lastStatusError: String?
        var lastSSHError: String?
        var loginRejectionLogged = false
        logger.debug("waitForSSH start (vm=\(vmName), maxRetries=\(maxRetries))")
        while true {
            if attempt >= maxRetries {
                let statusLabel = lastStatus.map(statusLabel) ?? "unknown"
                let statusErrorLabel = lastStatusError ?? "none"
                let sshErrorLabel = lastSSHError ?? "none"
                logger.warning("SSH not ready after \(maxRetries) attempts (lastStatus=\(statusLabel), statusError=\(statusErrorLabel), sshError=\(sshErrorLabel)), restarting VM")
                return false
            }
            attempt += 1
            do {
                let status = try await tart.status(name: vmName)
                lastStatus = status
                lastStatusError = nil
                logger.debug("waitForSSH attempt \(attempt): VM status \(statusLabel(status))")
                if status != .running {
                    let reason = status == .missing ? "missing" : "stopped"
                    if status == .missing {
                        logger.warning("VM \(vmName) not running (\(reason)) while waiting for SSH (attempt \(attempt)), restarting VM")
                        return false
                    }
                    stoppedChecks += 1
                    if stoppedChecks >= 5 {
                        logger.warning("VM \(vmName) not running (\(reason)) after \(stoppedChecks) checks, restarting VM")
                        return false
                    }
                    logger.info("VM \(vmName) not running (\(reason)) while waiting for SSH (attempt \(attempt)), retrying")
                    do {
                        try await Task.sleep(nanoseconds: Self.nanos(from: sshWaitInterval))
                    } catch {
                        return false
                    }
                    continue
                }
            } catch {
                lastStatusError = String(describing: error)
                logger.warning("Failed to check VM \(vmName) running state: \(String(describing: error))")
            }
            do {
                try await ssh.checkConnection()
                stoppedChecks = 0
                lastSSHError = nil
                logger.info("SSH ready after \(attempt) attempt(s)")
                return true
            } catch {
                lastSSHError = String(describing: error)
                logger.debug("SSH checkConnection failed (attempt \(attempt)): \(String(describing: error))")
                if !loginRejectionLogged, Runner.isSSHLoginRejected(error) {
                    loginRejectionLogged = true
                    logger.warning("SSH login rejected for \(ssh.config.user)@\(ssh.host), check vm.ssh.user and vm.ssh.password")
                }
                logger.info("SSH not ready, retrying in 1s (attempt \(attempt)/\(maxRetries))")
                do {
                    try await Task.sleep(nanoseconds: Self.nanos(from: sshWaitInterval))
                } catch {
                    return false
                }
            }
        }
    }

    private func resolveIP(name: String, whileRunning tartRun: ProcessHandle) async throws -> String {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try await resolveIP(name: name)
            }
            group.addTask {
                _ = try? await tartRun.waitAsync(terminateOnCancel: false)
                return nil
            }
            defer {
                group.cancelAll()
            }
            guard let ip = try await group.next() ?? nil else {
                throw Runner.RunnerError.vmExitedBeforeIP
            }
            return ip
        }
    }

    private func logTartRunExit(_ tartRun: ProcessHandle, name: String) async {
        do {
            let result = try await tartRun.waitAsync(terminateOnCancel: false)
            logIfNonEmpty(label: "tart run stderr", text: result.stderr)
            logger.info("tart run for \(name) exited with code 0")
        } catch {
            logger.warning("tart run for \(name) exited: \(String(describing: error))")
        }
    }

    private func resolveIP(name: String) async throws -> String {
        var attempt = 0
        while true {
            attempt += 1
            do {
                logger.info("resolve VM IP (attempt \(attempt))")
                return try await tart.ip(name: name, wait: 180, viaGuestAgent: config.vm.run.softnet)
            } catch {
                try Task.checkCancellation()
                logger.warning("resolve VM IP failed (attempt \(attempt)): \(String(describing: error))")
                do {
                    let status = try await tart.status(name: name)
                    logger.warning("VM \(name) status while resolving IP: \(statusLabel(status))")
                } catch {
                    logger.warning("Failed to check VM \(name) status while resolving IP: \(String(describing: error))")
                }
                if attempt >= 3 {
                    logger.error("resolve VM IP failed after \(attempt) attempts; giving up")
                    throw error
                }
                try await Task.sleep(nanoseconds: Self.nanos(from: 5))
            }
        }
    }

    private func resolveHealthCheckIP(name: String, interval: TimeInterval) async throws -> String {
        let waitSeconds = max(5, Int(min(interval, 10)))
        return try await tart.ip(name: name, wait: waitSeconds, viaGuestAgent: config.vm.run.softnet)
    }

    private func wrapHealthCheckCommand(_ command: String) -> String {
        let marker = Self.healthCheckExitMarker
        return "set +e; (\(command)); code=$?; echo \(marker):$code; exit 0"
    }

    private func parseHealthCheckExitCode(output: String) -> Int? {
        let marker = Self.healthCheckExitMarker + ":"
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            if line.hasPrefix(marker) {
                let value = line.dropFirst(marker.count)
                return Int(value)
            }
        }
        return nil
    }

    private func stripHealthCheckMarker(output: String) -> String {
        let marker = Self.healthCheckExitMarker + ":"
        let lines = output.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix(marker) }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func execWithRetry(command: String, ssh: SSHClient, stage: String) async throws -> ProcessResult? {
        var attempt = 0
        while true {
            do {
                return try await ssh.exec(command: command)
            } catch {
                if await retrySSHIfNeeded(error: error, stage: stage, attempt: &attempt) {
                    continue
                }
                throw error
            }
        }
    }

    private func retrySSHIfNeeded(error: Error, stage: String, attempt: inout Int) async -> Bool {
        guard Runner.shouldRetrySSH(error), attempt < sshRetryDelays.count else {
            return false
        }
        let delay = sshRetryDelays[attempt]
        attempt += 1
        let attemptLabel = "\(attempt)/\(sshRetryDelays.count)"
        if delay > 0 {
            logger.warning("SSH failed during \(stage), retrying in \(delay)s (attempt \(attemptLabel))")
        } else {
            logger.warning("SSH failed during \(stage), retrying (attempt \(attemptLabel))")
        }
        do {
            try await Task.sleep(nanoseconds: Self.nanos(from: delay))
        } catch {
            return false
        }
        return true
    }

    private func commandSummary(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let compact = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else {
            return ""
        }
        if compact.count > 80 {
            return String(compact.prefix(77)) + "..."
        }
        return compact
    }

    private func isRunnerCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return false
        }
        let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard !firstToken.isEmpty else {
            return false
        }
        return firstToken.hasSuffix("actions-runner/run.sh")
    }

    private func logRunOptions(name: String, options: Tart.RunOptions) {
        logger.info("VM \(name) run options: noGraphics=\(options.noGraphics) noAudio=\(options.noAudio) noClipboard=\(options.noClipboard) nested=\(options.nested) rootDiskOpts=\(options.rootDiskOpts ?? "default")")
        if options.softnet {
            logger.info("VM \(name) softnet: allow=\(options.softnetAllow.joined(separator: ",")) block=\(options.softnetBlock.joined(separator: ","))")
        }
        if options.directoryMounts.isEmpty {
            logger.info("VM \(name) mounts: none")
            return
        }
        for mount in options.directoryMounts {
            let mode = mount.readOnly ? "ro" : "rw"
            logger.info("VM \(name) mount: \(mount.name) <- \(mount.hostPath) (\(mode))")
        }
    }

    private func logVMStatusAfterBoot(name: String) async {
        do {
            let status = try await tart.status(name: name)
            logger.info("VM \(name) status after tart run: \(statusLabel(status))")
        } catch {
            logger.warning("Failed to read VM \(name) status after tart run: \(String(describing: error))")
        }
    }

    private func statusLabel(_ status: Tart.VMStatus) -> String {
        switch status {
        case .missing:
            return "missing"
        case .stopped:
            return "stopped"
        case .running:
            return "running"
        }
    }

    private func logScript(_ script: String) {
        vmLogger.log(.info, "[executing]\n\(script)")
    }

    private func provisionerOutcomeLabel(_ outcome: ProvisionerOutcome) -> String {
        switch outcome {
        case .completed:
            return "completed"
        case .failed:
            return "failed"
        case .healthCheckFailed:
            return "healthCheckFailed"
        }
    }

    private func buildDirectoryMounts(vm: Config.VM) throws -> [Tart.DirectoryMount] {
        var mounts: [Tart.DirectoryMount] = []
        for mount in vm.mounts {
            let hostPath = mount.hostPath
            try ensureDirectoryExists(hostPath)
            let name = Config.resolveMountName(hostPath: hostPath, name: mount.name)
            mounts.append(Tart.DirectoryMount(hostPath: hostPath, name: name, readOnly: mount.mode == .ro))
        }
        return mounts
    }

    private func ensureDirectoryExists(_ path: String) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Runner.RunnerError.invalidMountHostPath(path)
        }
        var isDirectory: ObjCBool = false
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: trimmed, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw Runner.RunnerError.invalidMountHostPath(trimmed)
            }
            return
        }
        do {
            try fileManager.createDirectory(atPath: trimmed, withIntermediateDirectories: true)
        } catch {
            throw Runner.RunnerError.cannotCreateDirectory(path: trimmed, reason: fileErrorReason(error))
        }
    }
}

actor HealthCheckState {
    private var failureMessageStorage: String?
    private var waiters: [UUID: CheckedContinuation<String, Error>] = [:]

    func markFailed(message: String) {
        if failureMessageStorage == nil {
            failureMessageStorage = message
            let pending = waiters
            waiters = [:]
            for continuation in pending.values {
                continuation.resume(returning: message)
            }
        }
    }

    func failureMessage() -> String? {
        failureMessageStorage
    }

    func waitForFailure() async throws -> String {
        if let failureMessageStorage {
            return failureMessageStorage
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                if let failureMessageStorage {
                    continuation.resume(returning: failureMessageStorage)
                    return
                }
                waiters[waiterID] = continuation
                if Task.isCancelled {
                    if let continuation = waiters.removeValue(forKey: waiterID) {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            }
        }, onCancel: {
            Task { await cancelWaiter(id: waiterID) }
        })
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }
}
