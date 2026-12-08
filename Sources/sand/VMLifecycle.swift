import Foundation

enum BootOutcome: Sendable {
    case ready(tartRun: ProcessHandle, ip: String, ssh: SSHClient)
    case ipNotReady
    case sshNotReady
    // The VM could not be verified and must not be used: it is torn down and never reached over SSH.
    case untrusted(String)
    // Apple's limit refused the VM while one of sand's builders was suspended and the other macOS VMs left a slot, so
    // the fault is the suspend's and not the VM's.
    case refusedBesideSuspendedBuilder
}

// What a fresh clone boots with: the vm.mounts shares, and a clone of each tool cache it takes, in its order. A tool
// cache builder instead gets the new image it fills, attached without sync=none so its writes reach the host's disk.
struct BootAttachments: Sendable, Equatable {
    var mounts: [Tart.DirectoryMount] = []
    var toolCaches: [ToolCacheDisk.Attached] = []
    var builderDisk: String?
    var suspendable = false
    // The facts key of the image as it was cloned: a pull that lands while the VM boots must not get its system.
    var imageKey: String?

    var hasDisk: Bool {
        !toolCaches.isEmpty || builderDisk != nil
    }
}

private enum TartStart {
    case ready(tartRun: ProcessHandle, ip: String, ssh: SSHClient)
    case endedEarly(ProcessHandle)
    case failed(Error)
    // The VM had an address and its tart run was still going when the boot gave up on it.
    case notReady(BootOutcome)

    var gotFurther: Bool {
        switch self {
        case .ready, .notReady:
            true
        case .endedEarly, .failed:
            false
        }
    }
}

private enum Watched<Value: Sendable>: Sendable {
    case finished(Value)
    case tartRunEnded
    case cancelled
}

enum HealthCheckWait: Sendable {
    case endsCommand
    // A failure ends the command once this returns, which it may put off while the runner holds a job.
    case endsCommandAfter(@Sendable (_ message: String) async -> Void)
    case ignored
}

// What a script entry's command or the runner gets before it runs: a prelude that exports its environment, which the
// log leaves out, and the standard input the prelude reads the secrets from.
struct CommandInput: Sendable {
    let prelude: String
    let standardInput: StandardInput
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
    let guestDetector: GuestOSDetector
    let coordinator: VMShutdownCoordinator
    let control: RunnerControl
    let toolCache: ToolCacheDisk
    let sshRetryDelays: [TimeInterval]
    let sshWaitInterval: TimeInterval
    let healthCheckProbeTimeout: TimeInterval
    let logger: Logger
    let vmLogger: Logger
    var sshFiles: SSHFileStore? = nil
    var runningVMs = RunningVMs.shared
    var limitRefusals = MacOSLimitRefusals.shared
    var addressWait = AddressWait()
    private static let healthCheckExitMarker = "__SAND_HEALTHCHECK_EXIT_CODE__"
    static let hostKeyRejection = "the VM presented a host key other than the one sand pinned"

    private enum SSHWait {
        case ready
        case notReady
        case hostKeyRejected
    }

    // refresh false takes the image as it is on Tart's disk, pulling it only when it is missing: a builder or a facts
    // boot holds a macOS slot meanwhile.
    func prepareSource(refresh: Bool = true) async throws {
        let vm = config.vm
        let source = vm.source.resolvedSource
        if vm.source.type == .oci {
            logger.info("prepare source \(source)")
            do {
                if refresh, let imageRefresh {
                    try await imageRefresh.prepare(tart: tart, source: source, logger: logger)
                } else {
                    try await tart.prepare(source: source)
                }
            } catch let refused as PullRefused {
                throw refused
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
        var cloned = false
        defer {
            if !cloned {
                runnerCache.trees?.release(vm: name)
            }
        }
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
        cloned = true
        let clonedKey = imageKey
        runnerCache.trees?.record(vm: name)
        await coordinator.activate(name: name, started: false)
        do {
            try await applyVMConfigIfNeeded(name: name, vm: vm)
        } catch {
            await coordinator.cleanup(reason: "apply VM config failed")
            throw TartSizeRefusal(error) ?? error
        }
        let disks = toolCache.prepare(vm: name, config: vm, facts: clonedKey.flatMap { runnerCache.facts?.load($0) }, logger: logger)
        if Task.isCancelled {
            await coordinator.cleanup(reason: "cancelled before boot")
            throw CancellationError()
        }
        return BootAttachments(mounts: directoryMounts, toolCaches: disks, imageKey: clonedKey)
    }

    func boot(name: String, attachments: BootAttachments) async throws -> BootOutcome {
        try await boot(name: name, attachments: attachments, startsAgainUnsuspendable: false).outcome
    }

    // Tart runs a Linux VM suspendable only when its config has a machine identifier, so a tool cache builder it refuses
    // boots again without, and what Tart said comes back as the reason the build cannot be suspended.
    func bootBuilder(name: String, attachments: BootAttachments) async throws -> (outcome: BootOutcome, suspendRefusal: String?) {
        try await boot(name: name, attachments: attachments, startsAgainUnsuspendable: true)
    }

    static func suspendRefusal(_ stderr: String) -> String? {
        stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.contains("machine identifier") }
    }

    private func boot(name: String, attachments: BootAttachments, startsAgainUnsuspendable: Bool) async throws -> (outcome: BootOutcome, suspendRefusal: String?) {
        var attachments = attachments
        var started = try await start(name: name, attachments: attachments)
        var suspendRefusal: String?
        // Tart ends at once when it refuses a disk image, and names the clone in what it says when it can. Only a start
        // without the disk that gets further shows the disk was the cause, so only then is the image left off for later
        // boots. When Tart names none of several clones, each is a suspect, and later boots attach one suspect at a time.
        if case let .endedEarly(refused) = started, !attachments.toolCaches.isEmpty {
            var output: String?
            if !Task.isCancelled {
                output = await tartRunOutput(refused, name: name)
            }
            // A stop can land while the output is read, so the check is made again before starting again.
            if let output, !Task.isCancelled {
                let named = attachments.toolCaches.filter { ToolCacheDisk.names(output, path: $0.path) }
                let dropped = named.isEmpty ? attachments.toolCaches : named
                let caches = dropped.count == 1 ? "the tool cache \(dropped[0].name)" : "the tool caches \(dropped.map(\.name).joined(separator: ", "))"
                logger.warning("VM \(name) boots without \(caches): tart run ended before the VM was ready with \(dropped.map(\.path).joined(separator: ", ")) attached (\(output)); starting \(name) again without \(dropped.count == 1 ? "it" : "them")")
                for disk in dropped {
                    try? FileManager.default.removeItem(atPath: disk.path)
                }
                attachments.toolCaches.removeAll { disk in dropped.contains { $0.path == disk.path } }
                started = try await start(name: name, attachments: attachments)
                if started.gotFurther, !Task.isCancelled {
                    if named.isEmpty, dropped.count > 1 {
                        toolCache.refusals.suspect(dropped)
                        logger.warning("tool cache images \(dropped.map(\.image).joined(separator: ", ")): Tart refused to start with them attached and did not say which it refused, so later VMs attach one of them at a time to find it")
                    } else {
                        for disk in dropped where toolCache.refusals.record(disk) {
                            logger.warning("tool cache image \(disk.image): Tart refused it as a disk, so \(disk.platform.title) VMs boot without the tool cache \(disk.name) for an hour, or until the file changes or sand starts again")
                        }
                    }
                }
            } else {
                await logTartRunExit(refused, name: name)
            }
        } else if case let .endedEarly(refused) = started, let disk = attachments.builderDisk, !Task.isCancelled {
            if startsAgainUnsuspendable, attachments.suspendable, let refusal = Self.suspendRefusal(await tartRunStderr(refused)), !Task.isCancelled {
                logger.warning("tool cache build: Tart refused to run the builder \(name) suspendable (\(refusal)); starting it again without, so this build is not suspended for a job")
                attachments.suspendable = false
                suspendRefusal = refusal
                started = try await start(name: name, attachments: attachments)
            } else {
                logger.warning("tool cache build: tart run ended before the builder was ready with \(disk) attached (\(await tartRunOutput(refused, name: name)))")
            }
        }
        return (await outcome(started, name: name, attachments: attachments), suspendRefusal)
    }

    private func outcome(_ started: TartStart, name: String, attachments: BootAttachments) async -> BootOutcome {
        switch started {
        case let .ready(tartRun, ip, ssh):
            await readFacts(name: name, key: attachments.imageKey ?? imageKey, ssh: ssh)
            if !attachments.toolCaches.isEmpty {
                toolCache.refusals.clearSuspects(attachments.toolCaches)
                // Only macOS stops growing its own disk when another disk is attached.
                let grow = attachments.toolCaches[0].platform == .macOS ? await growDisk(name: name, ssh: ssh) : nil
                await linkToolCaches(name: name, disks: attachments.toolCaches, grow: grow, ssh: ssh)
            }
            return .ready(tartRun: tartRun, ip: ip, ssh: ssh)
        case let .notReady(outcome):
            return outcome
        case let .endedEarly(refused):
            if !Task.isCancelled, await refusedBesideSuspendedBuilder(refused, name: name) {
                logger.warning("VM \(name): Apple's limit of running macOS VMs refused it although a suspended tool cache build had left a macOS slot free, which does not count against its runner type")
                return .refusedBesideSuspendedBuilder
            }
            logger.warning("resolve VM IP failed: \(String(describing: Runner.RunnerError.vmExitedBeforeIP))")
            return .ipNotReady
        case let .failed(failure as AddressWaitFailure):
            let status = (try? await tart.status(name: name)).map { " while Tart reported it \(statusLabel($0))" } ?? ""
            logger.warning("VM \(name) has no IP address after \(AddressWait.label(failure.waited))\(status): \(String(describing: failure.cause))")
            return .ipNotReady
        case let .failed(error):
            logger.warning("resolve VM IP failed: \(String(describing: error))")
            return .ipNotReady
        }
    }

    private func start(name: String, attachments: BootAttachments) async throws -> TartStart {
        logRunOptions(name: name, options: runOptions(attachments))
        logger.info("boot VM \(name)")
        await coordinator.starting()
        let tartRun: ProcessHandle
        do {
            tartRun = try startRun(name: name, attachments: attachments, logged: true)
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
        if !attachments.hasDisk {
            watchExit()
        }
        let ip: String
        do {
            ip = try await resolveIP(name: name, whileRunning: tartRun)
        } catch Runner.RunnerError.vmExitedBeforeIP {
            return .endedEarly(tartRun)
        } catch where Task.isCancelled {
            if attachments.hasDisk {
                watchExit()
            }
            await coordinator.cleanup(reason: "cancelled while waiting for the VM's IP address")
            throw CancellationError()
        } catch {
            if attachments.hasDisk {
                watchExit()
            }
            return .failed(error)
        }
        // A clone keeps its image's MAC address, so tart ip can answer at once from a lease an earlier VM left, for a
        // run that has already ended.
        if await tartRun.hasEnded, !Task.isCancelled {
            return .endedEarly(tartRun)
        }
        let reached: TartStart
        do {
            reached = try await reach(name: name, ip: ip, tartRun: tartRun)
        } catch {
            if attachments.hasDisk {
                watchExit()
            }
            throw error
        }
        if attachments.hasDisk, reached.gotFurther {
            watchExit()
        }
        return reached
    }

    // The tart run of a boot, and of a resume, which restores a suspended VM only when it runs with the same options.
    func startRun(name: String, attachments: BootAttachments, logged: Bool = false) throws -> ProcessHandle {
        let runOptions = runOptions(attachments)
        if !logged {
            logRunOptions(name: name, options: runOptions)
        }
        let tartRun = try tart.run(name: name, options: runOptions)
        // Counted apart from the exit log, which a refused start never gets.
        runningVMs.started(name)
        _ = Task { [runningVMs] in
            _ = try? await tartRun.waitAsync(terminateOnCancel: false)
            runningVMs.stopped(name)
        }
        return tartRun
    }

    private func runOptions(_ attachments: BootAttachments) -> Tart.RunOptions {
        let vm = config.vm
        let softnetLists = SoftnetHostBlock.lists(for: vm.run)
        var runOptions = Tart.RunOptions(
            directoryMounts: attachments.mounts,
            noAudio: vm.hardware?.audio == false,
            noGraphics: vm.run.noGraphics,
            noClipboard: vm.run.noClipboard,
            nested: vm.run.nested,
            rootDiskOpts: vm.run.rootDiskOpts,
            softnet: vm.run.softnet,
            softnetAllow: softnetLists.allow,
            softnetBlock: softnetLists.block,
            // Tart itself attaches Linux disks with caching=cached, which keeps ext4 from corruption.
            disks: attachments.toolCaches.map { Tart.Disk(path: $0.path, syncNone: true, cached: $0.platform.guest == .linux) }
                + (attachments.builderDisk.map { [Tart.Disk(path: $0, syncNone: false, cached: guestDetector.guest(for: vm) == .linux)] } ?? [])
        )
        runOptions.suspendable = attachments.suspendable
        return runOptions
    }

    // The host key and login key a resumed VM is reached with, set up again through the guest agent when the process
    // that pinned them has gone: nil where vm.ssh.verify leaves keys unpinned.
    func pin(name: String) async throws -> SSHIdentity? {
        switch try await guestSSHSetup().run(vm: name) {
        case .off, .skipped:
            return nil
        case .verified(let identity):
            return identity
        case .failed(let reason):
            throw ToolCacheBuildFailure(step: "resume", reason: reason)
        }
    }

    // An address never counts once tart run has ended, so each step after it stops when the run ends. sand cancels a
    // boot before it stops the VM, so an end seen while cancelled is a stop and not an early end.
    private func reach(name: String, ip: String, tartRun: ProcessHandle) async throws -> TartStart {
        logger.info("VM IP \(ip)")
        await logVMStatusAfterBoot(name: name)
        if await tartRun.hasEnded, !Task.isCancelled {
            logger.warning("VM \(name): tart run ended right after the VM had an address: \(await tartRunOutput(tartRun, name: name))")
            return .endedEarly(tartRun)
        }
        var ssh = SSHClient(processRunner: tart.processRunner, host: ip, config: config.vm.ssh)
        let setup = guestSSHSetup()
        guard let verified = try await whileTartRuns(tartRun, name: name, cutShort: "stops the guest's SSH setup", { try await setup.run(vm: name) }) else {
            return .endedEarly(tartRun)
        }
        switch verified {
        case .off, .skipped:
            break
        case .verified(let identity):
            ssh.identity = identity
        case .failed(let reason):
            return .notReady(.untrusted(reason))
        }
        let client = ssh
        guard let wait = try await whileTartRuns(tartRun, name: name, cutShort: "stops waiting for SSH", { await waitForSSH(ssh: client, name: name) }) else {
            return .endedEarly(tartRun)
        }
        switch wait {
        case .ready:
            return .ready(tartRun: tartRun, ip: ip, ssh: ssh)
        case .notReady:
            return .notReady(.sshNotReady)
        case .hostKeyRejected:
            return .notReady(.untrusted(Self.hostKeyRejection))
        }
    }

    // The watch can lose the race to a step that returns at once, so the run is looked at again once the step is done.
    private func whileTartRuns<Value: Sendable>(
        _ tartRun: ProcessHandle,
        name: String,
        cutShort: String,
        _ step: @escaping @Sendable () async throws -> Value
    ) async throws -> Value? {
        let finished = try await withThrowingTaskGroup(of: Watched<Value>.self) { group -> Value? in
            group.addTask {
                .finished(try await step())
            }
            group.addTask {
                _ = try? await tartRun.waitAsync(terminateOnCancel: false)
                return Task.isCancelled ? .cancelled : .tartRunEnded
            }
            defer {
                group.cancelAll()
            }
            while let watched = try await group.next() {
                switch watched {
                case let .finished(value):
                    return value
                case .tartRunEnded:
                    return nil
                case .cancelled:
                    continue
                }
            }
            return nil
        }
        if let finished {
            let ended = await tartRun.hasEnded
            if Task.isCancelled || !ended {
                return finished
            }
        }
        logger.warning("VM \(name): tart run ended, so sand \(cutShort): \(await tartRunOutput(tartRun, name: name))")
        return nil
    }

    private func tartRunStderr(_ tartRun: ProcessHandle) async -> String {
        do {
            return try await tartRun.waitAsync(terminateOnCancel: false).stderr
        } catch let ProcessRunnerError.failed(_, _, stderr, _) {
            return stderr
        } catch {
            return ""
        }
    }

    private func tartRunOutput(_ tartRun: ProcessHandle, name: String) async -> String {
        do {
            let result = try await tartRun.waitAsync(terminateOnCancel: false)
            return ProcessRunnerError.failed(exitCode: 0, stdout: "", stderr: result.stderr, command: ["tart"]).localizedDescription
        } catch {
            await noteLimitRefusal(error.localizedDescription, name: name)
            return error.localizedDescription
        }
    }

    // Never fails the boot: a guest that cannot grow keeps its image's disk size. nil when the step said nothing.
    private func growDisk(name: String, ssh: SSHClient) async -> ToolCacheGuest.Grow? {
        let started = ContinuousClock.now
        let grow: ToolCacheGuest.Grow
        do {
            guard let said = ToolCacheGuest.Grow(stdout: try await execWithRetry(command: ToolCacheGuest.growScript, ssh: ssh, stage: "grow disk")?.stdout ?? "") else {
                logger.debug("VM \(name) grow step printed nothing")
                return nil
            }
            grow = said
        } catch {
            logger.debug("VM \(name) grow step did not run: \(String(describing: error))")
            return nil
        }
        switch grow {
        case let .grew(store, from, to):
            logger.info("VM \(name) grew its disk: \(store) from \(Self.gigabytes(from)) to \(Self.gigabytes(to)) (\(String(format: "%.1f", (ContinuousClock.now - started).seconds))s)")
        case .unchanged:
            logger.debug("VM \(name) disk unchanged: nothing is left to grow into")
        case .note(let note):
            logger.warning("VM \(name) keeps its image's disk size: \(note)")
        }
        return grow
    }

    static func gigabytes(_ bytes: Int64?) -> String {
        bytes.map { String(format: "%.1f GB", Double($0) / 1_000_000_000) } ?? "an unknown size"
    }

    // Never fails the boot: without a cache, the setup actions download as they always have.
    private func linkToolCaches(name: String, disks: [ToolCacheDisk.Attached], grow: ToolCacheGuest.Grow?, ssh: SSHClient) async {
        let started = ContinuousClock.now
        let without = "VM \(name) tool cache is not available for this job"
        let stdout: String
        do {
            stdout = try await execWithRetry(command: ToolCacheGuest.command(disks.map(\.cache), guest: disks[0].platform.guest), ssh: ssh, stage: "tool cache")?.stdout ?? ""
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
            recordToolCacheBoot(grow: grow, mounts: [:])
            return
        }
        let report = ToolCacheGuest.Report(stdout: stdout)
        let mounts = Dictionary(disks.compactMap { disk in report.mounts[disk.name].map { (disk.image, (disk, $0)) } }, uniquingKeysWith: { first, _ in first })
        let stored = recordToolCacheBoot(grow: grow, mounts: mounts.mapValues { ImageFacts.ToolCacheMount(result: $0.1, image: $0.0.stamp, hostOSBuild: toolCache.hostOSBuild) })
        guard let linked = report.linkedLine else {
            logger.warning("\(without): the guest step printed no summary; setup actions download as before")
            return
        }
        let source = config.vm.source.resolvedSource
        for unavailable in report.unavailable {
            if unavailable.code == "not-mounted", stored, let disk = disks.first(where: { $0.name == unavailable.name }) {
                let line = report.mounts[disk.name] ?? unavailable.detail
                logger.warning("VM \(name): the tool cache \(disk.name) (\(disk.image)) did not mount in image \(source) (\(line)); this image boots without it until the image, the cache or this Mac's macOS changes")
            } else {
                logger.warning("VM \(name) tool cache \(unavailable.name) is not available for this job: \(ToolCacheGuest.unavailableReason(unavailable, guest: disks[0].platform.guest)); setup actions download as before")
            }
        }
        for cache in report.caches {
            logger.debug("VM \(name) tool cache \(cache.name) volume: mounted=\(cache.fields["mounted"] ?? "unknown") waited=\(cache.fields["waited"] ?? "?")")
            logger.info("VM \(name) tool cache \(cache.name): \(cache.linkedLine)")
            let variables = cache.count("env")
            let commands = cache.count("commands")
            if variables + commands > 0 {
                logger.info("VM \(name) tool cache \(cache.name): exported \(variables) variables and \(commands) commands")
            }
        }
        let seconds = (ContinuousClock.now - started).seconds
        logger.info("VM \(name) tool cache linked: \(linked) (\(String(format: "%.1f", seconds))s)")
        if let tools = report.toolFolder {
            var folders = "VM \(name) tool cache folders: tools \(tools), actions \(report.actionFolder ?? "unknown")"
            if let appended = report.appended {
                folders += "; exports appended to \(appended)"
            }
            logger.info("\(folders)")
        }
        for note in report.notes {
            // Versions an older guest leaves out are expected, so they are said once per image and cache image.
            if let disk = disks.first(where: { note.hasPrefix("tool cache \($0.name) left out for macOS ") }) {
                let first = toolCache.leftOut.first("\(imageKey ?? source) \(disk.image) \(disk.stamp.inode) \(disk.stamp.modifiedSeconds).\(disk.stamp.modifiedNanoseconds)")
                logger.log(first ? .info : .debug, "VM \(name) \(note)")
                continue
            }
            logger.warning("VM \(name) \(note)")
        }
        if report.count("failed") > 0 {
            logger.warning("VM \(name) tool cache: \(report.count("failed")) entries could not be linked; those download as before")
        }
    }

    // What this boot showed about the image: whether its disk can grow, and how each cache volume fared. False when
    // there is nowhere to keep it.
    @discardableResult
    private func recordToolCacheBoot(grow: ToolCacheGuest.Grow?, mounts: [String: ImageFacts.ToolCacheMount]) -> Bool {
        guard let store = runnerCache.facts, let key = imageKey else {
            return false
        }
        guard grow != nil || !mounts.isEmpty else {
            return true
        }
        _ = store.update(key) { facts in
            if let grow {
                facts.grow = grow.fact
            }
            if !mounts.isEmpty {
                facts.toolCacheMount = (facts.toolCacheMount ?? [:]).merging(mounts) { _, new in new }
            }
        }
        return true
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

    // The share is attached when the VM starts, so its platform is guessed from what sand knows before boot, and the way
    // it is attached comes from what earlier boots of the image showed. Every failure here means the copy, never a VM
    // without a runner.
    func prepareRunnerShare(name: String) async throws -> RunnerShare? {
        guard config.provisioner.type == .github, config.vm.runnerCache == .linked else {
            return nil
        }
        guard let guest = guestDetector.guest(for: config.vm) else {
            logger.warning("runner cache: sand cannot tell whether \(name) boots macOS or Linux before it starts; copying the runner in instead. Set vm.guest to use the runner cache.")
            return nil
        }
        let source = config.vm.source.resolvedSource
        var attachment = RunnerShare.Attachment.ownTag
        if let given = givenUpOwnTag() {
            if given.mount == .defaultTag, guest == .macos {
                // On the default tag the runner share would sit on the same device as the VM's writable folders.
                if let writable = config.vm.mounts.first(where: { $0.mode != .ro }) {
                    logger.warning("runner cache: VM \(name) cannot mount the runner cache on its own tag (\(given.message)) and has the writable mount \(writable.hostPath); sand copies the runner in rather than put the runner cache on the same device as a writable folder")
                    return nil
                }
                attachment = .defaultTag
            } else {
                logger.warning("runner cache: VM \(name) cannot use the runner cache (\(given.message)); copying the runner in. sand copies for image \(source) until it changes")
                return nil
            }
        }
        let platform = RunnerRoute.platform(guest)
        do {
            try ensureDirectoryExists(runnerCacheDirectory)
            let tarball = try await resolveVerifiedTarball(platform: platform)
            // Reserved before the unpack, so that another VM's prune cannot take the tree before this VM's clone exists.
            runnerCache.trees?.reserve(vm: name, tree: RunnerCache.treeName(platform: tarball.platform, version: tarball.version, digest: tarball.digest))
            let treePath = try await runnerCache.unpackedTree(directory: runnerCacheDirectory, tarball: tarball)
            try Task.checkCancellation()
            logger.info("runner \(tarball.version) shared read-only with \(name) from \(treePath) (\(attachment.label))")
            return RunnerShare(vm: name, guest: guest, platform: platform, version: tarball.version, treePath: treePath, attachment: attachment)
        } catch where error is CancellationError || Task.isCancelled {
            runnerCache.trees?.release(vm: name)
            throw CancellationError()
        } catch {
            runnerCache.trees?.release(vm: name)
            logger.warning("runner cache: \(error.localizedDescription); copying the runner into \(name) instead")
            return nil
        }
    }

    private var imageKey: String? {
        ImageFactsStore.key(for: config.vm.source, detector: guestDetector)
    }

    private func givenUpOwnTag() -> ImageFacts.RunnerCache? {
        guard let store = runnerCache.facts, let key = imageKey else {
            return nil
        }
        return store.load(key)?.ownTagGivenUp(now: store.now(), sandVersion: store.sandVersion)
    }

    // Never fails the boot: what the guest says only informs later boots of the image.
    private func readFacts(name: String, key: String?, ssh: SSHClient) async {
        guard let store = runnerCache.facts, let key else {
            return
        }
        do {
            let output = try await execWithRetry(command: ImageFacts.stepCommand, ssh: ssh, stage: "system check")?.stdout ?? ""
            let facts = store.update(key) { $0.read(stepOutput: output) }
            store.recordSystem(source: config.vm.source, facts: facts)
            logger.debug("VM \(name) system check: \(facts.macOS.map { "macOS \($0)" } ?? facts.os ?? "unknown"), sudo \(facts.sudo.map { $0 ? "yes" : "no" } ?? "unknown")")
        } catch {
            logger.debug("VM \(name) system check failed: \(String(describing: error))")
        }
    }

    func installRunner(name: String, ssh: SSHClient, share: RunnerShare? = nil) async throws -> RunnerInstall {
        let (platform, system) = try await resolveRunnerSystem(ssh: ssh)
        if config.vm.runnerCache == .off {
            try await downloadInGuest(name: name, platform: platform, ssh: ssh)
            return RunnerInstall(platform: platform, system: system, assembled: true)
        }
        if let share {
            if share.platform != platform {
                logger.warning("runner cache: the share holds the \(share.platform) runner but the guest is \(platform); copying the runner in instead")
            } else if try await assembleFromShare(share, ssh: ssh) {
                return RunnerInstall(platform: platform, system: system, assembled: true)
            }
        }
        try ensureDirectoryExists(runnerCacheDirectory)
        let tarball: VerifiedTarball
        do {
            tarball = try await resolveVerifiedTarball(platform: platform)
        } catch {
            logger.error("failed to obtain a verified Actions runner: \(String(describing: error))")
            throw error
        }
        _ = try await ssh.copy(localPath: tarball.path, remotePath: GitHubProvisioner.tarballRemotePath)
        return RunnerInstall(platform: platform, system: system, assembled: false)
    }

    private var runnerCacheDirectory: String {
        config.vm.runnerCacheFolder
    }

    // The resolver keeps the last release it resolved, so the guest still gets a version and digest while the API is down.
    private func downloadInGuest(name: String, platform: String, ssh: SSHClient) async throws {
        let release: RunnerRelease
        do {
            release = try await runnerVersionResolver.latestRelease()
        } catch {
            logger.error("runnerCache false: cannot resolve the runner release for VM \(name): \(error.localizedDescription)")
            throw error
        }
        let asset = RunnerAsset(platform: platform, version: release.version)
        guard let digest = release.digests[asset.name] else {
            throw RunnerCacheError.missingDigest(asset.name)
        }
        let started = ContinuousClock.now
        do {
            _ = try await execWithRetry(command: RunnerDownload.command(asset: asset, digest: digest), ssh: ssh, stage: "install runner")
        } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) where exitCode != 255 {
            let failure = RunnerDownload.failure(vm: name, version: release.version, digest: digest, exitCode: exitCode, stderr: stderr)
            logger.error("\(failure.line)")
            throw failure
        }
        logger.info("VM \(name) downloaded runner \(release.version) from github.com in \(String(format: "%.1f", (ContinuousClock.now - started).seconds))s")
    }

    private func resolveVerifiedTarball(platform: String) async throws -> VerifiedTarball {
        let directory = runnerCacheDirectory
        do {
            let release = try await runnerVersionResolver.latestRelease()
            let asset = RunnerAsset(platform: platform, version: release.version)
            guard let digest = release.digests[asset.name] else {
                throw RunnerCacheError.missingDigest(asset.name)
            }
            let path = try await runnerCache.verifiedTarball(directory: directory, asset: asset, digest: digest)
            logger.info("runner \(release.version) verified at \(path)")
            return VerifiedTarball(path: path, platform: platform, version: release.version, digest: digest)
        } catch {
            guard let cached = RunnerCache.newestVerifiedTarball(directory: directory, platform: platform) else {
                throw error
            }
            logger.warning("failed to obtain the latest Actions runner; using verified cached \(cached.version): \(String(describing: error))")
            return VerifiedTarball(path: cached.path, platform: platform, version: cached.version, digest: cached.digest)
        }
    }

    // An ssh exit of 255 that outlasts the retries means SSH itself is down, and the copy would fail the same way.
    private func assembleFromShare(_ share: RunnerShare, ssh: SSHClient) async throws -> Bool {
        let started = ContinuousClock.now
        do {
            let result = try await execWithRetry(command: RunnerShare.assembleCommand(guest: share.guest, attachment: share.attachment), ssh: ssh, stage: "runner cache")
            logIfNonEmpty(label: "stdout (runner cache)", text: result?.stdout ?? "")
            logger.info("VM \(share.vm) runner linked from the runner cache (\(share.attachment.label)) in \(String(format: "%.1f", (ContinuousClock.now - started).seconds))s")
            if share.attachment == .ownTag {
                recordOwnTag(share, code: 0, message: "", storable: false)
            } else {
                recordDefaultTag(folderMissing: false, code: 0, message: "")
            }
            return true
        } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) where exitCode != 255 {
            let reason = RunnerShare.reason(exitCode: exitCode, stderr: stderr)
            guard share.attachment == .ownTag else {
                var line = "runner cache: VM \(share.vm) cannot use the runner cache (\(reason)); copying the runner in"
                if recordDefaultTag(folderMissing: exitCode == 3, code: exitCode, message: reason)?.mount == .copy {
                    line += ". sand copies for image \(config.vm.source.resolvedSource) until it changes"
                }
                logger.warning("\(line)")
                return false
            }
            await ownTagFailed(share, code: exitCode, reason: reason, ssh: ssh)
            return false
        }
    }

    // Only a failure the image causes is remembered: mount_virtiofs needing root or missing on macOS, or no
    // passwordless sudo on Linux. A tag the guest does not see is the Mac's fault.
    private func ownTagFailed(_ share: RunnerShare, code: Int32, reason: String, ssh: SSHClient) async {
        let source = config.vm.source.resolvedSource
        let storable: Set<Int32> = share.guest == .macos ? [8, 127] : [5]
        if code == 7 {
            let tags = await guestTags(ssh)
            logger.warning("runner cache: VM \(share.vm) did not see the device \(RunnerShare.tag) (fs_tag not found); this is a fault on the Mac's side, so nothing is remembered about the image. Tags the guest sees: \(tags)")
            recordOwnTag(share, code: code, message: reason, storable: false)
            return
        }
        guard storable.contains(code) else {
            var line = "runner cache: VM \(share.vm) cannot use the runner cache (\(reason)); copying the runner in"
            if code == 6, share.guest == .macos {
                line += ". Tags the guest sees: \(await guestTags(ssh))"
            }
            logger.warning("\(line)")
            recordOwnTag(share, code: code, message: reason, storable: false)
            return
        }
        switch recordOwnTag(share, code: code, message: reason, storable: true)?.mount {
        case .defaultTag:
            logger.warning("runner cache: VM \(share.vm) cannot mount the runner cache on its own tag (\(reason)); image \(source) uses the shared folder on the default tag until it changes")
        case .copy:
            logger.warning("runner cache: VM \(share.vm) cannot use the runner cache (\(reason)); copying the runner in. sand copies for image \(source) until it changes")
        case .ownTag, nil:
            logger.warning("runner cache: VM \(share.vm) cannot use the runner cache (\(reason)); copying the runner in")
        }
    }

    @discardableResult
    private func recordOwnTag(_ share: RunnerShare, code: Int32, message: String, storable: Bool) -> ImageFacts.RunnerCache? {
        guard let store = runnerCache.facts, let key = imageKey else {
            return nil
        }
        let fallback: ImageFacts.RunnerCache.Mount = share.guest == .linux ? .copy : .defaultTag
        return store.recordOwnTag(key, code: code, message: message, storedAs: storable ? fallback : nil)
    }

    @discardableResult
    private func recordDefaultTag(folderMissing: Bool, code: Int32, message: String) -> ImageFacts.RunnerCache? {
        guard let store = runnerCache.facts, let key = imageKey else {
            return nil
        }
        return store.recordDefaultTag(key, folderMissing: folderMissing, code: code, message: message)
    }

    private func guestTags(_ ssh: SSHClient) async -> String {
        let output = (try? await ssh.exec(command: RunnerShare.tagsCommand))?.stdout ?? ""
        let tags = RunnerShare.tags(ioregOutput: output)
        return tags.isEmpty ? "none" : tags.joined(separator: ", ")
    }

    func startHealthCheck(
        name vmName: String,
        state: HealthCheckState,
        identity: SSHIdentity?,
        onFailure: @escaping @Sendable (String) async -> Void = { _ in },
        onPass: @escaping @Sendable () async -> Void = {}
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
                        case .suspended:
                            message = "vm suspended"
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
                    let probe = SSHClient(processRunner: tart.processRunner, host: ip, config: ssh, identity: identity)
                    let probeCommand = wrapHealthCheckCommand(healthCheck.command)
                    let result = try await runWithTimeout(healthCheckProbeTimeout) {
                        try await probe.exec(command: probeCommand)
                    }
                    consecutiveProbeErrors = 0
                    let output = result?.stdout ?? ""
                    let exitCode = parseHealthCheckExitCode(output: output) ?? 1
                    self.logger.debug("healthCheck exit code \(exitCode)")
                    if exitCode == 0 {
                        if !sawSuccess {
                            sawSuccess = true
                            await onPass()
                        }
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
                    if Runner.isHostKeyRejected(error) {
                        logger.error("VM \(vmName): host key verification failed during \(healthCheckDescriptor): \(Self.hostKeyRejection)")
                        let message = "host key verification failed"
                        await state.markFailed(message: message)
                        await onFailure(message)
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
        input: CommandInput? = nil,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerSequenceOutcome {
        for command in commands {
            let outcome = await runCommand(command, ssh: ssh, healthCheckState: healthCheckState, secrets: secrets, lines: lines, input: input, healthCheckWait: healthCheckWait)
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
        input: CommandInput?,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerOutcome {
        let displayCommand = Runner.redact(command, secrets: secrets)
        logScript(displayCommand)
        let commandLabel = commandSummary(displayCommand)
        let labeledCommand = commandLabel.isEmpty ? "provisioner command" : "provisioner command (\(commandLabel))"
        logger.debug("\(labeledCommand) starting")
        let session = isRunnerCommand(command) ? RunnerSession(ssh: ssh) : nil
        let handle: ProcessHandle
        do {
            handle = try ssh.start(command: (input?.prelude ?? "") + command, lines: session?.lines(forwardingTo: lines) ?? lines, standardInput: input?.standardInput)
        } catch {
            return .failed(error)
        }
        if let session {
            await control.startSession(session, handle: handle)
        } else {
            await control.setProvisioningHandle(handle)
        }
        logger.debug("\(labeledCommand) started; awaiting completion or healthCheck failure")
        let outcome = await awaitCommand(handle: handle, holdable: session != nil, healthCheckState: healthCheckState, healthCheckWait: healthCheckWait)
        switch outcome {
        case let .completed(result):
            let stdoutLabel = commandLabel.isEmpty ? "stdout" : "stdout (\(commandLabel))"
            let stderrLabel = commandLabel.isEmpty ? "stderr" : "stderr (\(commandLabel))"
            logIfNonEmpty(label: stdoutLabel, text: Runner.redact(result.stdout, secrets: secrets))
            logIfNonEmpty(label: stderrLabel, text: Runner.redact(result.stderr, secrets: secrets))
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
            return .failed(Self.redacted(error, secrets: secrets))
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

    // A runner's session can be held for a stop, so its wait goes through the control.
    private func awaitCommand(
        handle: ProcessHandle,
        holdable: Bool,
        healthCheckState: HealthCheckState,
        healthCheckWait: HealthCheckWait
    ) async -> ProvisionerOutcome {
        if case .ignored = healthCheckWait {
            do {
                return .completed(try await handle.waitAsync(terminateOnCancel: false))
            } catch {
                return .failed(error)
            }
        }
        return await withTaskGroup(of: ProvisionerOutcome?.self) { [control] group in
            group.addTask {
                do {
                    let result = holdable ? try await control.waitForSession(handle) : try await handle.waitAsync()
                    return .completed(result)
                } catch {
                    return .failed(error)
                }
            }
            group.addTask {
                do {
                    let message = try await healthCheckState.waitForFailure()
                    if case .endsCommandAfter(let wait) = healthCheckWait {
                        await wait(message)
                        guard !Task.isCancelled else {
                            return nil
                        }
                    }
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

    // The error carries the command's output, which every log line and the message at exit print, so a secret the
    // command echoed is taken out where the error is made.
    static func redacted(_ error: Error, secrets: [String]) -> Error {
        guard !secrets.isEmpty, case let .failed(exitCode, stdout, stderr, command)? = error as? ProcessRunnerError else {
            return error
        }
        return ProcessRunnerError.failed(
            exitCode: exitCode,
            stdout: Runner.redact(stdout, secrets: secrets),
            stderr: Runner.redact(stderr, secrets: secrets),
            command: command.map { Runner.redact($0, secrets: secrets) }
        )
    }

    static let drainCommandLimit: TimeInterval = 30

    // A script entry's drain command, which a drain runs again until it exits 0. Only the first failure is a warning,
    // since a command that finds nothing to stop yet is expected to fail.
    func runDrainCommand(_ command: String, ssh: SSHClient, attempt: Int, limit: TimeInterval = drainCommandLimit) async -> Bool {
        if attempt == 1 {
            logger.info("run drain command")
            logScript(command)
        }
        do {
            _ = try await runWithTimeout(limit) { try await ssh.exec(command: command) }
            logger.info("drain command exited 0; waiting for the script to exit")
            return true
        } catch {
            let message = "drain command failed: \(String(describing: error)); it runs again every \(DoctorJobs.describe(WarmDrainHandle.scriptDrainInterval)) until it exits 0"
            if attempt == 1 {
                logger.warning(message)
            } else {
                logger.debug(message)
            }
            return false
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

    private func guestSSHSetup() -> GuestSSHSetup {
        GuestSSHSetup(
            tart: tart,
            ssh: config.vm.ssh,
            image: config.vm.source.resolvedSource,
            files: sshFiles,
            pollInterval: sshWaitInterval,
            logger: logger
        )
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

    // The VM's own system, read in the command that reads its platform, so a runner registers with the version label
    // of the system it runs, whatever its route assumed.
    static let runnerSystemCommand = "\(ImageFacts.versionCommand); uname -s; uname -m"

    private func resolveRunnerSystem(ssh: SSHClient) async throws -> (platform: String, system: String?) {
        let output = try await execWithRetry(command: Self.runnerSystemCommand, ssh: ssh, stage: "runner platform")?.stdout ?? ""
        guard let platform = Runner.runnerPlatform(unameOutput: output) else {
            throw Runner.RunnerError.unsupportedRunnerPlatform(output)
        }
        return (platform, ImageFacts.version(in: output))
    }

    private func waitForSSH(ssh: SSHClient, name vmName: String) async -> SSHWait {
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
                logger.warning("SSH not ready after \(maxRetries) attempts (lastStatus=\(statusLabel), statusError=\(statusErrorLabel), sshError=\(sshErrorLabel))")
                return .notReady
            }
            attempt += 1
            do {
                let status = try await tart.status(name: vmName)
                lastStatus = status
                lastStatusError = nil
                logger.debug("waitForSSH attempt \(attempt): VM status \(statusLabel(status))")
                if status != .running {
                    let reason = statusLabel(status)
                    if status == .missing {
                        logger.warning("VM \(vmName) not running (\(reason)) while waiting for SSH (attempt \(attempt)), so SSH is not ready")
                        return .notReady
                    }
                    stoppedChecks += 1
                    if stoppedChecks >= 5 {
                        logger.warning("VM \(vmName) not running (\(reason)) after \(stoppedChecks) checks while waiting for SSH, so SSH is not ready")
                        return .notReady
                    }
                    logger.info("VM \(vmName) not running (\(reason)) while waiting for SSH (attempt \(attempt)), retrying")
                    do {
                        try await Task.sleep(nanoseconds: Self.nanos(from: sshWaitInterval))
                    } catch {
                        return .notReady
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
                return .ready
            } catch {
                lastSSHError = String(describing: error)
                logger.debug("SSH checkConnection failed (attempt \(attempt)): \(String(describing: error))")
                if Runner.isHostKeyRejected(error) {
                    logger.error("VM \(vmName): host key verification failed: \(Self.hostKeyRejection); not trying again")
                    return .hostKeyRejected
                }
                if !loginRejectionLogged, Runner.isSSHLoginRejected(error) {
                    loginRejectionLogged = true
                    logger.warning("SSH login rejected for \(ssh.config.user)@\(ssh.host), check vm.ssh.user and vm.ssh.password")
                }
                logger.info("SSH not ready, retrying in 1s (attempt \(attempt)/\(maxRetries))")
                do {
                    try await Task.sleep(nanoseconds: Self.nanos(from: sshWaitInterval))
                } catch {
                    return .notReady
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
                do {
                    _ = try await tartRun.waitAsync(terminateOnCancel: false)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {}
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
            await noteLimitRefusal(String(describing: error), name: name)
            logger.warning("tart run for \(name) exited: \(String(describing: error))")
        }
    }

    // With the macOS VMs Tart lists running beside the refused one, which tell a full Mac from a slot a suspend did not free.
    private func noteLimitRefusal(_ text: String, name: String) async {
        guard text.contains(MacOSLimitRefusals.marker) else {
            return
        }
        limitRefusals.note(text, othersRunning: await macOSBeside(name)?.running)
    }

    private func refusedBesideSuspendedBuilder(_ tartRun: ProcessHandle, name: String) async -> Bool {
        do {
            _ = try await tartRun.waitAsync(terminateOnCancel: false)
            return false
        } catch {
            guard String(describing: error).contains(MacOSLimitRefusals.marker), let beside = await macOSBeside(name) else {
                return false
            }
            return beside.builderSuspended && beside.running < MacOSSlots.capacity
        }
    }

    // nil when Tart could not list its VMs.
    private func macOSBeside(_ name: String) async -> (running: Int, builderSuspended: Bool)? {
        guard let listed = try? await tart.list() else {
            return nil
        }
        let macOS = listed.filter { $0.name != name && guestDetector.guest(vmNamed: $0.name) != .linux }
        return (macOS.filter(\.running).count, macOS.contains { $0.suspended && $0.name.hasPrefix(ToolCacheBuildSpec.builderPrefix) })
    }

    // One wait with one limit: in testing, asking the same VM again after `tart ip --wait` gave up never found an
    // address, so a lookup is repeated only when it ends before the limit.
    private func resolveIP(name: String) async throws -> String {
        let viaGuestAgent = config.vm.run.softnet
        let limit = AddressWait.limit(viaGuestAgent: viaGuestAgent)
        let started = addressWait.now()
        let deadline = started + limit
        var quickEnds = 0
        var askedAgain = false
        logger.info("wait up to \(AddressWait.label(limit)) for the VM's IP address\(viaGuestAgent ? " from the guest agent" : "")")
        while true {
            let asked = addressWait.now()
            do {
                let wait = AddressWait.waitSeconds(deadline - asked)
                return try await tart.ip(name: name, wait: wait, viaGuestAgent: viaGuestAgent)
            } catch {
                try Task.checkCancellation()
                let now = addressWait.now()
                quickEnds = !viaGuestAgent && now - asked < AddressWait.quickEnd ? quickEnds + 1 : 0
                guard deadline - now > AddressWait.pause, quickEnds < AddressWait.quickEndsInARow else {
                    throw AddressWaitFailure(waited: now - started, cause: error)
                }
                let line = "tart ip ended after \(AddressWait.label(now - started)) without an address, asking again: \(String(describing: error))"
                if askedAgain {
                    logger.debug(line)
                } else {
                    logger.info(line)
                }
                askedAgain = true
                try await addressWait.sleep(AddressWait.pause)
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
                if Runner.isHostKeyRejected(error) {
                    logger.error("host key verification failed during \(stage): \(Self.hostKeyRejection); not trying again")
                    throw error
                }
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
        let suspendable = options.suspendable ? " suspendable=true" : ""
        logger.info("VM \(name) run options: noGraphics=\(options.noGraphics) noAudio=\(options.noAudio) noClipboard=\(options.noClipboard) nested=\(options.nested) rootDiskOpts=\(options.rootDiskOpts ?? "default")\(suspendable)")
        if options.softnet {
            logger.info("VM \(name) softnet: allow=\(options.softnetAllow.joined(separator: ",")) block=\(options.softnetBlock.joined(separator: ","))")
        }
        if options.directoryMounts.isEmpty {
            logger.info("VM \(name) mounts: none")
            return
        }
        for mount in options.directoryMounts {
            let mode = mount.readOnly ? "ro" : "rw"
            logger.info("VM \(name) mount: \(mount.name ?? "tag \(mount.tag ?? "")") <- \(mount.hostPath) (\(mode))")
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
        case .suspended:
            return "suspended"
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
