import Darwin
import Foundation

// One image sand builds, with every VM that clones it agreeing on what goes on it.
struct ToolCacheBuildTarget: Sendable {
    let spec: ToolCacheBuildSpec
    // The GitHub hosts of the runners that use the image, in config order, for actions.add.
    var actionHosts: [ToolCacheActionHost] = []
    // The images of every served macOS VM that takes the cache, in config order: their macOS versions decide what the
    // image holds, and the builder boots from one of them.
    var sources: [Config.VMSource] = []
    // Of those, the images only warm runners serve, whose first boot finds out their facts without a facts boot.
    var warmSources: Set<String> = []
    // The images that take the cache only as the implicit github, which goes only to an image that can grow its disk.
    var implicitSources: Set<String> = []

    var image: String {
        spec.image
    }

    var files: ToolCacheFiles {
        ToolCacheFiles(image: spec.image)
    }

    var builderVM: String {
        ToolCacheBuildSpec.builderVM(image: spec.image)
    }

    struct Served: Sendable {
        let source: Config.VMSource
        let major: Int?
        let sudo: Bool?
    }

    // An image whose facts keep the implicit github off it never takes the cache, so it neither widens what the image
    // holds nor builds it.
    func majors(facts: ImageFactsStore?, detector: GuestOSDetector) -> [Served] {
        sources.compactMap { source in
            let known = facts.flatMap { store in ImageFactsStore.key(for: source, detector: detector).flatMap { store.load($0) } }
            if implicitSources.contains(source.resolvedSource), known?.implicitGithubRefusal != nil {
                return nil
            }
            return Served(source: source, major: known?.macOS.flatMap { MachOMinimum.parts($0).first }, sudo: known?.sudo)
        }
    }

    // The majors of the images whose facts are known. While one image's facts are not known, as after a refresh of
    // it, the majors the last build recorded still count, so a version is never dropped for want of facts.
    func servedMajors(facts: ImageFactsStore?, detector: GuestOSDetector, recorded: [Int]) -> [Int] {
        let all = majors(facts: facts, detector: detector)
        let known = all.compactMap(\.major)
        return Array(Set(known + (known.count < all.count ? recorded : []))).sorted()
    }
}

struct ToolCacheBuildFailure: Error, Equatable, LocalizedError {
    let step: String
    let reason: String
    var hint: String? = nil
    var retryAfter: Date? = nil

    var errorDescription: String? {
        "\(step): \(reason)"
    }
}

struct ToolCacheLimits: Sendable {
    var diskutil: TimeInterval = ToolCacheImageMaker.timeout
    var tool: TimeInterval = 900
    var guestStep: TimeInterval = 900
    var script: TimeInterval = 1_800
    var shutdown: TimeInterval = 180
    var monitorInterval: TimeInterval = 15
    // Below this the builder is stopped: a full host disk shows in the guest only as write errors.
    var minimumFree: Int64 = 2_000_000_000
    var margin: Int64 = 10_000_000_000
    // An added action whose size nothing announces is counted as this much until it is downloaded.
    var unknownSize: Int64 = 150_000_000
    // Everything from the empty image to the rename, so a build that hangs never keeps a slot.
    var whole: TimeInterval = 5_400
}

struct ToolCacheBuildEnvironment: Sendable {
    let processRunner: ProcessRunning
    let guestDetector: GuestOSDetector
    var imageRefresh: ImageRefreshCoordinator? = nil
    var http: ToolCacheHTTP = SystemToolCacheHTTP()
    var attachment: ToolCacheAttachment = .system
    var clone: ToolCacheDisk.Clone = ToolCacheDisk.systemClone
    var capacity: @Sendable (URL) -> Int64? = ToolCacheBuildEnvironment.freeBytes
    var listArchive: @Sendable (String) async throws -> [String] = ToolCacheBuildEnvironment.tarList
    var limits = ToolCacheLimits()
    var sshFiles: SSHFileStore? = nil
    // host.disk: the builder's image pull goes through its pull gate, and its free-space check keeps the reserve free.
    var pullGate: HostDisk? = nil
    var diskReserve: Int64 = 0
    var sshRetryDelays: [TimeInterval] = Runner.defaultSSHRetryDelays
    var sshWaitInterval: TimeInterval = Runner.defaultSSHWaitInterval
    var configPath: String? = nil
    var now: @Sendable () -> Date = { Date() }
    // What sand knows of each served image, of which a build needs the macOS versions.
    var facts: ImageFactsStore? = nil
    var readMinimum: @Sendable (_ path: String, _ tool: ToolCacheBuildSpec.Tool) throws -> String = ToolCacheBuildEnvironment.machOMinimum
    let logger: Logger

    static func machOMinimum(_ path: String, _ tool: ToolCacheBuildSpec.Tool) throws -> String {
        guard let binary = MachOMinimum.binary(of: tool) else {
            throw MachOMinimum.Failure(reason: "\(tool.title) has no main binary to read")
        }
        return try MachOMinimum.read(archive: URL(fileURLWithPath: path), binary: binary)
    }

    static func freeBytes(_ url: URL) -> Int64? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
        }
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    static func tarList(_ path: String) async throws -> [String] {
        let result = try await SystemProcessRunner().run(executable: "/usr/bin/tar", arguments: ["-tzf", path], environment: [:], outputLimit: 16 * 1024 * 1024, wait: true)
        return (result?.stdout ?? "").split(whereSeparator: \.isNewline).map(String.init)
    }

    var tart: Tart {
        Tart(processRunner: processRunner, logger: logger, pullGate: pullGate)
    }

    // A VM of the base's image and hardware with no shares and no tool caches of its own, as builders and facts boots
    // start.
    func lifecycle(name: String, base: Config.RunnerConfig, coordinator: VMShutdownCoordinator, runnerCache: RunnerCache = RunnerCache()) -> VMLifecycle {
        let vm = Config.VM(
            source: base.vm.source,
            hardware: base.vm.hardware,
            mounts: [],
            run: base.vm.run,
            diskSizeGb: base.vm.diskSizeGb,
            ssh: base.vm.ssh,
            guest: base.vm.guest,
            toolCaches: []
        )
        let config = Config.RunnerConfig(
            name: name,
            vm: vm,
            provisioner: .init(type: .script, script: .init(run: "true"), github: nil),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: nil
        )
        return VMLifecycle(
            tart: tart,
            config: config,
            imageRefresh: imageRefresh?.refreshes(base.vm.source) == true ? imageRefresh : nil,
            runnerVersionResolver: GitHubRunnerVersionResolver(),
            runnerCache: runnerCache,
            guestDetector: guestDetector,
            coordinator: coordinator,
            control: RunnerControl(vm: name, logger: logger),
            toolCache: ToolCacheDisk(detector: guestDetector),
            sshRetryDelays: sshRetryDelays,
            sshWaitInterval: sshWaitInterval,
            healthCheckProbeTimeout: Runner.defaultHealthCheckProbeTimeout,
            logger: logger,
            vmLogger: logger,
            sshFiles: sshFiles
        )
    }
}

// Everything a build needs from the host, made before it takes a macOS slot: the plan, the checked downloads and
// the folder the builder reads them from.
struct ToolCachePrepared: Sendable {
    let target: ToolCacheBuildTarget
    var plan: ToolCachePlan
    // As resolved, before an added action that is not an action is dropped, so a refresh check compares the same.
    let contentKey: String
    let token: String
    let share: URL
    let items: [ToolCacheDownloads.Item]
    let verified: [String: ToolCacheDownloads.Verified]
    let expectedArchives: Int
    let releaseArchives: Int
    let baseMajor: Int
}

struct ToolCacheBuildCycle: Sendable {
    let target: ToolCacheBuildTarget
    let environment: ToolCacheBuildEnvironment
    // Called as each step starts, so attempt.json says where a build was.
    var step: @Sendable (String) async -> Void = { _ in }
    // Called just before the image is renamed into place, with the inode the lock file records.
    var renaming: @Sendable (String, UInt64) async throws -> Void = { _, _ in }

    private var logger: Logger {
        environment.logger
    }

    private func log(_ level: LogLevel, _ line: String) {
        logger.log(level, "tool cache build: \(line)")
    }

    private var fetcher: ToolCacheFetcher {
        ToolCacheFetcher(http: environment.http, apiRoots: target.actionHosts.map(\.apiRoot))
    }

    private func dotComToken() -> String? {
        guard let path = target.spec.dotComTokenPath else {
            return nil
        }
        do {
            let token = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty ? nil : token
        } catch {
            log(.warning, "cannot read host.caches.dotComTokenPath \(path) (\(fileErrorReason(error))); api.github.com is asked without a token")
            return nil
        }
    }

    func resolver() -> ToolCacheResolver {
        resolver(token: dotComToken())
    }

    private func resolver(token: String?) -> ToolCacheResolver {
        let logger = self.logger
        return ToolCacheResolver(fetcher: fetcher, actionHosts: target.actionHosts, dotComToken: token) { level, line in
            logger.log(level, line)
        }
    }

    // MARK: Before the slot

    func prepare(previous: ToolCacheLock?) async throws -> ToolCachePrepared {
        await step("resolve")
        let dotComToken = dotComToken()
        if let dotComToken {
            let held = ToolCacheEnvNames.tokenIssues(cache: target.spec.name, env: target.spec.env, token: dotComToken)
            guard held.isEmpty else {
                throw ToolCacheBuildFailure(step: "resolve", reason: held.joined(separator: "; "))
            }
        }
        let majors = target.servedMajors(facts: environment.facts, detector: environment.guestDetector, recorded: previous?.majors ?? [])
        guard let newest = majors.max(), let oldest = majors.min() else {
            throw ToolCacheBuildFailure(step: "facts", reason: "sand does not know the macOS version of any served image that takes \(target.spec.name) yet; a VM's first boot of one, or a facts boot, finds it out")
        }
        let resolver = resolver(token: dotComToken)
        var minimums = previous?.knownMinimums ?? [:]
        var plan: ToolCachePlan
        do {
            plan = try await resolver.resolve(target.spec, majors: majors, minimums: minimums)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ToolCacheFetchError {
            throw ToolCacheBuildFailure(step: "resolve", reason: error.localizedDescription, retryAfter: error.retryAfter)
        } catch {
            throw ToolCacheBuildFailure(step: "resolve", reason: error.localizedDescription)
        }
        let items = Self.items(plan, previous: previous)
        await step("free space")
        let downloads = ToolCacheDownloads(folder: target.files.downloads, fetcher: fetcher, token: { try await resolver.token(forRoot: $0) })
        moveOldDownloads()
        let pending = items.filter { downloads.kept($0) == nil }
        let pendingBytes = pending.reduce(Int64(0)) { $0 + ($1.expectedBytes(plan) ?? environment.limits.unknownSize) }
        let totalBytes = items.reduce(Int64(0)) { $0 + ($1.expectedBytes(plan) ?? environment.limits.unknownSize) }
        try checkSpace(download: pendingBytes, total: totalBytes)
        await step("download")
        do {
            try downloads.prepareFolder()
        } catch {
            throw ToolCacheBuildFailure(step: "download", reason: "cannot make \(target.files.downloads.path): \(fileErrorReason(error))")
        }
        log(.info, "downloading \(pending.count) files (\(Self.gigabytes(pendingBytes))), \(items.count - pending.count) already on disk")
        var verified: [String: ToolCacheDownloads.Verified] = [:]
        for item in items {
            do {
                verified[item.url] = try await downloads.fetch(item)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ToolCacheBuildFailure(step: "download \(item.fileName)", reason: error.localizedDescription, retryAfter: (error as? ToolCacheFetchError)?.retryAfter)
            }
        }
        for tool in plan.tools where minimums[ToolCachePlan.minimumKey(tool.tool, tool.version)] == nil && tool.tool != .python {
            guard let file = verified[tool.url] else {
                continue
            }
            do {
                minimums[ToolCachePlan.minimumKey(tool.tool, tool.version)] = try environment.readMinimum(file.path, tool.tool)
            } catch {
                log(.warning, "cannot read the minimum macOS of \(tool.tool.title) \(tool.version) (\(error.localizedDescription)); every guest links it")
            }
        }
        for line in plan.applyMinimums(minimums) {
            log(.info, line)
        }
        let contentKey = plan.contentKey
        for action in plan.added {
            guard let file = verified[action.url] else {
                continue
            }
            if let problem = await actionProblem(file.path) {
                log(.warning, "skipped \(action.action): \(problem)")
                plan.skippedActions.append(.init(what: action.action, reason: problem))
                plan.added.removeAll { $0 == action }
            }
        }
        var releaseArchives = 0
        if let release = plan.release, let file = verified[release.url] {
            let entries = (try? await environment.listArchive(file.path)) ?? []
            releaseArchives = Self.archives(in: entries, removing: plan.actionsRemove)
            let removed = Set(entries.compactMap { Self.archiveFolder($0)?.lowercased() }).intersection(plan.actionsRemove)
            for name in plan.actionsRemove where !removed.contains(name) {
                log(.info, "actions.remove \(name.replacingOccurrences(of: "_", with: "/")) matches nothing in \(release.tag)")
            }
        }
        await step("share")
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let share = target.files.share(token)
        do {
            try writeShare(share, plan: plan, verified: verified, releaseArchives: releaseArchives)
        } catch {
            try? FileManager.default.removeItem(at: share)
            throw ToolCacheBuildFailure(step: "share", reason: "cannot make \(share.path): \(fileErrorReason(error))")
        }
        let baseMajor = target.spec.buildsOnNewest ? newest : oldest
        log(.info, "plan for macOS \(Self.majorsText(majors)): \(plan.toolSummary); action archives \(plan.release?.tag ?? "none")\(plan.added.map { "; added \($0.action) (\($0.sha.prefix(7)))" }.joined()); built on macOS \(baseMajor)")
        return ToolCachePrepared(
            target: target, plan: plan, contentKey: contentKey, token: token, share: share, items: items, verified: verified,
            expectedArchives: releaseArchives + plan.added.count, releaseArchives: releaseArchives, baseMajor: baseMajor
        )
    }

    // An earlier sand kept the downloads beside the image under the same names. Each file is hashed again against its
    // record before it is used, so they move rather than download again.
    private func moveOldDownloads() {
        let old = target.files.oldDownloads
        guard FileManager.default.fileExists(atPath: old.path) else {
            return
        }
        if !FileManager.default.fileExists(atPath: target.files.downloads.path), Darwin.rename(old.path, target.files.downloads.path) == 0 {
            log(.info, "moved the downloads an earlier sand kept in \(old.path) to \(target.files.downloads.path)")
            return
        }
        try? FileManager.default.removeItem(at: old)
    }

    static func items(_ plan: ToolCachePlan, previous: ToolCacheLock?) -> [ToolCacheDownloads.Item] {
        func previousSHA(_ url: String) -> String? {
            previous?.tools.first { $0.url == url }?.sha256 ?? (previous?.actions.release?.url == url ? previous?.actions.release?.sha256 : nil)
        }
        var items = plan.tools.map {
            ToolCacheDownloads.Item(url: $0.url, fileName: $0.fileName, digest: $0.digest, tokenRoot: nil, previousSHA256: previousSHA($0.url))
        }
        if let release = plan.release {
            items.append(.init(url: release.url, fileName: "action-versions.tar.gz", digest: release.digest, tokenRoot: nil, previousSHA256: previousSHA(release.url)))
        }
        items += plan.added.map {
            .init(url: $0.url, fileName: "\($0.folder)-\($0.sha).tar.gz", digest: nil, tokenRoot: $0.host, maxBytes: ToolCacheDownloads.actionLimit)
        }
        return items
    }

    // The runner reads an archive of the action's repository: one top folder holding action.yml, action.yaml or a
    // Dockerfile.
    private func actionProblem(_ path: String) async -> String? {
        guard let entries = try? await environment.listArchive(path) else {
            return "the tarball cannot be read"
        }
        let tops = Set(entries.compactMap { $0.split(separator: "/").first.map(String.init) }.filter { $0 != "." && $0 != "pax_global_header" })
        guard tops.count == 1, let top = tops.first else {
            return "the tarball does not hold one folder"
        }
        guard entries.contains(where: { ["\(top)/action.yml", "\(top)/action.yaml", "\(top)/Dockerfile"].contains($0) }) else {
            return "the repository has no action.yml, action.yaml or Dockerfile at its root"
        }
        return nil
    }

    static func archiveFolder(_ entry: String) -> String? {
        let parts = entry.split(separator: "/").map(String.init).filter { $0 != "." }
        guard parts.count == 2, parts[1].hasSuffix(".tar.gz") else {
            return nil
        }
        return parts[0]
    }

    static func archives(in entries: [String], removing: [String]) -> Int {
        entries.compactMap(archiveFolder).filter { !removing.contains($0.lowercased()) }.count
    }

    private func writeShare(_ share: URL, plan: ToolCachePlan, verified: [String: ToolCacheDownloads.Verified], releaseArchives: Int) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: share, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func place(_ source: String, _ name: String) throws {
            let destination = share.appendingPathComponent(name)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let code = environment.clone(source, destination.path)
            if code != 0 {
                try manager.copyItem(atPath: source, toPath: destination.path)
            }
        }
        var plan_tsv: [String] = []
        for tool in plan.tools {
            guard let file = verified[tool.url] else {
                continue
            }
            try place(file.path, tool.fileName)
            plan_tsv.append([tool.tool == .ruby ? "ruby" : "setup", tool.tool.folder, tool.version, tool.fileName, tool.tool.title].joined(separator: "\t"))
        }
        var actions: [String] = []
        if let release = plan.release, let file = verified[release.url] {
            try place(file.path, "action-versions.tar.gz")
            actions.append("release\taction-versions.tar.gz")
        }
        actions += plan.actionsRemove.map { "remove\t\($0)" }
        for action in plan.added {
            guard let file = verified[action.url] else {
                continue
            }
            let name = "actions/\(action.folder)-\(action.sha).tar.gz"
            try place(file.path, name)
            actions.append("add\t\(action.folder)\t\(action.sha)\t\(name)")
        }
        actions.append("expect\t\(releaseArchives + plan.added.count)")
        try Data((plan_tsv.map { $0 + "\n" }.joined()).utf8).write(to: share.appendingPathComponent("plan.tsv"))
        try Data((actions.map { $0 + "\n" }.joined()).utf8).write(to: share.appendingPathComponent("actions.tsv"))
    }

    // The estimate leaves the larger of the build's own margin and host.disk.reserve free.
    private func checkSpace(download: Int64, total: Int64) throws {
        let needed = download + 4 * total + max(environment.limits.margin, environment.diskReserve)
        guard let free = environment.capacity(target.files.folder) else {
            return
        }
        log(.debug, "free space on the image's volume: \(Self.gigabytes(free)), the build needs about \(Self.gigabytes(needed))")
        guard free >= needed else {
            throw ToolCacheBuildFailure(step: "free space", reason: "not enough free space for \(target.files.folder.path): \(Self.gigabytes(free)) free, the build needs about \(Self.gigabytes(needed))")
        }
    }

    static func gigabytes(_ bytes: Int64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1e9)
    }

    static func majorsText(_ majors: [Int]) -> String {
        let words = majors.map(String.init)
        return words.count > 1 ? words.dropLast().joined(separator: ", ") + " and " + words.last! : words.joined()
    }

    // MARK: In the slot

    struct GuestFacts: Sendable {
        var report = ToolCacheBuilderGuest.Report(stdout: "")
    }

    // H6 to H13. Any failure or a cancel leaves no builder VM, no new image and no share, and the image in place
    // stays as it was.
    func build(_ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String) async throws -> ToolCacheLock {
        let started = ContinuousClock.now
        let newImage = target.files.newImage(prepared.token)
        let logger = self.logger
        let tart = environment.tart
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger, sshFiles: environment.sshFiles), logger: logger)
        do {
            let limit = environment.limits.whole
            let lock: ToolCacheLock
            do {
                lock = try await runWithTimeout(limit) {
                    try await run(prepared, base: base, slot: slot, newImage: newImage, coordinator: coordinator)
                }
            } catch is TimeoutError {
                throw ToolCacheBuildFailure(step: "build", reason: "the build did not finish within \(DoctorJobs.describe(.seconds(limit)))")
            }
            log(.info, "done in \(DoctorJobs.describe(ContinuousClock.now - started)): \(target.image) (\(Self.gigabytes((lock.sizes?.hostedtoolcache ?? 0) * 1024 + (lock.sizes?.frameworks ?? 0) * 1024 + (lock.sizes?.actionarchivecache ?? 0) * 1024)) used); VMs that boot from now on get it")
            return lock
        } catch {
            await coordinator.cleanup(reason: "tool cache build stopped")
            unlink(newImage)
            try? FileManager.default.removeItem(at: prepared.share)
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    func discard(_ prepared: ToolCachePrepared) {
        try? FileManager.default.removeItem(at: prepared.share)
    }

    private func run(_ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String, newImage: String, coordinator: VMShutdownCoordinator) async throws -> ToolCacheLock {
        let files = target.files
        let plan = prepared.plan
        await step("free space")
        let total = prepared.verified.values.reduce(Int64(0)) { $0 + $1.bytes }
        try checkSpace(download: 0, total: total)

        await step("empty image")
        let maker = ToolCacheImageMaker(processRunner: environment.processRunner, attachment: environment.attachment, clone: environment.clone, timeout: environment.limits.diskutil)
        do {
            switch try await maker.make(files, name: target.spec.name, at: newImage) {
            case .template(let template):
                log(.info, "made the empty image \(newImage) from the template \(template)")
            case .diskutil(let seconds):
                log(.info, "made the empty image \(newImage) (\(ToolCacheImageMaker.bytes / 1_000_000_000) GB, sparse) in \(String(format: "%.1f", seconds))s")
            }
        } catch let failure as ToolCacheImageMaker.Failure {
            throw ToolCacheBuildFailure(step: "empty image", reason: failure.reason, hint: failure.hint)
        }

        await step("clone")
        let vm = target.builderVM
        let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator)
        var attachments: BootAttachments
        do {
            try await lifecycle.prepareSource()
            attachments = try await lifecycle.cloneFresh(name: vm, deleteLeftover: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let refused as PullRefused {
            throw ToolCacheBuildFailure(step: "pull", reason: refused.line)
        } catch {
            throw ToolCacheBuildFailure(step: "clone", reason: String(describing: error))
        }
        log(.info, "builder VM \(vm) from \(base.vm.source.resolvedSource) \(slot)")
        attachments.mounts = [Tart.DirectoryMount(hostPath: prepared.share.path, name: ToolCacheBuilderGuest.shareName, readOnly: true)]
        attachments.builderDisk = newImage

        await step("boot")
        let tartRun: ProcessHandle
        let ssh: SSHClient
        switch try await lifecycle.boot(name: vm, attachments: attachments) {
        case let .ready(handle, _, readySSH):
            tartRun = handle
            ssh = readySSH
        case .ipNotReady:
            throw ToolCacheBuildFailure(step: "boot", reason: "the builder did not come up: tart run ended before it was ready, or it got no IP address (Tart may have refused the new image)")
        case .sshNotReady:
            throw ToolCacheBuildFailure(step: "boot", reason: "SSH to the builder did not answer")
        case .untrusted(let reason):
            throw ToolCacheBuildFailure(step: "boot", reason: reason)
        }

        let facts = try await watchingSpace {
            try await guestSteps(prepared, ssh: ssh)
        }

        await step("shutdown")
        _ = try? await runWithTimeout(30) {
            try await ssh.exec(command: "sudo -n /sbin/shutdown -h now")
        }
        let limit = environment.limits.shutdown
        let exit: ProcessResult
        do {
            exit = try await runWithTimeout(limit) {
                try await tartRun.waitAsync(terminateOnCancel: false)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolCacheBuildFailure(step: "shutdown", reason: "the guest did not shut down cleanly (\(error.localizedDescription))")
        }
        guard exit.exitCode == 0 else {
            throw ToolCacheBuildFailure(step: "shutdown", reason: "the guest did not shut down cleanly (tart run exited with \(exit.exitCode))")
        }
        await coordinator.deactivate()
        do {
            try await VMDestroyer(tart: environment.tart, logger: logger, sshFiles: environment.sshFiles).destroy(name: vm, stop: false)
            log(.info, "guest shut down cleanly; builder VM deleted")
        } catch {
            log(.warning, "guest shut down cleanly, but the builder VM \(vm) could not be deleted (\(String(describing: error))); the next start tries again")
        }

        await step("seal")
        if environment.attachment.isAttached(newImage) {
            throw ToolCacheBuildFailure(step: "seal", reason: "\(newImage) is still attached")
        }
        let descriptor = open(newImage, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw ToolCacheBuildFailure(step: "seal", reason: "cannot open \(newImage): \(String(cString: strerror(errno)))")
        }
        if fcntl(descriptor, F_FULLFSYNC) != 0 {
            fsync(descriptor)
        }
        close(descriptor)
        chmod(newImage, 0o444)
        guard let identity = toolCacheFileIdentity(newImage) else {
            throw ToolCacheBuildFailure(step: "seal", reason: "\(newImage) is gone")
        }

        await step("rename")
        let now = environment.now()
        let lock = makeLock(prepared, facts: facts.report, base: base, identity: identity, now: now)
        let previousLock = try? Data(contentsOf: URL(fileURLWithPath: files.lockFile))
        do {
            try await renaming(newImage, identity.inode)
            try lock.write(to: files.lockFile)
        } catch {
            throw ToolCacheBuildFailure(step: "rename", reason: "cannot write \(files.lockFile): \(error.localizedDescription)")
        }
        guard Darwin.rename(newImage, files.image) == 0 else {
            let reason = "cannot rename \(newImage) to \(files.image): \(String(cString: strerror(errno)))"
            // A lock file naming the new inode beside the old image would make the old image look replaced by hand.
            restoreLock(previousLock)
            throw ToolCacheBuildFailure(step: "rename", reason: reason)
        }
        syncFolder(files.folder)

        try? FileManager.default.removeItem(at: prepared.share)
        ToolCacheDownloads(folder: files.downloads, fetcher: fetcher).prune(keeping: prepared.items.filter { item in
            plan.added.contains { $0.url == item.url } || !item.url.contains("/tarball/")
        })
        return lock
    }

    private func restoreLock(_ previous: Data?) {
        let lockFile = target.files.lockFile
        let folder = URL(fileURLWithPath: lockFile).deletingLastPathComponent()
        if let previous {
            try? StateFile.replace(lockFile, with: previous, in: folder, calls: .system, fileMode: 0o644, prepareDirectory: false)
        } else {
            unlink(lockFile)
            syncFolder(folder)
        }
    }

    // The builder is stopped once the host's disk runs low, since a full disk shows in the guest only as write errors.
    private func watchingSpace<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let capacity = environment.capacity
        let folder = target.files.folder
        let interval = environment.limits.monitorInterval
        let minimum = environment.limits.minimumFree
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await work()
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(interval))
                    if let free = capacity(folder), free < minimum {
                        throw ToolCacheBuildFailure(step: "free space", reason: "the host's disk has \(Self.gigabytes(free)) free, under the \(Self.gigabytes(minimum)) a build keeps; the builder was stopped")
                    }
                }
            }
            defer {
                group.cancelAll()
            }
            while let result = try await group.next() {
                if let result {
                    return result
                }
            }
            throw CancellationError()
        }
    }

    private func guestSteps(_ prepared: ToolCachePrepared, ssh: SSHClient) async throws -> GuestFacts {
        var facts = GuestFacts()
        let started = ContinuousClock.now
        let prepareOutput = try await guest("prepare", ToolCacheBuilderGuest.command(.prepare, name: target.spec.name), ssh: ssh, limit: environment.limits.guestStep)
        facts.report = ToolCacheBuilderGuest.Report(stdout: prepareOutput)
        let user = facts.report.first("user")?.split(separator: " ").first.map(String.init) ?? "unknown"
        log(.info, "volume ready after \(DoctorJobs.describe(ContinuousClock.now - started)), owned by \(user) (uid \(facts.report.field("user", "uid") ?? "?")), Spotlight \(facts.report.first("spotlight") ?? "unknown")")
        if let grew = facts.report.all("disk").first(where: { $0.hasPrefix("grew ") }) {
            log(.info, "grew the builder's own disk (\(grew.dropFirst("grew ".count)))")
        }
        var stdout = prepareOutput
        for (index, tool) in prepared.plan.tools.enumerated() {
            let output = try await guest("install \(tool.tool.title) \(tool.version)", ToolCacheBuilderGuest.command(.tool, name: target.spec.name, line: index + 1), ssh: ssh, limit: environment.limits.tool)
            stdout += output
            let report = ToolCacheBuilderGuest.Report(stdout: output)
            if let installed = report.first("installed") {
                let seconds = installed.split(separator: " ").last.map(String.init) ?? "?"
                log(.info, "installed \(tool.tool.title) \(tool.version) (\(seconds)s)")
            }
            for skipped in report.all("skipped") {
                log(.warning, "skipped \(skipped)")
            }
        }
        if prepared.plan.tools.contains(where: { $0.tool == .python }) {
            let output = try await guest("python", ToolCacheBuilderGuest.command(.python, name: target.spec.name), ssh: ssh, limit: environment.limits.guestStep)
            stdout += output
            for line in ToolCacheBuilderGuest.Report(stdout: output).all("python") {
                let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
                log(.info, "Python \(parts.first ?? "?") runs from the volume (\(parts.count > 3 ? parts[3] : "?"))")
            }
        }
        let actions = try await guest("actions", ToolCacheBuilderGuest.command(.actions, name: target.spec.name), ssh: ssh, limit: environment.limits.guestStep)
        stdout += actions
        let actionReport = ToolCacheBuilderGuest.Report(stdout: actions)
        log(.info, "action archives: \(actionReport.field("actions", "repositories") ?? "0") repositories, \(actionReport.field("actions", "archives") ?? "0") archives")
        if let script = target.spec.script {
            await step("script")
            let scriptStarted = ContinuousClock.now
            do {
                _ = try await runWithTimeout(environment.limits.script) {
                    try await ssh.exec(command: ToolCacheBuilderGuest.userScript(script, name: target.spec.name))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) {
                let last = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                throw ToolCacheBuildFailure(step: "script", reason: "the script exited with \(exitCode)" + (last.isEmpty ? "" : " (\(last))"))
            } catch {
                throw ToolCacheBuildFailure(step: "script", reason: error.localizedDescription)
            }
            log(.info, "script finished (\(DoctorJobs.describe(ContinuousClock.now - scriptStarted)))")
        }
        stdout += try await guest("finish", ToolCacheBuilderGuest.command(.finish, name: target.spec.name), ssh: ssh, limit: environment.limits.guestStep)
        facts.report = ToolCacheBuilderGuest.Report(stdout: stdout)
        return facts
    }

    private func guest(_ name: String, _ command: String, ssh: SSHClient, limit: TimeInterval) async throws -> String {
        await step(name)
        do {
            return try await runWithTimeout(limit) {
                try await ssh.exec(command: command)?.stdout ?? ""
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) {
            throw ToolCacheBuildFailure(step: name, reason: ToolCacheBuilderGuest.reason(exitCode: exitCode, stderr: stderr))
        } catch is TimeoutError {
            throw ToolCacheBuildFailure(step: name, reason: "did not finish within \(DoctorJobs.describe(.seconds(limit)))")
        } catch {
            throw ToolCacheBuildFailure(step: name, reason: error.localizedDescription)
        }
    }

    private func makeLock(_ prepared: ToolCachePrepared, facts: ToolCacheBuilderGuest.Report, base: Config.RunnerConfig, identity: ToolCacheLock.Image, now: Date) -> ToolCacheLock {
        let plan = prepared.plan
        var skipped = plan.skipped
        var tools: [ToolCacheLock.Tool] = []
        let skippedRuby = facts.all("skipped")
        let rubyNeeds = facts.all("needs")
        for tool in plan.tools {
            let name = "Ruby \(tool.version)"
            if tool.tool == .ruby, let line = skippedRuby.first(where: { $0.hasPrefix(name + " ") }) {
                skipped.append(.init(what: name, reason: String(line.dropFirst(name.count + 1))))
                continue
            }
            let homebrew = tool.tool == .ruby ? rubyNeeds.first { $0 == name || $0.hasPrefix(name + " ") }.map { $0.split(separator: " ").dropFirst(2).map(String.init) } : nil
            let file = prepared.verified[tool.url]
            tools.append(.init(
                tool: tool.tool, version: tool.version, pattern: tool.pattern, from: tool.from, url: tool.url, bytes: file?.bytes ?? 0, sha256: file?.sha256 ?? "",
                digestChecked: file?.digestChecked ?? false, homebrew: homebrew, minimumOS: tool.minimumOS, calledForBy: tool.calledForBy
            ))
        }
        for index in skipped.indices where skipped[index].minimumOS == nil {
            skipped[index].minimumOS = plan.tools.first { "\($0.tool.title) \($0.version)" == skipped[index].what }?.minimumOS
        }
        let release = plan.release.flatMap { release in
            prepared.verified[release.url].map { ToolCacheLock.Release(tag: release.tag, url: release.url, bytes: $0.bytes, sha256: $0.sha256, digestChecked: $0.digestChecked) }
        }
        let python = facts.all("python").first.map { line -> ToolCacheLock.Python in
            let fields = line.split(separator: " ")
            func value(_ name: String) -> String? {
                fields.first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
            }
            return .init(pip: value("pip"), certifi: value("certifi"))
        }
        func size(_ name: String) -> Int64? {
            facts.all("size").first { $0.hasPrefix("\(name) ") }.flatMap { Int64($0.split(separator: " ").last ?? "") }
        }
        return ToolCacheLock(
            fingerprint: plan.fingerprint,
            contentKey: prepared.contentKey,
            image: identity,
            builtAt: now,
            checkedAt: now,
            writer: .init(pid: getpid(), config: environment.configPath),
            builder: .init(
                source: base.vm.source.resolvedSource,
                vm: target.builderVM,
                macOS: facts.first("macos"),
                user: facts.first("user")?.split(separator: " ").first.map(String.init),
                uid: facts.field("user", "uid").flatMap(Int.init)
            ),
            defaults: plan.defaults,
            tools: tools,
            removed: plan.removed,
            skipped: skipped,
            actions: .init(
                release: release,
                removed: plan.actionsRemove,
                added: plan.added.map { .init(action: $0.action, sha: $0.sha, host: $0.host, sha256: prepared.verified[$0.url]?.sha256 ?? "") },
                skipped: plan.skippedActions,
                archives: facts.field("actions", "archives").flatMap(Int.init)
            ),
            python: python,
            script: target.spec.scriptSHA256,
            sizes: .init(hostedtoolcache: size("hostedtoolcache"), frameworks: size("Library"), actionarchivecache: size("actionarchivecache")),
            platform: ToolCacheBuildSpec.platform,
            majors: plan.majors,
            toolsets: Dictionary(uniqueKeysWithValues: plan.toolsets.map { (String($0.key), $0.value) }),
            toolCache: tools.map { .init(entry: "\($0.tool.folder)/\($0.version)/\(ToolCacheBuildSpec.architecture)", minimumOS: $0.minimumOS, madeBy: "tools") }
        )
    }
}

private extension ToolCacheDownloads.Item {
    func expectedBytes(_ plan: ToolCachePlan) -> Int64? {
        plan.tools.first { $0.url == url }?.bytes ?? (plan.release?.url == url ? plan.release?.bytes : nil)
    }
}
