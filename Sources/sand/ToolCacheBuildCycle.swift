import Darwin
import Foundation
import Synchronization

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
    var shutdown: TimeInterval = 180
    var monitorInterval: TimeInterval = 15
    // A detached step is polled this often, each SSH command to start, poll or read it gets this long, and this many
    // polls in a row that SSH does not answer end the step.
    var poll: TimeInterval = 5
    var command: TimeInterval = 10
    var pollFailures = 12
    // Below this the builder is stopped: a full host disk shows in the guest only as write errors.
    var minimumFree: Int64 = 2_000_000_000
    var margin: Int64 = 10_000_000_000
    // An added action whose size nothing announces is counted as this much until it is downloaded.
    var unknownSize: Int64 = 150_000_000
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
    // The SHA-256 of every file in an archive, which the builder checks the archive folder it lays out against.
    var hashArchive: @Sendable (String) throws -> [String: String] = { try TarFileHashes.read(archive: URL(fileURLWithPath: $0)) }
    var limits = ToolCacheLimits()
    var sshFiles: SSHFileStore? = nil
    // host.disk: the builder's image pull goes through its pull gate, and its free-space check keeps the reserve free.
    var pullGate: HostDisk? = nil
    var diskReserve: Int64 = 0
    var sshRetryDelays: [TimeInterval] = Runner.defaultSSHRetryDelays
    var sshWaitInterval: TimeInterval = Runner.defaultSSHWaitInterval
    var configPath: String? = nil
    var writer: ToolCacheWriter = .run
    var now: @Sendable () -> Date = { Date() }
    // What a step's limit is counted on.
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }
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
    // Every file the archive step lays out, by its path in the archive folder, with its SHA-256.
    let archives: [String: String]
    let lists: ToolCacheBuilderGuest.ListSums
    let baseMajor: Int
    let startedAt: Date
    let downloadSeconds: Double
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
        let startedAt = environment.now()
        let hostStarted = ContinuousClock.now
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
        var archives: [String: String] = [:]
        if let release = plan.release, let file = verified[release.url] {
            let hashes: [String: String]
            do {
                hashes = try environment.hashArchive(file.path)
            } catch {
                throw ToolCacheBuildFailure(step: "share", reason: "cannot read the archives in \(file.path): \(error.localizedDescription)")
            }
            for (path, sha256) in hashes {
                if let folder = path.split(separator: "/").first.map({ String($0).lowercased() }), plan.actionsRemove.contains(folder) {
                    continue
                }
                archives[path] = sha256
            }
            let folders = Set(hashes.keys.compactMap { $0.split(separator: "/").first.map { String($0).lowercased() } })
            for name in plan.actionsRemove where !folders.contains(name) {
                log(.info, "actions.remove \(name.replacingOccurrences(of: "_", with: "/")) matches nothing in \(release.tag)")
            }
        }
        for action in plan.added {
            archives["\(action.folder)/\(action.sha).tar.gz"] = verified[action.url]?.sha256
        }
        await step("share")
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let share = target.files.share(token)
        let lists: ToolCacheBuilderGuest.ListSums
        do {
            lists = try writeShare(share, plan: plan, verified: verified, archives: archives)
        } catch {
            try? FileManager.default.removeItem(at: share)
            throw ToolCacheBuildFailure(step: "share", reason: "cannot make \(share.path): \(fileErrorReason(error))")
        }
        let baseMajor = target.spec.buildsOnNewest ? newest : oldest
        log(.info, "plan for macOS \(Self.majorsText(majors)): \(plan.toolSummary); action archives \(plan.release?.tag ?? "none")\(plan.added.map { "; added \($0.action) (\($0.sha.prefix(7)))" }.joined()); built on macOS \(baseMajor)")
        return ToolCachePrepared(
            target: target, plan: plan, contentKey: contentKey, token: token, share: share, items: items, verified: verified, archives: archives, lists: lists,
            baseMajor: baseMajor, startedAt: startedAt, downloadSeconds: Self.seconds(since: hostStarted)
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

    // Besides the downloads: plan.tsv and actions.tsv say what to install, archives.sha256 what the archive folder must
    // hold, and files.sha256 every file of the share, which the builder checks its copy against.
    private func writeShare(_ share: URL, plan: ToolCachePlan, verified: [String: ToolCacheDownloads.Verified], archives: [String: String]) throws -> ToolCacheBuilderGuest.ListSums {
        let manager = FileManager.default
        try manager.createDirectory(at: share, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var files: [String: String] = [:]
        func place(_ file: ToolCacheDownloads.Verified, _ name: String) throws {
            let destination = share.appendingPathComponent(name)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if environment.clone(file.path, destination.path) != 0 {
                try manager.copyItem(atPath: file.path, toPath: destination.path)
            }
            files[name] = file.sha256
        }
        func write(_ lines: [String], _ name: String) throws {
            let data = Data(lines.map { $0 + "\n" }.joined().utf8)
            try data.write(to: share.appendingPathComponent(name))
            files[name] = ToolCacheBuildSpec.sha256Hex(data)
        }
        var planLines: [String] = []
        for tool in plan.tools {
            guard let file = verified[tool.url] else {
                continue
            }
            try place(file, tool.fileName)
            planLines.append([tool.tool == .ruby ? "ruby" : "setup", tool.tool.folder, tool.version, tool.fileName, tool.tool.title].joined(separator: "\t"))
        }
        var actions: [String] = []
        if let release = plan.release, let file = verified[release.url] {
            try place(file, "action-versions.tar.gz")
            actions.append("release\taction-versions.tar.gz")
        }
        actions += plan.actionsRemove.map { "remove\t\($0)" }
        for action in plan.added {
            guard let file = verified[action.url] else {
                continue
            }
            let name = "actions/\(action.folder)-\(action.sha).tar.gz"
            try place(file, name)
            actions.append("add\t\(action.folder)\t\(action.sha)\t\(name)")
        }
        try write(planLines, "plan.tsv")
        try write(actions, ToolCacheBuilderGuest.actionsList)
        try write(Self.sumLines(archives), ToolCacheBuilderGuest.archivesList)
        try Data(Self.sumLines(files).map { $0 + "\n" }.joined().utf8).write(to: share.appendingPathComponent(ToolCacheBuilderGuest.filesList))
        return .init(actions: files[ToolCacheBuilderGuest.actionsList] ?? "", archives: files[ToolCacheBuilderGuest.archivesList] ?? "")
    }

    // shasum's form, two spaces between the sum and the path, in path order.
    static func sumLines(_ sums: [String: String]) -> [String] {
        sums.sorted { $0.key < $1.key }.map { "\($0.value)  \($0.key)" }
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

    // What the volume holds, from the sizes the finish step reported in KB.
    static func used(_ lock: ToolCacheLock) -> String {
        gigabytes(((lock.sizes?.hostedtoolcache ?? 0) + (lock.sizes?.frameworks ?? 0) + (lock.sizes?.actionarchivecache ?? 0)) * 1024)
    }

    static func majorsText(_ majors: [Int]) -> String {
        let words = majors.map(String.init)
        return words.count > 1 ? words.dropLast().joined(separator: ", ") + " and " + words.last! : words.joined()
    }

    // MARK: In the slot

    struct GuestFacts: Sendable {
        var report = ToolCacheBuilderGuest.Report(stdout: "")
    }

    // A fresh builder found the half-built image damaged.
    private struct PickupRefused: Error {
        let reason: String
    }

    private struct StepRun: Sendable {
        let stdout: String
        let stderr: String
        let status: Int32
        let pid: Int32?
        let ownGroup: Bool
    }

    // H6 to H13. A failure leaves no builder VM, no new image, no build record and no share, and the image in place
    // stays as it was. A stop leaves the new image and its record, from which the next build picks it up.
    func build(_ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String) async throws -> ToolCacheLock {
        let files = target.files
        let logger = self.logger
        let tart = environment.tart
        let coordinator = VMShutdownCoordinator(destroyer: VMDestroyer(tart: tart, logger: logger, sshFiles: environment.sshFiles), logger: logger)
        let writer = ToolCacheBuildRecordWriter(path: files.buildRecord, clock: environment.clock)
        let current = CurrentStep()
        var cycle = self
        let outer = step
        cycle.step = { name in
            current.set(name)
            await outer(name)
        }
        let name = target.spec.name
        let limit = target.spec.buildTimeout
        let limitText = ToolCacheBuildSpec.durationText(limit)
        do {
            let lock = try await withinLimit(limit, writer: writer, step: { current.name }) { [cycle] in
                let pickup = cycle.pickable(prepared)
                do {
                    return try await cycle.run(prepared, base: base, slot: slot, coordinator: coordinator, writer: writer, pickup: pickup)
                } catch let refused as PickupRefused {
                    cycle.log(.warning, "the half-built image \(writer.record?.newImage ?? "") did not pass diskutil verifyVolume (\(refused.reason)); the build starts again from an empty image")
                    await coordinator.cleanup(reason: "tool cache build starts again from an empty image")
                    cycle.discard(writer)
                    return try await cycle.run(prepared, base: base, slot: slot, coordinator: coordinator, writer: writer, pickup: nil)
                }
            }
            let running = DoctorJobs.describe(.seconds(Int(lock.runningSeconds ?? 0)))
            log(.info, "downloads took \(DoctorJobs.describe(.seconds(Int(lock.downloadSeconds ?? 0)))) before the build took its place")
            log(.info, "done in \(running) of its \(limitText) limit: \(name) \(files.stem) (\(Self.used(lock)) used); VMs that boot from now on get it")
            if (lock.runningSeconds ?? 0) > limit * 0.75 {
                logger.warning("tool cache build of \(name) took \(running) of its \(limitText) limit; raise toolCaches.\(name).buildTimeout before a slower build reaches it")
            }
            return lock
        } catch {
            await coordinator.cleanup(reason: "tool cache build stopped")
            try? FileManager.default.removeItem(at: prepared.share)
            if error is CancellationError || Task.isCancelled {
                if let record = writer.record {
                    try? writer.update { _ in }
                    log(.info, "stopped part way at \(record.stepRunning ?? "a step boundary"); \(record.newImage) and its build record stay, so the next build picks it up")
                } else {
                    unlink(files.newImage(prepared.token))
                }
                throw CancellationError()
            }
            discard(writer)
            unlink(files.newImage(prepared.token))
            throw error
        }
    }

    func discard(_ prepared: ToolCachePrepared) {
        try? FileManager.default.removeItem(at: prepared.share)
    }

    private func discard(_ writer: ToolCacheBuildRecordWriter) {
        if let newImage = writer.record?.newImage {
            unlink(newImage)
        }
        writer.clear()
    }

    // A record of this config on its own half-built image is picked up when what the image would hold has not changed
    // since. A cache with a script starts again from an empty image, since sand cannot know what a script had half
    // written.
    private func pickable(_ prepared: ToolCachePrepared) -> ToolCacheBuildRecord? {
        let files = target.files
        guard let record = ToolCacheBuildRecord.read(files.buildRecord) else {
            return nil
        }
        let ownImage = URL(fileURLWithPath: record.newImage).deletingLastPathComponent().standardizedFileURL == files.folder.standardizedFileURL
            && files.isNewImage(URL(fileURLWithPath: record.newImage).lastPathComponent)
        let reason: String
        if record.fingerprint != target.spec.fingerprint {
            reason = "the config changed"
        } else if record.contentKey != prepared.contentKey {
            reason = "what the image would hold changed"
        } else if target.spec.script != nil {
            reason = "\(target.spec.name) has a script, and sand cannot know what it had half written"
        } else if !ownImage || !FileManager.default.fileExists(atPath: record.newImage) {
            reason = "its image is gone"
        } else {
            return record
        }
        log(.info, "the build stopped part way at \(record.stepRunning ?? "a step boundary") starts again from an empty image: \(reason); the downloads stay")
        if ownImage {
            unlink(record.newImage)
        }
        ToolCacheBuildRecord.remove(files.buildRecord)
        return nil
    }

    private func run(
        _ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String, coordinator: VMShutdownCoordinator, writer: ToolCacheBuildRecordWriter,
        pickup: ToolCacheBuildRecord?
    ) async throws -> ToolCacheLock {
        let files = target.files
        let plan = prepared.plan
        await step("free space")
        let total = prepared.verified.values.reduce(Int64(0)) { $0 + $1.bytes }
        try checkSpace(download: 0, total: total)

        let newImage: String
        if let pickup {
            newImage = pickup.newImage
            log(.info, "picks up the build stopped part way at \(pickup.stepRunning ?? "a step boundary") on \(newImage); the \(pickup.stepsDone.filter { $0 != ToolCacheBuildRecord.prepare }.count) steps it finished stay done")
        } else {
            newImage = files.newImage(prepared.token)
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
        }
        var record = pickup ?? ToolCacheBuildRecord(
            fingerprint: target.spec.fingerprint, contentKey: prepared.contentKey, builderVM: target.builderVM, base: "", platform: ToolCacheBuildSpec.platform,
            majors: plan.majors, newImage: newImage, startedAt: prepared.startedAt, downloadSeconds: 0, buildTimeout: Int(target.spec.buildTimeout)
        )
        record.downloadSeconds += prepared.downloadSeconds
        record.writer = environment.writer
        record.base = base.vm.source.resolvedSource
        record.baseImageKey = ImageFactsStore.key(for: base.vm.source, detector: environment.guestDetector)
        record.majors = plan.majors
        record.stepRunning = nil
        record.stepPid = nil
        record.stepOwnGroup = nil
        record.guestAddress = nil
        record.buildTimeout = Int(target.spec.buildTimeout)
        record.hostOSBuild = ToolCacheDisk.systemOSBuild
        record.tartVersion = await SSHVerifyCheck.tartVersion(environment.processRunner)
        try note { try writer.begin(record) }

        await step("clone")
        let vm = target.builderVM
        let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator)
        var attachments: BootAttachments
        do {
            try await lifecycle.prepareSource(refresh: false)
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
        case let .ready(handle, ip, readySSH):
            tartRun = handle
            ssh = readySSH
            try note { try writer.update { $0.guestAddress = ip } }
        case .ipNotReady:
            throw ToolCacheBuildFailure(step: "boot", reason: "the builder did not come up: tart run ended before it was ready, or it got no IP address (Tart may have refused the new image)")
        case .sshNotReady:
            throw ToolCacheBuildFailure(step: "boot", reason: "SSH to the builder did not answer")
        case .untrusted(let reason):
            throw ToolCacheBuildFailure(step: "boot", reason: reason)
        }

        let facts = try await watchingSpace {
            try await guestSteps(prepared, ssh: ssh, writer: writer, pickup: pickup != nil)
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
        let lock = makeLock(prepared, facts: facts.report, base: base, identity: identity, now: now, record: writer.record, runningSeconds: writer.runningSeconds)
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
        writer.clear()

        try? FileManager.default.removeItem(at: prepared.share)
        ToolCacheDownloads(folder: files.downloads, fetcher: fetcher).prune(keeping: prepared.items.filter { item in
            plan.added.contains { $0.url == item.url } || !item.url.contains("/tarball/")
        })
        return lock
    }

    private func note(_ write: () throws -> Void) throws {
        do {
            try write()
        } catch {
            throw ToolCacheBuildFailure(step: "record", reason: "cannot write \(target.files.buildRecord): \(error.localizedDescription)")
        }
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

    // buildTimeout counts the builder's running time from the empty image on, on the environment's clock and across a
    // pick-up, so a build that hangs never keeps its place.
    private func withinLimit<T: Sendable>(
        _ limit: TimeInterval, writer: ToolCacheBuildRecordWriter, step: @escaping @Sendable () -> String, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let poll = environment.limits.poll
        let name = target.spec.name
        let stem = target.files.stem
        let logger = self.logger
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await work()
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(poll))
                    guard writer.record != nil, writer.runningSeconds >= limit else {
                        continue
                    }
                    let text = ToolCacheBuildSpec.durationText(limit)
                    let at = step()
                    logger.warning("tool cache build of \(name) (\(stem)) passed its \(text) limit at \(at) and was ended; raise toolCaches.\(name).buildTimeout if the build is healthy but slow")
                    throw ToolCacheBuildFailure(step: at, reason: "passed its \(text) limit")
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

    // The order is tools, Python's frameworks, the script, then sand's own archive step and the finish. On an image a
    // stopped build left, a step that finished keeps what it reported, except that Python versions install again until
    // the framework step has copied them: their frameworks were on the stopped builder's own disk.
    private func guestSteps(_ prepared: ToolCachePrepared, ssh: SSHClient, writer: ToolCacheBuildRecordWriter, pickup: Bool) async throws -> GuestFacts {
        let name = target.spec.name
        let limits = environment.limits
        let kept = pickup ? (writer.record?.stepReports ?? [:]) : [:]
        var facts = GuestFacts()
        let started = ContinuousClock.now
        // On a half-built image prepare may run diskutil verifyVolume twice, each with a wait of its own.
        let prepareLimit = limits.guestStep + (pickup ? 2 * ToolCacheBuilderGuest.verifyWait : 0)
        let prepareRun = try await detached(ToolCacheBuildRecord.prepare, as: "prepare", ToolCacheBuilderGuest.command(.prepare, name: name, pickup: pickup), ssh: ssh, limit: prepareLimit, writer: writer)
        if pickup, prepareRun.status == ToolCacheBuilderGuest.Exit.unverified.rawValue {
            throw PickupRefused(reason: Self.lastLine(prepareRun.stderr))
        }
        let prepareOutput = try checked(prepareRun, step: "prepare")
        facts.report = ToolCacheBuilderGuest.Report(stdout: prepareOutput)
        let user = facts.report.first("user")?.split(separator: " ").first.map(String.init) ?? "unknown"
        log(.info, "volume ready after \(DoctorJobs.describe(ContinuousClock.now - started)), owned by \(user) (uid \(facts.report.field("user", "uid") ?? "?")), Spotlight \(facts.report.first("spotlight") ?? "unknown")")
        if let grew = facts.report.all("disk").first(where: { $0.hasPrefix("grew ") }) {
            log(.info, "grew the builder's own disk (\(grew.dropFirst("grew ".count)))")
        }
        var stdout = prepareOutput
        let tools = prepared.plan.tools
        let pythonAgain = kept["python"] == nil
        let again = tools.indices.filter { kept["tool \($0 + 1)"] == nil || (tools[$0].tool == .python && pythonAgain) }
        if pickup, !again.isEmpty {
            let run = try await detached("cleanup", as: "cleanup", ToolCacheBuilderGuest.command(.cleanup, name: name, lines: again.map { $0 + 1 }), ssh: ssh, limit: limits.guestStep, writer: writer)
            for entry in ToolCacheBuilderGuest.Report(stdout: try checked(run, step: "cleanup")).all("cleaned") {
                log(.info, "removed what the stopped build left of \(entry) before it installs again")
            }
        }
        for (index, tool) in tools.enumerated() {
            let key = "tool \(index + 1)"
            if !again.contains(index), let report = kept[key] {
                stdout += report
                continue
            }
            let step = "install \(tool.tool.title) \(tool.version)"
            let output = try checked(try await detached(key, as: step, ToolCacheBuilderGuest.command(.tool, name: name, line: index + 1), ssh: ssh, limit: limits.tool, writer: writer), step: step)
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
        if tools.contains(where: { $0.tool == .python }) {
            if !pythonAgain, let report = kept["python"] {
                stdout += report
            } else {
                let output = try checked(try await detached("python", as: "python", ToolCacheBuilderGuest.command(.python, name: name), ssh: ssh, limit: limits.guestStep, writer: writer), step: "python")
                stdout += output
                for line in ToolCacheBuilderGuest.Report(stdout: output).all("python") {
                    let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
                    log(.info, "Python \(parts.first ?? "?") runs from the volume (\(parts.count > 3 ? parts[3] : "?"))")
                }
            }
        }
        if let script = target.spec.script {
            let scriptStarted = ContinuousClock.now
            // The script has no limit of its own beyond what is left of buildTimeout.
            let run = try await detached("script", as: "script", ToolCacheBuilderGuest.userScript(script, name: name), ssh: ssh, limit: target.spec.buildTimeout, writer: writer)
            guard run.status == 0 else {
                let last = Self.lastLine(run.stderr)
                throw ToolCacheBuildFailure(step: "script", reason: "the script exited with \(run.status)" + (last.isEmpty ? "" : " (\(last))"))
            }
            if run.ownGroup, let pid = run.pid {
                _ = try await repeated(ToolCacheBuilderGuest.stopGroupScript(pid: pid), ssh: ssh, step: "script")
            }
            log(.info, "script finished (\(DoctorJobs.describe(ContinuousClock.now - scriptStarted)))")
        }
        if let report = kept["actions"] {
            stdout += report
        } else {
            let actions = try checked(try await detached("actions", as: "actions", ToolCacheBuilderGuest.command(.actions, name: name, lists: prepared.lists), ssh: ssh, limit: limits.guestStep, writer: writer), step: "actions")
            stdout += actions
            let actionReport = ToolCacheBuilderGuest.Report(stdout: actions)
            log(.info, "action archives: \(actionReport.field("actions", "repositories") ?? "0") repositories, \(actionReport.field("actions", "archives") ?? "0") archives")
        }
        stdout += try checked(try await detached("finish", as: "finish", ToolCacheBuilderGuest.command(.finish, name: name), ssh: ssh, limit: limits.guestStep, writer: writer), step: "finish")
        facts.report = ToolCacheBuilderGuest.Report(stdout: stdout)
        return facts
    }

    private func checked(_ run: StepRun, step: String) throws -> String {
        guard run.status == 0 else {
            throw ToolCacheBuildFailure(step: step, reason: ToolCacheBuilderGuest.reason(exitCode: run.status, stderr: run.stderr))
        }
        return run.stdout
    }

    // One step, started detached in the builder in a process group of its own and polled until it leaves its exit
    // status, so that the end of an SSH session never ends it. key names it in the build record, name in attempt.json
    // and in a failure.
    private func detached(_ key: String, as name: String, _ text: String, ssh: SSHClient, limit: TimeInterval, writer: ToolCacheBuildRecordWriter) async throws -> StepRun {
        await step(name)
        let limits = environment.limits
        let id = key.replacingOccurrences(of: " ", with: "-")
        let started = environment.clock()
        try note { try writer.update { $0.stepRunning = key } }
        var ownGroup = true
        let pid: Int32?
        do {
            let result = try await repeated(ToolCacheBuilderGuest.startScript(id: id, text: text), ssh: ssh, step: name)
            pid = Int32(Self.lastLine(result))
        } catch let ProcessRunnerError.failed(exitCode, stdout, _, _) where exitCode == ToolCacheBuilderGuest.noGroupExit {
            pid = Int32(Self.lastLine(stdout))
            ownGroup = false
            logger.warning("tool cache build of \(target.spec.name): step \(key) did not get a process group of its own, so this build cannot be suspended until it ends")
        } catch let ProcessRunnerError.failed(exitCode, _, stderr, _) where exitCode == ToolCacheBuilderGuest.startWriteExit {
            throw ToolCacheBuildFailure(step: name, reason: "cannot write the step into the builder's own disk (\(Self.lastLine(stderr)))")
        } catch {
            throw stepFailure(error, step: name)
        }
        try note { try writer.update { $0.stepPid = pid; $0.stepOwnGroup = ownGroup } }
        var unanswered = 0
        let status: Int32
        while true {
            guard environment.clock() - started < .seconds(limit) else {
                throw ToolCacheBuildFailure(step: name, reason: "did not finish within \(DoctorJobs.describe(.seconds(limit)))")
            }
            try await Task.sleep(for: .seconds(limits.poll))
            let answer: String
            do {
                answer = Self.lastLine(try await command(ToolCacheBuilderGuest.pollScript(id: id), ssh: ssh))
                unanswered = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unanswered += 1
                guard unanswered < limits.pollFailures else {
                    throw ToolCacheBuildFailure(step: name, reason: "SSH to the builder did not answer \(unanswered) polls in a row (\(error.localizedDescription))")
                }
                continue
            }
            if answer == "running" {
                continue
            }
            if answer.hasPrefix("done "), let code = Int32(answer.dropFirst("done ".count)) {
                status = code
                break
            }
            throw ToolCacheBuildFailure(step: name, reason: answer == "lost" ? "the step ended without leaving its exit status" : "the poll of the step printed \(answer)")
        }
        let stdout: String
        let stderr: String
        do {
            stdout = try await repeated(ToolCacheBuilderGuest.outputScript(id: id), ssh: ssh, step: name)
            stderr = status == 0 ? "" : try await repeated(ToolCacheBuilderGuest.errorScript(id: id), ssh: ssh, step: name)
        } catch {
            throw stepFailure(error, step: name)
        }
        let seconds = Int((environment.clock() - started).components.seconds)
        try note {
            try writer.update { record in
                record.stepRunning = nil
                record.stepPid = nil
                record.stepOwnGroup = nil
                if status == 0 {
                    // The cleanup only clears what a stopped build left, so it is no step of the build.
                    if key != "cleanup", !record.stepsDone.contains(key) {
                        record.stepsDone.append(key)
                    }
                    record.stepSeconds[key] = seconds
                    record.stepReports[key] = ToolCacheBuilderGuest.Report.lines(of: stdout)
                }
            }
        }
        return StepRun(stdout: stdout, stderr: stderr, status: status, pid: pid, ownGroup: ownGroup)
    }

    private func command(_ script: String, ssh: SSHClient) async throws -> String {
        try await runWithTimeout(environment.limits.command) {
            try await ssh.exec(command: script)?.stdout ?? ""
        }
    }

    // A command that is safe to send again, sent until SSH answers, as often in a row as polls may go unanswered.
    private func repeated(_ script: String, ssh: SSHClient, step: String) async throws -> String {
        let limits = environment.limits
        var unanswered = 0
        while true {
            do {
                return try await command(script, ssh: ssh)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error where Self.unanswered(error) {
                unanswered += 1
                guard unanswered < limits.pollFailures else {
                    throw ToolCacheBuildFailure(step: step, reason: "SSH to the builder did not answer \(unanswered) times in a row (\(error.localizedDescription))")
                }
                try await Task.sleep(for: .seconds(limits.poll))
            }
        }
    }

    private static func unanswered(_ error: Error) -> Bool {
        if case ProcessRunnerError.failed(let exitCode, _, _, _) = error {
            return exitCode == 255
        }
        return error is TimeoutError
    }

    private func stepFailure(_ error: Error, step: String) -> Error {
        switch error {
        case is CancellationError:
            return CancellationError()
        case is ToolCacheBuildFailure:
            return error
        case ProcessRunnerError.failed(let exitCode, _, let stderr, _):
            return ToolCacheBuildFailure(step: step, reason: ToolCacheBuilderGuest.reason(exitCode: exitCode, stderr: stderr))
        case let timeout as TimeoutError:
            return ToolCacheBuildFailure(step: step, reason: "SSH to the builder did not answer within \(DoctorJobs.describe(.seconds(timeout.seconds)))")
        default:
            return ToolCacheBuildFailure(step: step, reason: error.localizedDescription)
        }
    }

    static func lastLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        seconds(ContinuousClock.now - start)
    }

    static func seconds(_ elapsed: Duration) -> Double {
        Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private func makeLock(
        _ prepared: ToolCachePrepared, facts: ToolCacheBuilderGuest.Report, base: Config.RunnerConfig, identity: ToolCacheLock.Image, now: Date,
        record: ToolCacheBuildRecord?, runningSeconds: Double
    ) -> ToolCacheLock {
        let plan = prepared.plan
        var skipped = plan.skipped
        var tools: [ToolCacheLock.Tool] = []
        let skippedRuby = facts.all("skipped")
        let rubyNeeds = facts.all("needs")
        for (index, tool) in plan.tools.enumerated() {
            let name = "Ruby \(tool.version)"
            if tool.tool == .ruby, let line = skippedRuby.first(where: { $0.hasPrefix(name + " ") }) {
                skipped.append(.init(what: name, reason: String(line.dropFirst(name.count + 1))))
                continue
            }
            let homebrew = tool.tool == .ruby ? rubyNeeds.first { $0 == name || $0.hasPrefix(name + " ") }.map { $0.split(separator: " ").dropFirst(2).map(String.init) } : nil
            let file = prepared.verified[tool.url]
            tools.append(.init(
                tool: tool.tool, version: tool.version, pattern: tool.pattern, from: tool.from, url: tool.url, bytes: file?.bytes ?? 0, sha256: file?.sha256 ?? "",
                digestChecked: file?.digestChecked ?? false, homebrew: homebrew, minimumOS: tool.minimumOS, calledForBy: tool.calledForBy,
                seconds: record?.stepSeconds["tool \(index + 1)"]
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
            toolCache: tools.map { .init(entry: "\($0.tool.folder)/\($0.version)/\(ToolCacheBuildSpec.architecture)", minimumOS: $0.minimumOS, madeBy: "tools") },
            startedAt: record?.startedAt ?? prepared.startedAt,
            downloadSeconds: record?.downloadSeconds ?? prepared.downloadSeconds,
            runningSeconds: runningSeconds,
            suspendedSeconds: record?.suspendedSeconds ?? 0,
            suspends: record?.suspends ?? 0,
            addressChanges: record?.addressChanges ?? 0,
            buildTimeout: record?.buildTimeout ?? Int(target.spec.buildTimeout)
        )
    }
}

// The step a build is at, which the line of a build that passes its limit names.
private final class CurrentStep: Sendable {
    private let value = Mutex("free space")

    var name: String {
        value.withLock { $0 }
    }

    func set(_ name: String) {
        value.withLock { $0 = name }
    }
}

private extension ToolCacheDownloads.Item {
    func expectedBytes(_ plan: ToolCachePlan) -> Int64? {
        plan.tools.first { $0.url == url }?.bytes ?? (plan.release?.url == url ? plan.release?.bytes : nil)
    }
}
