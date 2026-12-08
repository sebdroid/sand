import Darwin
import Foundation
import Synchronization

// One image sand builds, with every VM that clones it agreeing on what goes on it.
struct ToolCacheBuildTarget: Sendable {
    let spec: ToolCacheBuildSpec
    // The GitHub hosts of the runners that use the image, in config order, for actions.add.
    var actionHosts: [ToolCacheActionHost] = []
    // The images of every served VM of the image's platform that takes the cache, in config order: on macOS their
    // macOS versions decide what the image holds, and the builder boots from one of them.
    var sources: [Config.VMSource] = []
    // Of those, the images only warm runners serve, whose first boot finds out their facts without a facts boot.
    var warmSources: Set<String> = []
    // The images that take the cache only as the implicit github, which goes only to an image that can grow its disk.
    var implicitSources: Set<String> = []
    // host.caches.runner, whose runner archive holds the Node a cache's steps run on.
    var runnerCacheFolder = Config.expandPath(HostConfig.Caches.defaultRunner)

    var image: String {
        spec.image
    }

    var files: ToolCacheFiles {
        ToolCacheFiles(image: spec.image)
    }

    var builderVM: String {
        ToolCacheBuildSpec.builderVM(image: spec.image)
    }

    var sealerVM: String {
        ToolCacheBuildSpec.sealerVM(builder: builderVM)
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

// A build sand stopped part way itself, after a suspend or a resume that failed, or for a step that could not be paused
// safely: its record and half-built image stay for the pick-up, and it counts as no failure. line, when set, is the one
// line that says why.
struct ToolCacheBuildStopped: Error, Equatable {
    let reason: String
    var line: String? = nil
    var level: LogLevel = .warning
    // What the operator can do about a stop that may come again at every build, which sand doctor repeats.
    var hint: String? = nil
}

struct ToolCacheBuildFailure: Error, Equatable, LocalizedError {
    let step: String
    let reason: String
    var hint: String? = nil
    var retryAfter: Date? = nil
    var keepsBuild = false

    var errorDescription: String? {
        "\(step): \(reason)"
    }

    // A build still waiting for an image's macOS version has not failed, so it is not said to.
    static func failed(_ step: String) -> String {
        step == "facts" ? "could not start yet" : "failed \(phrase(step))"
    }

    // Where a build failed or was stopped, in words a reader knows rather than the step names an attempt file keeps.
    static func phrase(_ step: String) -> String {
        if step.hasPrefix("sealer ") {
            return phrase(String(step.dropFirst("sealer ".count))).replacingOccurrences(of: "the builder", with: "the sealing builder")
        }
        if step.hasPrefix("install ") {
            return "while installing \(step.dropFirst("install ".count))"
        }
        if step.hasPrefix("download ") {
            return "while downloading \(step.dropFirst("download ".count))"
        }
        return switch step {
        case "facts":
            "while waiting for the macOS version of an image"
        case "guard":
            "before it started"
        case "resolve":
            "while finding what to install"
        case "refresh check":
            "in its refresh check"
        case "free space":
            "in its free space check"
        case "download":
            "while downloading"
        case "share":
            "while making the folder it shares with the builder"
        case "empty image":
            "while making the empty image"
        case "pull":
            "while pulling the builder's image"
        case "clone":
            "while cloning the builder"
        case "boot":
            "while booting the builder"
        case "prepare":
            "while preparing the builder"
        case "cleanup":
            "while removing what a stopped build left"
        case "python":
            "while setting up Python on the volume"
        case "steps":
            "in its steps"
        case "script":
            "in its script"
        case "actions":
            "while adding the action archives"
        case "checks":
            "in the checks of the finished volume"
        case "finish":
            "while finishing the volume"
        case "shutdown":
            "while shutting the builder down"
        case "seal":
            "while sealing the image"
        case "rename":
            "while putting the new image in place"
        case "record":
            "while writing its build record"
        case "suspended":
            "while it was suspended"
        case "resume":
            "while resuming the builder"
        case "build":
            "while building"
        default:
            "at its \(step) step"
        }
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
    // How long a drain to stop waits for the build under way to be suspended before it stops it part way instead.
    var drainSuspend: TimeInterval = 180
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
    var sandVersion: String = ImageFactsStore.runningSandVersion
    var now: @Sendable () -> Date = { Date() }
    // What a step's limit is counted on.
    var clock: @Sendable () -> ContinuousClock.Instant = { .now }
    // What sand knows of each served image, of which a build needs the macOS versions.
    var facts: ImageFactsStore? = nil
    // sand run's: what a build needs to be suspended for a job. sand prepare never suspends a builder.
    var suspension: ToolCacheSuspension.Setup? = nil
    var readMinimum: @Sendable (_ path: String, _ tool: ToolCacheBuildSpec.Tool) throws -> String = ToolCacheBuildEnvironment.machOMinimum
    // The runner of the builder's platform in host.caches.runner, whose bundled Node runs a cache's steps.
    var runner: @Sendable (_ folder: String, _ platform: ToolCachePlatform) async throws -> ToolCacheRunnerTree = { try await ToolCacheRunnerTree.verified(folder: $0, for: $1) }
    let logger: Logger

    static func machOMinimum(_ path: String, _ tool: ToolCacheBuildSpec.Tool) throws -> String {
        guard let binary = MachOMinimum.binary(of: tool) else {
            throw MachOMinimum.Failure(reason: "\(tool.title) has no main binary to read")
        }
        return try MachOMinimum.read(archive: URL(fileURLWithPath: path), binary: binary)
    }

    static func freeBytes(_ url: URL) -> Int64? {
        freeBytes(url, reading: SystemDiskReading())
    }

    // The figure `df` shows, which the host limits read too. The figure for important usage read 0 on a Mac
    // nobody was logged in to.
    static func freeBytes(_ url: URL, reading: DiskReading) -> Int64? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
        }
        return reading.freeBytes(at: folder).map(Int64.init)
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

// Everything a build needs from the host, made before it takes a place: the plan, the checked downloads and the folder
// the builder reads them from.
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
    let shareCheck: String
    // The macOS major a macOS image is built on; nil for Linux, whose builder is any served image of its Ubuntu.
    let baseMajor: Int?
    let startedAt: Date
    let downloadSeconds: Double
    var steps: ToolCachePreparedSteps? = nil
}

struct ToolCacheBuildCycle: Sendable {
    let target: ToolCacheBuildTarget
    let environment: ToolCacheBuildEnvironment
    // Called as each step starts, so attempt.json says where a build was.
    var step: @Sendable (String) async -> Void = { _ in }
    // Called just before the image is renamed into place, with the inode the lock file records.
    var renaming: @Sendable (String, UInt64) async throws -> Void = { _, _ in }
    // How the placer asks a build of sand run to give its place to a job.
    var control: ToolCacheSuspendControl? = nil
    // The download URLs the cache's other images have ready, or nil while one of them downloads into the folder they
    // share.
    var otherDownloads: @Sendable () async -> Set<String>? = { [] }
    private let scopes = ScopeWarning()

    private var logger: Logger {
        environment.logger
    }

    private func log(_ level: LogLevel, _ line: String) {
        logger.log(level, "tool cache build: \(line)")
    }

    // The token goes into builders only with a cache's steps, so only then do its scopes matter.
    private var fetcher: ToolCacheFetcher {
        let scopes = scopes
        let logger = logger
        let warns = !target.spec.steps.isEmpty
        return ToolCacheFetcher(http: environment.http, apiRoots: target.actionHosts.map(\.apiRoot), tokenScopes: { header in
            let listed = header.trimmingCharacters(in: .whitespaces)
            if warns, scopes.first(), !listed.isEmpty {
                logger.warning("host.caches.dotComTokenPath: the token has the scopes \(listed); steps get it inside builder VMs, so use a fine-grained token with no permissions")
            }
        })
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
        let platform = target.spec.platform
        let macOS = platform == .macOS
        let majors = macOS ? target.servedMajors(facts: environment.facts, detector: environment.guestDetector, recorded: previous?.majors ?? []) : []
        var baseMajor: Int?
        if macOS {
            guard let newest = majors.max(), let oldest = majors.min() else {
                throw ToolCacheBuildFailure(step: "facts", reason: "sand has not read the macOS version of any served image that takes \(target.spec.name) yet; it reads it the first time a VM boots from one, and sand run then builds this cache when the Mac is idle, so nothing needs fixing")
            }
            baseMajor = target.spec.buildsOnNewest ? newest : oldest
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
        log(.info, Self.downloadLine(pending.map { $0.expectedBytes(plan) }, kept: items.count - pending.count))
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
        for tool in plan.tools where macOS && minimums[ToolCachePlan.minimumKey(tool.tool, tool.version)] == nil && tool.tool != .python {
            guard let file = verified[tool.url] else {
                continue
            }
            do {
                minimums[ToolCachePlan.minimumKey(tool.tool, tool.version)] = try environment.readMinimum(file.path, tool.tool)
            } catch {
                log(.warning, "cannot read the minimum macOS of \(tool.tool.title) \(tool.version) (\(error.localizedDescription)); every guest links it")
            }
        }
        for line in macOS ? plan.applyMinimums(minimums) : [] {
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
        for found in plan.steps {
            archives["\(found.folder)/\(found.sha).tar.gz"] = verified[found.url]?.sha256
        }
        let steps = try await prepareSteps(plan, verified: verified, previous: previous, hasToken: dotComToken != nil)
        await step("share")
        let token = Self.shareToken()
        let share = target.files.share(token)
        let shareCheck = Self.randomHex()
        let lists: ToolCacheBuilderGuest.ListSums
        do {
            lists = try writeShare(share, plan: plan, verified: verified, archives: archives, steps: steps, shareCheck: shareCheck)
        } catch {
            try? FileManager.default.removeItem(at: share)
            throw ToolCacheBuildFailure(step: "share", reason: "cannot make \(share.path): \(fileErrorReason(error))")
        }
        let stepsText = plan.steps.map { "; step \($0.number) \($0.uses) (\($0.sha.prefix(7)))" }.joined()
        let planned = baseMajor == nil ? "plan for \(platform.title)\(plan.toolset.map { " (\($0))" } ?? "")" : "plan for macOS \(Self.majorsText(majors))"
        let builtOn = baseMajor.map { "; built on macOS \($0)" } ?? ""
        log(.info, "\(planned): \(plan.toolSummary); action archives \(plan.release?.tag ?? "none")\(plan.added.map { "; added \($0.action) (\($0.sha.prefix(7)))" }.joined())\(stepsText)\(builtOn)")
        return ToolCachePrepared(
            target: target, plan: plan, contentKey: contentKey, token: token, share: share, items: items, verified: verified, archives: archives, lists: lists,
            shareCheck: shareCheck, baseMajor: baseMajor, startedAt: startedAt, downloadSeconds: Self.seconds(since: hostStarted), steps: steps
        )
    }

    // Each step's action file, read from its checked archive on the Mac, so a step that cannot run is refused before
    // the build takes any place. A tag that moved since the last build is said before the build runs the new commit.
    private func prepareSteps(_ plan: ToolCachePlan, verified: [String: ToolCacheDownloads.Verified], previous: ToolCacheLock?, hasToken: Bool) async throws -> ToolCachePreparedSteps? {
        guard !plan.steps.isEmpty else {
            return nil
        }
        let name = target.spec.name
        for found in plan.steps {
            if let old = previous?.steps?.first(where: { $0.number == found.number && $0.uses == found.uses }), old.sha != found.sha {
                log(.info, "toolCaches.\(name) step \(found.number): \(found.uses) now points at \(found.sha) (was \(old.sha)); rebuilding with the new commit. Pin a 40-hex sha to keep it fixed.")
            }
        }
        let runner: ToolCacheRunnerTree
        do {
            runner = try await environment.runner(target.runnerCacheFolder, target.spec.platform)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolCacheBuildFailure(step: "steps", reason: "cannot get the runner whose Node runs the steps of \(name): \(error.localizedDescription)")
        }
        var steps: [ToolCachePreparedSteps.Step] = []
        for found in plan.steps {
            let written = target.spec.steps[found.number - 1]
            guard let file = verified[found.url] else {
                throw ToolCacheBuildFailure(step: "steps", reason: "toolCaches.\(name) step \(found.number): \(found.uses) was not downloaded")
            }
            let action: ToolCacheActionFile
            let check: ToolCacheStepCheck
            do {
                action = try ToolCacheActionFile.parse(ToolCacheActionFile.read(archive: URL(fileURLWithPath: file.path), path: found.path))
                check = try ToolCacheStepCheck.check(
                    cache: name, number: found.number, uses: found.uses, action: action, with: written.with, bundled: runner.bundled, runner: runner.version, hasToken: hasToken
                )
            } catch let refusal as ToolCacheStepCheck.Refusal {
                throw ToolCacheBuildFailure(step: "steps", reason: refusal.message)
            } catch {
                throw ToolCacheBuildFailure(step: "steps", reason: "toolCaches.\(name) step \(found.number): \(found.uses) cannot be used: \(error.localizedDescription)")
            }
            for note in check.notes {
                log(.warning, note)
            }
            steps.append(.init(resolved: found, repository: written.action.repository, ref: written.action.ref, action: action, check: check, archiveSHA256: file.sha256))
        }
        return ToolCachePreparedSteps(steps: steps, runner: runner)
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
        for found in plan.steps where !items.contains(where: { $0.url == found.url }) {
            items.append(.init(url: found.url, fileName: "\(found.folder)-\(found.sha).tar.gz", digest: nil, tokenRoot: found.host, maxBytes: ToolCacheDownloads.actionLimit))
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

    static func shareToken() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    }

    static func randomHex() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // Besides the downloads: plan.tsv and actions.tsv say what to install, archives.sha256 what the archive folder must
    // hold, files.sha256 every file of the share, which the builder checks its copy against, and share-check the value a
    // resumed builder must read in the share. The share of a sealing builder, given the paths the steps asked for as
    // candidates, holds only what the archive step and the checks read.
    private func writeShare(
        _ share: URL, plan: ToolCachePlan, verified: [String: ToolCacheDownloads.Verified], archives: [String: String], steps: ToolCachePreparedSteps?,
        shareCheck: String, candidates: [String]? = nil
    ) throws -> ToolCacheBuilderGuest.ListSums {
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
        for tool in plan.tools where candidates == nil {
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
        for found in plan.steps {
            let name = "actions/\(found.folder)-\(found.sha).tar.gz"
            guard files[name] == nil, let file = verified[found.url] else {
                continue
            }
            try place(file, name)
            actions.append("add\t\(found.folder)\t\(found.sha)\t\(name)")
        }
        if let steps {
            let folder = ToolCacheStepsDriver.folder
            try manager.createDirectory(at: share.appendingPathComponent(folder), withIntermediateDirectories: false)
            for node in Set(steps.steps.map(\.action.using)) {
                let destination = share.appendingPathComponent("\(folder)/node/\(node)/node")
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try steps.runner.copyNode(node, destination)
                files["\(folder)/node/\(node)/node"] = try RunnerCache.sha256(ofFileAt: destination.path)
            }
            try write([steps.driverNode], "\(folder)/node.txt")
            try write([ToolCacheStepsDriver.source], "\(folder)/\(ToolCacheStepsDriver.fileName)")
            let input = String(decoding: ToolCacheBuildSpec.canonicalJSON(steps.driverInput(env: target.spec.env, platform: target.spec.platform, cache: target.spec.name)), as: UTF8.self)
            try write([input], "\(folder)/\(ToolCacheStepsDriver.inputName)")
        }
        try write(Self.checksLines(target.spec), ToolCacheBuilderGuest.checksList)
        if let candidates {
            try write(candidates, ToolCacheBuilderGuest.candidatesList)
        } else {
            try write(planLines, "plan.tsv")
        }
        try write(actions, ToolCacheBuilderGuest.actionsList)
        try write(Self.sumLines(archives), ToolCacheBuilderGuest.archivesList)
        try write([shareCheck], ToolCacheBuilderGuest.shareCheck)
        let sums = Data(Self.sumLines(files).map { $0 + "\n" }.joined().utf8)
        try sums.write(to: share.appendingPathComponent(ToolCacheBuilderGuest.filesList))
        return .init(actions: files[ToolCacheBuilderGuest.actionsList] ?? "", archives: files[ToolCacheBuilderGuest.archivesList] ?? "", files: ToolCacheBuildSpec.sha256Hex(sums))
    }

    // Each command and ${volume} env value, as an id, its path after ${volume} in base64, and whether to list the
    // executables in it.
    static func checksLines(_ spec: ToolCacheBuildSpec) -> [String] {
        func line(_ id: String, _ value: String) -> String {
            let rest = String(value.dropFirst(ToolCacheEnvNames.volume.count))
            return "\(id) \(Data((rest.isEmpty ? "/" : rest).utf8).base64EncodedString()) 0"
        }
        let commands = spec.commands.keys.sorted().compactMap { name in
            spec.commands[name].flatMap { $0.hasPrefix(ToolCacheEnvNames.volume) ? line("command.\(name)", $0) : nil }
        }
        let env = spec.env.keys.sorted().compactMap { name in
            spec.env[name].flatMap { $0.hasPrefix(ToolCacheEnvNames.volume) ? line("env.\(name)", $0) : nil }
        }
        return commands + env
    }

    // Each absolute path the steps asked for, as an id, the path on the volume in base64, and whether to list the
    // executables in it. The report comes from the builder the steps ran in, so an id that could break the line is left
    // out.
    static func candidateLines(_ report: ToolCacheStepReport?, onVolume: (String) -> String = { $0 }) -> [String] {
        (report?.candidates ?? []).compactMap { candidate in
            guard !candidate.id.isEmpty, candidate.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), candidate.value.hasPrefix("/"),
                  ["env", "path"].contains(candidate.kind) else {
                return nil
            }
            return "\(candidate.id) \(Data(onVolume(candidate.value).utf8).base64EncodedString()) \(candidate.kind == "path" ? 1 : 0)"
        }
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

    // A size not known before the download counts toward the space check as limits.unknownSize, which is no size to show.
    static func downloadLine(_ sizes: [Int64?], kept: Int) -> String {
        let known = sizes.compactMap { $0 }
        let unknown = sizes.count - known.count
        let total = gigabytes(known.reduce(0, +))
        let size = unknown == 0 ? total : known.isEmpty ? "\(unknown == 1 ? "size" : "sizes") not known yet" : "\(total) and \(unknown) not known yet"
        return "downloading \(sizes.count) \(sizes.count == 1 ? "file" : "files") (\(size)), \(kept) already on disk"
    }

    static func used(_ lock: ToolCacheLock) -> String {
        gigabytes(lock.sizes?.usedBytes ?? 0)
    }

    static func majorsText(_ majors: [Int]) -> String {
        let words = majors.map(String.init)
        return words.count > 1 ? words.dropLast().joined(separator: ", ") + " and " + words.last! : words.joined()
    }

    // MARK: In the slot

    struct GuestFacts: Sendable {
        var report = ToolCacheBuilderGuest.Report(stdout: "")
        var steps: ToolCacheStepReport?
        var checks = ToolCacheChecks()
        // What the steps that fill the image printed for the lock file, and the token the setup steps were given,
        // which the scan at the end looks for.
        var stdout = ""
        var delivered: String?
    }

    // The build cannot go on from what it has, such as a half-built image a fresh builder found damaged, and starts again
    // from an empty image, keeping the downloads.
    private struct StartAgain: Error {
        let line: String
    }

    private struct StepRun: Sendable {
        let stdout: String
        let stderr: String
        let status: Int32
        let pid: Int32?
        let ownGroup: Bool
        // The builder was suspended and resumed while the step ran.
        let paused: Bool
    }

    // The steps that run what the operator named, which may be downloading: a download does not survive a pause.
    static let networkSteps: Set<String> = ["steps", "script"]
    // How long a request waits for a moment when such a step holds no connection before the build is stopped part way.
    static let quietWindow: Duration = .seconds(60)

    // H6 to H13. A failure leaves no builder VM, no new image, no build record and no share, and the image in place
    // stays as it was. A stop leaves the new image and its record, from which the next build picks it up, and a
    // builder that is suspended stays so, with its share, for the next start to resume.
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
        defer {
            control?.end()
        }
        control?.countRunning { writer.runningSeconds }
        do {
            let lock = try await withinLimit(limit, writer: writer, step: { current.name }) { [cycle] in
                let pickup = cycle.pickable(prepared)
                do {
                    return try await cycle.run(prepared, base: base, slot: slot, coordinator: coordinator, writer: writer, pickup: pickup)
                } catch let again as StartAgain {
                    logger.warning("\(again.line)")
                    await coordinator.cleanup(reason: "tool cache build starts again from an empty image")
                    let share = writer.record?.share
                    cycle.discard(writer)
                    if let share, share != prepared.share.path, cycle.ownShare(share) {
                        try? FileManager.default.removeItem(atPath: share)
                    }
                    return try await cycle.run(prepared, base: base, slot: slot, coordinator: coordinator, writer: writer, pickup: nil)
                }
            }
            let running = DoctorJobs.describe(.seconds(Int(lock.runningSeconds ?? 0)))
            log(.info, "downloads took \(DoctorJobs.describe(.seconds(Int(lock.downloadSeconds ?? 0)))) before the build took its place")
            log(.info, "done in \(running) of its \(limitText) limit: \(name) \(files.stem) (\(Self.used(lock)) used); VMs that boot from now on get it")
            if lock.sizes?.volume == nil {
                log(.debug, "the finish step reported no space used on the volume, so that figure counts only hostedtoolcache, Library and actionarchivecache")
            }
            if (lock.runningSeconds ?? 0) > limit * 0.75 {
                logger.warning("tool cache build of \(name) took \(running) of its \(limitText) limit; raise toolCaches.\(name).buildTimeout before a slower build reaches it")
            }
            return lock
        } catch {
            let record = writer.record
            let suspended = record?.suspended == true
            await coordinator.cleanup(reason: "tool cache build stopped")
            removeShares(prepared, record: record, keep: suspended ? record?.share : nil)
            if let stopped = error as? ToolCacheBuildStopped {
                try? writer.update { _ in }
                if let line = stopped.line {
                    logger.log(stopped.level, "\(line)")
                } else if !suspended {
                    log(.info, "stopped part way at \(record?.stepRunning ?? "a step boundary"); \(record?.newImage ?? "its image") and its build record stay, so the next build picks it up")
                }
                throw error
            }
            if error is CancellationError || Task.isCancelled {
                if let record {
                    try? writer.update { _ in }
                    if suspended {
                        log(.info, "stopped while its builder is suspended; \(record.builderVM) stays suspended with \(record.newImage) and its build record, so the next start resumes it")
                    } else {
                        log(.info, "stopped part way at \(record.stepRunning ?? "a step boundary"); \(record.newImage) and its build record stay, so the next build picks it up")
                    }
                } else {
                    unlink(files.newImage(prepared.token))
                }
                throw CancellationError()
            }
            if let failure = error as? ToolCacheBuildFailure, failure.keepsBuild, let record, record.sealerVM != nil,
               let stamp = ToolCacheDisk.stamp(of: record.newImage) {
                try? writer.update { $0.sealImage = stamp }
                log(.info, "\(record.newImage) and its build record stay, so the next try seals it in a fresh builder without running \(target.spec.operatorSteps) again")
                throw error
            }
            discard(writer)
            unlink(files.newImage(prepared.token))
            throw error
        }
    }

    // The build's share, and the one a builder resumed from an earlier sand mounted, unless a suspended builder still
    // has it mounted.
    private func removeShares(_ prepared: ToolCachePrepared, record: ToolCacheBuildRecord?, keep: String?) {
        for share in Set([prepared.share.path, record?.share].compactMap { $0 }) where share != keep {
            guard share == prepared.share.path || ownShare(share) else {
                continue
            }
            try? FileManager.default.removeItem(atPath: share)
        }
    }

    private func ownShare(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().standardizedFileURL == target.files.folder.standardizedFileURL && target.files.isShare(url.lastPathComponent)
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
    // since. A cache with steps or a script starts again from an empty image, unless its builder is suspended and so
    // never stopped, or the builder that ran them had ended and only the sealing is left.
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
        } else if let halfWritten = target.spec.halfWritten, !record.suspended, record.sealerVM == nil {
            reason = halfWritten
        } else if !ownImage || !FileManager.default.fileExists(atPath: record.newImage) {
            reason = "its image is gone"
        } else if let kept = record.sealImage, ToolCacheDisk.stamp(of: record.newImage) != kept {
            reason = "its image changed after its sealing builder did not start"
        } else {
            return record
        }
        startAgain(record, reason: reason, ownImage: ownImage)
        return nil
    }

    private func startAgain(_ record: ToolCacheBuildRecord, reason: String, ownImage: Bool = true) {
        log(.info, "the build stopped part way at \(record.stepRunning ?? "a step boundary") starts again from an empty image: \(reason); the downloads stay")
        if ownImage {
            unlink(record.newImage)
        }
        if let share = record.share, ownShare(share) {
            try? FileManager.default.removeItem(atPath: share)
        }
        ToolCacheBuildRecord.remove(target.files.buildRecord)
    }

    // Whether a builder an earlier sand left suspended is resumed, or its saved state discarded and the build picked up
    // from its record on a fresh boot, which costs one rerun of the step it was at.
    private func resumable(_ record: ToolCacheBuildRecord, key: ToolCacheSuspension.Key?) async -> Bool {
        let name = target.spec.name
        guard let key, environment.suspension != nil, record.share.map({ FileManager.default.fileExists(atPath: $0) }) == true, record.shareCheck != nil,
              (try? await environment.tart.status(name: record.builderVM)) == .suspended else {
            return false
        }
        if record.stepRunning != nil, !ToolCacheSuspension.Scripts.stoppable(record.stepPid) {
            logger.info("tool cache build of \(name): its build record names no process group sand can continue, so sand discards its suspended state and picks the build up again from its record")
            return false
        }
        if record.hostOSBuild != key.hostOSBuild {
            logger.info("tool cache build of \(name): its suspended state is from before a macOS update, so sand discards it and picks the build up again from its record")
            return false
        }
        if let at = record.suspendedAt, environment.now().timeIntervalSince(at) > ToolCacheSuspension.totalLimit {
            logger.info("tool cache build of \(name): its suspended state is more than 24 hours old, so sand discards it and picks the build up again from its record")
            return false
        }
        return true
    }

    private func run(
        _ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String, coordinator: VMShutdownCoordinator, writer: ToolCacheBuildRecordWriter,
        pickup: ToolCacheBuildRecord?
    ) async throws -> ToolCacheLock {
        let files = target.files
        let plan = prepared.plan
        var pickup = pickup
        await step("free space")
        let total = prepared.verified.values.reduce(Int64(0)) { $0 + $1.bytes }
        try checkSpace(download: 0, total: total)

        let platform = environment.guestDetector.guest(for: base.vm) ?? .macos
        let key: ToolCacheSuspension.Key? = if let suspension = environment.suspension, control != nil || pickup?.suspended == true {
            await suspension.host.key(platform: platform, softnet: base.vm.run.softnet)
        } else {
            nil
        }
        var resuming = false
        if let stopped = pickup, stopped.suspended {
            resuming = await resumable(stopped, key: key)
            if !resuming {
                if let share = stopped.share, ownShare(share) {
                    try? FileManager.default.removeItem(atPath: share)
                }
                if let halfWritten = target.spec.halfWritten {
                    startAgain(stopped, reason: halfWritten)
                    pickup = nil
                }
            }
        }

        let sealPickup = pickup?.sealerVM != nil
        let newImage: String
        var disk: ToolCacheBuilderGuest.Disk?
        if let pickup {
            newImage = pickup.newImage
            if sealPickup {
                log(.info, "picks up the build stopped part way at \(pickup.stepRunning ?? "a step boundary") on \(newImage), after the builder that ran \(target.spec.operatorSteps) ended; a fresh builder seals it without running \(target.spec.operatorSteps) again")
            } else if !resuming {
                log(.info, "picks up the build stopped part way at \(pickup.stepRunning ?? "a step boundary") on \(newImage); the \(pickup.stepsDone.filter { $0 != ToolCacheBuildRecord.prepare }.count) steps it finished stay done")
            }
        } else {
            newImage = files.newImage(prepared.token)
            await step("empty image")
            let maker = ToolCacheImageMaker(processRunner: environment.processRunner, attachment: environment.attachment, clone: environment.clone, timeout: environment.limits.diskutil)
            do {
                if target.spec.platform == .macOS {
                    switch try await maker.make(files, name: target.spec.name, at: newImage) {
                    case .template(let template):
                        log(.info, "made the empty image \(newImage) from the template \(template)")
                    case .diskutil(let seconds):
                        log(.info, "made the empty image \(newImage) (\(ToolCacheImageMaker.bytes / 1_000_000_000) GB, sparse) in \(String(format: "%.1f", seconds))s")
                    }
                } else {
                    let mark = try ToolCacheImageMaker.makeLinux(at: newImage)
                    disk = .init(uuid: UUID().uuidString.lowercased(), mark: mark, bytes: ToolCacheImageMaker.linuxBytes)
                    log(.info, "made the empty image \(newImage) (\(ToolCacheImageMaker.linuxBytes / 1_073_741_824) GiB, sparse), marked for this build")
                }
            } catch let failure as ToolCacheImageMaker.Failure {
                throw ToolCacheBuildFailure(step: "empty image", reason: failure.reason, hint: failure.hint)
            }
        }
        var record = pickup ?? ToolCacheBuildRecord(
            fingerprint: target.spec.fingerprint, contentKey: prepared.contentKey, builderVM: target.builderVM, base: "", platform: target.spec.platform.stem,
            majors: plan.majors, newImage: newImage, startedAt: prepared.startedAt, downloadSeconds: 0, buildTimeout: Int(target.spec.buildTimeout)
        )
        record.downloadSeconds += prepared.downloadSeconds
        record.writer = environment.writer
        record.sealImage = nil
        if let disk {
            record.uuid = disk.uuid
            record.diskMark = disk.mark
            record.diskBytes = disk.bytes
        }
        record.base = base.vm.source.resolvedSource
        record.baseImageKey = ImageFactsStore.key(for: base.vm.source, detector: environment.guestDetector)
        record.majors = plan.majors
        if !resuming {
            record.stepRunning = nil
            record.stepPid = nil
            record.stepOwnGroup = nil
            record.guestAddress = nil
            record.suspended = false
            record.suspendedAt = nil
            record.share = prepared.share.path
            record.shareCheck = prepared.shareCheck
            record.sharePath = nil
            record.guestInterface = nil
        }
        record.buildTimeout = Int(target.spec.buildTimeout)
        record.hostOSBuild = ToolCacheDisk.systemOSBuild
        record.tartVersion = await SSHVerifyCheck.tartVersion(environment.processRunner)
        try note { try writer.begin(record) }

        var facts: GuestFacts
        if sealPickup, let pickup {
            try await keepingBuild { try await endFirstBuilder(pickup.builderVM) }
            facts = try keptFacts(prepared, writer: writer)
        } else {
            let vm = target.builderVM
            let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator)
            let blocker = suspendBlocker(base: base, key: key)
            let session: BuilderSession
            if resuming, let key, let resumed = pickup {
                session = try await resumeAfterRestart(resumed, base: base, key: key, lifecycle: lifecycle, coordinator: coordinator, writer: writer)
            } else {
                var attachments = try await clone(vm, lifecycle: lifecycle, step: "clone")
                log(.info, "builder VM \(vm) from \(base.vm.source.resolvedSource) \(slot)")
                // One share on the default tag: with two or more tags a restore fails about half the time on Tart 2.42.
                attachments.mounts = [Tart.DirectoryMount(hostPath: prepared.share.path, name: ToolCacheBuilderGuest.shareName, readOnly: true)]
                attachments.builderDisk = newImage
                attachments.suspendable = key != nil && blocker == nil
                session = try await boot(vm, base: base, lifecycle: lifecycle, coordinator: coordinator, attachments: attachments, key: key, blocker: blocker, writer: writer, step: "boot")
            }
            refreshBlocker(session, writer: writer)

            let mode: StepsMode = resuming ? .resumed : pickup != nil ? .pickup : .fresh
            let kept = mode == .fresh ? nil : writer.record?.stepReports["actions"]
            let sealsApart = target.spec.hasStepsOrScript
            facts = try await watchingSpace {
                let filled = try await guestSteps(prepared, session: session, writer: writer, mode: mode)
                return sealsApart ? filled : try await endSteps(prepared, session: session, writer: writer, facts: filled, lists: prepared.lists, keptActions: kept)
            }
            try await shutDown(session, step: "shutdown", sealerFollows: sealsApart)
            if sealsApart {
                try note {
                    try writer.update { record in
                        record.sealerVM = target.sealerVM
                        record.stepRunning = nil
                        record.stepPid = nil
                        record.stepOwnGroup = nil
                    }
                }
            }
        }
        if target.spec.hasStepsOrScript {
            facts = try await seal(prepared, base: base, slot: slot, coordinator: coordinator, writer: writer, facts: facts, pickup: sealPickup)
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
        let finished = writer.record
        let suggestions = ToolCacheSuggestions.make(
            cache: target.spec.name, env: target.spec.env, commands: target.spec.commands, mountPoint: target.spec.platform.mountPoint(for: target.spec.name),
            linux: target.spec.platform.guest == .linux, report: facts.steps, checks: facts.checks
        )
        let lock = makeLock(prepared, guest: facts, suggestions: suggestions, base: base, identity: identity, now: now, record: finished, runningSeconds: writer.runningSeconds)
        for line in suggestions.lines(cache: target.spec.name, report: facts.steps, entries: lock.toolCache ?? []) {
            log(.info, line)
        }
        for line in suggestions.problems(cache: target.spec.name, env: target.spec.env, commands: target.spec.commands) {
            log(.warning, line)
        }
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

        removeShares(prepared, record: finished, keep: nil)
        if let others = await otherDownloads() {
            ToolCacheDownloads(folder: files.downloads, fetcher: fetcher).prune(keeping: prepared.items.filter { item in
                plan.added.contains { $0.url == item.url } || plan.steps.contains { $0.url == item.url } || !item.url.contains("/tarball/")
            }, others: others.union(recordedDownloads()))
        }
        return lock
    }

    // What the lock files of the cache's other images name.
    private func recordedDownloads() -> Set<String> {
        let folder = target.files.folder
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.filter { $0.hasSuffix(".lock.json") }.map { folder.appendingPathComponent($0).path }.filter { $0 != target.files.lockFile }.flatMap { path in
            guard case .lock(let lock) = ToolCacheLock.read(path) else {
                return [String]()
            }
            return lock.tools.map(\.url) + [lock.actions.release?.url].compactMap { $0 }
        })
    }

    // MARK: Suspending for a job

    // Why a builder of this base may never be suspended in this build, or nil: suspension proven for its key, and
    // the base's facts saying its sudo works, which stopping the step and putting the guest right after a resume need.
    private func suspendBlocker(base: Config.RunnerConfig, key: ToolCacheSuspension.Key?) -> String? {
        guard control != nil, let suspension = environment.suspension, let key else {
            return "sand prepare never suspends a builder"
        }
        if let blocker = ToolCacheSuspension.blocker(suspension.store.verdict(for: key), key: key) {
            return blocker
        }
        if let refused = suspension.refusals.reason(source: base.vm.source.resolvedSource, key: key) {
            return "Tart refused to run an earlier builder of image \(base.vm.source.resolvedSource) suspendable: \(refused)"
        }
        let facts = ImageFactsStore.key(for: base.vm.source, detector: environment.guestDetector).flatMap { environment.facts?.load($0) }
        guard facts?.sudo == true else {
            return "no boot of image \(base.vm.source.resolvedSource) has shown that passwordless sudo works in it"
        }
        return nil
    }

    // What the placer reads: whether a request to suspend can be served at the next poll.
    private func refreshBlocker(_ session: BuilderSession, writer: ToolCacheBuildRecordWriter) {
        guard let control else {
            return
        }
        // A request to a sealing builder stops the build, which frees the place at once.
        if session.seals {
            control.setBlocker(nil)
            return
        }
        if let blocker = session.blocker ?? verdictBlocker(session) {
            control.setBlocker(blocker)
            control.refuseWaiting()
            return
        }
        guard let record = writer.record, record.stepsDone.contains(ToolCacheBuildRecord.prepare) else {
            control.setBlocker("its prepare step has not copied the share onto the builder's own disk yet")
            control.refuseWaiting()
            return
        }
        control.setBlocker(record.stepOwnGroup == false ? "its step \(record.stepRunning ?? "") has no process group of its own" : nil)
        control.refuseWaiting()
    }

    // The key's verdict as the store holds it now: a resume that failed or a limit refusal may have marked it
    // unavailable since the builder booted.
    private func verdictBlocker(_ session: BuilderSession) -> String? {
        guard let suspension = environment.suspension, let key = session.key else {
            return nil
        }
        return ToolCacheSuspension.blocker(suspension.store.verdict(for: key), key: key)
    }

    private func suspendTarget(_ record: ToolCacheBuildRecord, session: BuilderSession, key: ToolCacheSuspension.Key) -> ToolCacheSuspension.Builder? {
        guard let check = record.shareCheck, let address = record.guestAddress, let sharePath = record.sharePath ?? Self.defaultSharePath(key.platform) else {
            return nil
        }
        return ToolCacheSuspension.Builder(
            vm: session.vm, platform: key.platform, softnet: key.network == .softnet, ssh: session.base.vm.ssh, identity: session.ssh.identity, address: address,
            shareCheck: check, sharePath: sharePath, interface: record.guestInterface
        )
    }

    // Where a builder whose prepare step did not say has its share: macOS mounts it in one place, while a Linux builder
    // mounts it under its user's home, so one whose step did not say is not suspended.
    static func defaultSharePath(_ platform: GuestOS) -> String? {
        platform == .macos ? "/Volumes/My Shared Files" : nil
    }

    static let noSharePath = "its prepare step did not say where the builder has its share mounted"

    private func builderMb(_ base: Config.RunnerConfig) -> Int {
        if case .known(let mb, _) = environment.guestDetector.memoryMb(for: base.vm) {
            return mb
        }
        return 4_096
    }

    // At a poll, with no SSH command open: stop the step's group, suspend, free the place, wait for it to be given back,
    // and resume. Returns how long the builder was suspended, which no limit counts, or nil when it was not.
    private func serveSuspend(_ session: BuilderSession, writer: ToolCacheBuildRecordWriter, pid: Int32?, step: String, control: ToolCacheSuspendControl) async throws -> Duration? {
        let name = target.spec.name
        if session.seals {
            throw stopSealing(control, at: step)
        }
        guard let suspension = environment.suspension, let key = session.key else {
            control.answer(.refused("sand prepare never suspends a builder"))
            return nil
        }
        if let blocker = control.blocker {
            control.answer(.refused(blocker))
            return nil
        }
        if let blocker = verdictBlocker(session) {
            control.setBlocker(blocker)
            control.answer(.refused(blocker))
            return nil
        }
        if writer.record?.sharePath == nil, Self.defaultSharePath(key.platform) == nil {
            control.answer(.refused(Self.noSharePath))
            return nil
        }
        guard let pid, ToolCacheSuspension.Scripts.stoppable(pid), let record = writer.record, record.suspendable,
              let builder = suspendTarget(record, session: session, key: key) else {
            control.answer(.refused(ToolCacheSuspension.Order.noGroup))
            return nil
        }
        let memory = Int64(builderMb(session.base)) * 1_048_576
        if let free = environment.capacity(suspension.tartHome), free < memory {
            control.answer(.refused("the free disk (\(Self.gigabytes(free))) does not hold the builder's memory (\(Self.gigabytes(memory))), which a suspend writes to disk"))
            return nil
        }
        let order = ToolCacheSuspension.Order(tart: environment.tart, setup: suspension, logger: logger)
        if case .notStopped(let reason) = await order.stop(builder, pgid: pid) {
            control.answer(.refused(reason))
            return nil
        }
        if Self.networkSteps.contains(step), let held = await connectionHeld(order, builder: builder, pid: pid, step: step, session: session) {
            if let failure = await continued(order, builder: builder, pid: pid) {
                control.answer(.stopped(held.reason))
                throw ToolCacheBuildStopped(
                    reason: "the \(step) step's process group could not be continued",
                    line: "tool cache build of \(name): the \(step) step's process group could not be continued after sand read its network connections (\(failure)), so sand stops the build part way rather than leave the step stopped; the next build starts again from an empty image"
                )
            }
            guard control.refusedForNow(at: environment.clock()) >= Self.quietWindow else {
                control.answer(.notNow(held.reason))
                return nil
            }
            let window = DoctorJobs.describe(Self.quietWindow)
            control.answer(.stopped(held.reason))
            throw ToolCacheBuildStopped(
                reason: "\(held.lasting) \(window) after sand first had to refuse to suspend it",
                line: "tool cache build of \(name): \(held.lasting) \(window) after sand first had to refuse to suspend it, and a download does not survive a pause, so sand stops the build part way to free its place; the next build starts again from an empty image (\(Self.prepareHint))",
                hint: Self.prepareHint
            )
        }
        writer.pause()
        let pausedAt = environment.clock()
        do {
            _ = try await order.suspend(builder, tartRun: session.tartRun)
        } catch {
            writer.resume()
            // A stop during the suspend is a stop, not a suspend that failed.
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            let reason = (error as? ToolCacheSuspension.SuspendFailure)?.reason ?? error.localizedDescription
            suspension.store.markUnavailable(key, reason: "a suspend failed: \(reason)", now: environment.now())
            logger.warning("tool cache build of \(name): the suspend failed (\(reason)); sand stops the build part way, picks it up from its record, and suspends no more \(key.subject) on this Mac until sand, Tart or macOS changes")
            control.answer(.stopped(reason))
            throw ToolCacheBuildStopped(reason: "the suspend failed")
        }
        try note {
            try writer.update { record in
                record.suspended = true
                record.suspendedAt = environment.now()
                record.suspends += 1
                record.stepPid = pid
            }
        }
        await session.coordinator.deactivate()
        control.answer(.suspended(running: writer.runningSeconds))
        try await waitForResume(control, writer: writer, pausedAt: pausedAt, session: session)
        let pause = environment.clock() - pausedAt
        await session.coordinator.activate(name: session.vm, started: true)
        switch await order.resume(builder, start: { try session.lifecycle.startRun(name: session.vm, attachments: session.attachments) }, pgid: pid) {
        case .success(let resumed):
            session.resumed(resumed, processRunner: environment.processRunner)
            try noteResumed(resumed, writer: writer, suspended: DoctorJobs.describe(pause))
        case .failure(let failure):
            if case .limit = failure {
                await session.coordinator.deactivate()
            }
            try resumeFailed(failure, writer: writer, key: key)
        }
        writer.resume()
        refreshBlocker(session, writer: writer)
        return pause
    }

    static let prepareHint = "to build it with no job in the way, run sand prepare while sand is stopped"

    // Why the step may not be suspended now, for a refusal and for the stop after the quiet window: its stopped group
    // holds a network connection, or sand could not tell, which a broken check would make so at every request.
    private func connectionHeld(
        _ order: ToolCacheSuspension.Order, builder: ToolCacheSuspension.Builder, pid: Int32, step: String, session: BuilderSession
    ) async -> (reason: String, lasting: String)? {
        switch await order.connections(builder, pgid: pid) {
        case .none:
            return nil
        case .held:
            return ("the \(step) step holds a network connection", "the \(step) step still held a network connection")
        case .unknown(let why):
            let why = StepText.escaped(why)
            if session.firstUnreadConnections() {
                logger.warning("tool cache build of \(target.spec.name): the network connections of the \(step) step could not be read (\(why)), so it counts as holding one and is not suspended for a job")
            }
            return ("the \(step) step's network connections could not be read (\(why))", "the \(step) step's network connections still could not be read (\(why))")
        }
    }

    // A group left stopped would hold the place to the build's limit with nothing running, so the continue is sent
    // again before the build gives up. nil once it went through, else why it did not.
    private func continued(_ order: ToolCacheSuspension.Order, builder: ToolCacheSuspension.Builder, pid: Int32) async -> String? {
        var failure: String?
        for _ in 0..<Self.continueTries {
            failure = await order.proceed(builder, pgid: pid)
            if failure == nil {
                return nil
            }
        }
        return failure
    }

    static let continueTries = 3

    // Every pause of the build while sand serves counts toward the 24 hours. A stop of sand adds the pause so far, and
    // leaves the builder suspended for the next start.
    private func waitForResume(_ control: ToolCacheSuspendControl, writer: ToolCacheBuildRecordWriter, pausedAt: ContinuousClock.Instant, session: BuilderSession) async throws {
        let before = writer.record?.suspendedSeconds ?? 0
        func total() -> Double {
            before + Self.seconds(environment.clock() - pausedAt)
        }
        do {
            while control.stopRequested || !control.takeGrant() {
                // Only deleting the builder with its saved state frees the place Apple counts; the new image and record stay.
                if control.stopRequested {
                    try? writer.update { record in
                        record.suspendedSeconds = total()
                        record.suspended = false
                        record.suspendedAt = nil
                    }
                    await session.coordinator.activate(name: session.vm, started: false)
                    throw ToolCacheBuildStopped(reason: "stopped while suspended")
                }
                if total() > ToolCacheSuspension.totalLimit {
                    try? writer.update { record in
                        record.suspendedSeconds = total()
                        record.suspended = false
                    }
                    let name = target.spec.name
                    logger.warning("tool cache build of \(name) (\(target.files.stem)) has been suspended for more than 24 hours in all, so sand ends it; this Mac had too little idle time for it. It is tried again after the usual backoff, and sand prepare builds it while sand is stopped")
                    await session.coordinator.activate(name: session.vm, started: false)
                    throw ToolCacheBuildFailure(step: "suspended", reason: "suspended for more than 24 hours in all")
                }
                try await Task.sleep(for: .seconds(environment.limits.poll))
            }
            try note { try writer.update { $0.suspendedSeconds = total() } }
        } catch is CancellationError {
            try? writer.update { $0.suspendedSeconds = total() }
            throw CancellationError()
        }
    }

    private func noteResumed(_ resumed: ToolCacheSuspension.Resumed, writer: ToolCacheBuildRecordWriter, suspended: String) throws {
        try note {
            try writer.update { record in
                record.suspended = false
                record.suspendedAt = nil
                if resumed.addressChanged {
                    record.addressChanges += 1
                }
                record.guestAddress = resumed.builder.address
                record.guestClockSetSeconds.append((resumed.clockSetSeconds * 1000).rounded() / 1000)
            }
        }
        logger.info("tool cache build of \(target.spec.name) resumed after \(suspended) suspended; \(resumed.text)")
    }

    // The build stops part way and is picked up from its record: one rerun of the step, never a failure. A resume Apple's
    // limit refused never tried the saved state, so the builder stays suspended for the next build to resume.
    private func resumeFailed(_ failure: ToolCacheSuspension.ResumeFailure, writer: ToolCacheBuildRecordWriter, key: ToolCacheSuspension.Key) throws -> Never {
        let name = target.spec.name
        switch failure {
        case .cancelled:
            try? writer.update { record in
                record.suspended = false
                record.suspendedAt = nil
            }
            throw CancellationError()
        case .limit(let line):
            logger.warning("tool cache build of \(name) could not be resumed: Apple's limit of running macOS VMs refused it (\(line)); it stays suspended with its saved state, and sand resumes it at the next idle moment")
            throw ToolCacheBuildStopped(reason: failure.text)
        case .restore(let line):
            logger.warning("tool cache build of \(name) could not be resumed (\(line)); sand removed the saved state and picks the build up again from its record")
        default:
            environment.suspension?.store.markUnavailable(key, reason: "after a resume, \(failure.text)", now: environment.now())
            logger.warning("tool cache build of \(name): after the resume, \(failure.text); sand stops the build part way, picks it up from its record, and suspends no more \(key.subject) on this Mac until sand, Tart or macOS changes")
        }
        try? writer.update { record in
            record.suspended = false
            record.suspendedAt = nil
        }
        throw ToolCacheBuildStopped(reason: failure.text)
    }

    // A builder an earlier sand left suspended, with the share it has mounted. The SSH keys that process pinned went
    // with it, so they are set up again through the guest agent before the address is looked for.
    private func resumeAfterRestart(
        _ record: ToolCacheBuildRecord, base: Config.RunnerConfig, key: ToolCacheSuspension.Key, lifecycle: VMLifecycle, coordinator: VMShutdownCoordinator,
        writer: ToolCacheBuildRecordWriter
    ) async throws -> BuilderSession {
        guard let suspension = environment.suspension, let share = record.share, let check = record.shareCheck else {
            throw ToolCacheBuildStopped(reason: "nothing to resume")
        }
        guard let sharePath = record.sharePath ?? Self.defaultSharePath(key.platform) else {
            throw ToolCacheBuildStopped(reason: Self.noSharePath)
        }
        let vm = record.builderVM
        await step("resume")
        let attachments = BootAttachments(
            mounts: [Tart.DirectoryMount(hostPath: share, name: ToolCacheBuilderGuest.shareName, readOnly: true)], builderDisk: record.newImage, suspendable: true
        )
        await coordinator.activate(name: vm, started: true)
        let builder = ToolCacheSuspension.Builder(
            vm: vm, platform: key.platform, softnet: key.network == .softnet, ssh: base.vm.ssh, identity: nil, address: record.guestAddress ?? "",
            shareCheck: check, sharePath: sharePath, interface: record.guestInterface
        )
        let suspended = record.suspendedAt.map { DoctorJobs.describe(.seconds(Int(max(0, environment.now().timeIntervalSince($0))))) } ?? "a while"
        let order = ToolCacheSuspension.Order(tart: environment.tart, setup: suspension, logger: logger)
        let outcome = await order.resume(
            builder, start: { try lifecycle.startRun(name: vm, attachments: attachments) }, pin: { try await lifecycle.pin(name: vm) },
            pgid: record.stepRunning != nil ? record.stepPid : nil
        )
        let resumed: ToolCacheSuspension.Resumed
        switch outcome {
        case .success(let value):
            resumed = value
        case .failure(let failure):
            if case .limit = failure {
                await coordinator.deactivate()
            }
            try resumeFailed(failure, writer: writer, key: key)
        }
        try noteResumed(resumed, writer: writer, suspended: suspended)
        return BuilderSession(
            vm: vm, base: base, lifecycle: lifecycle, coordinator: coordinator, attachments: attachments, key: key, blocker: suspendBlocker(base: base, key: key),
            tartRun: resumed.tartRun, ssh: resumed.builder.client(environment.processRunner), pausedStep: record.stepRunning
        )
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

    enum StepsMode {
        case fresh
        // On an image a stopped build left, after a fresh boot.
        case pickup
        // On the builder an earlier sand left suspended: the step it was at goes on, and nothing done runs again.
        case resumed
    }

    // The steps that fill the image: tools, Python's frameworks, the setup steps and the script, before sand's own
    // archive step, the end-of-build checks and the finish. On an image a stopped build left, a step that finished keeps
    // what it reported, except that Python versions install again until the framework step has copied them: their
    // frameworks were on the stopped builder's own disk.
    private func guestSteps(_ prepared: ToolCachePrepared, session: BuilderSession, writer: ToolCacheBuildRecordWriter, mode: StepsMode) async throws -> GuestFacts {
        let name = target.spec.name
        let limits = environment.limits
        let kept = mode == .fresh ? [:] : (writer.record?.stepReports ?? [:])
        let resumedIn = mode == .resumed ? writer.record?.stepRunning : nil
        let pickup = mode == .pickup
        var facts = GuestFacts()
        var stdout: String
        if mode == .resumed, let report = kept[ToolCacheBuildRecord.prepare] {
            stdout = report
            facts.report = ToolCacheBuilderGuest.Report(stdout: report)
        } else {
            let started = ContinuousClock.now
            // On a half-built image prepare may check the volume twice, each with a wait of its own.
            let prepareLimit = limits.guestStep + (pickup ? 2 * ToolCacheBuilderGuest.verifyWait : 0)
            let prepareRun = try await detached(
                ToolCacheBuildRecord.prepare, as: "prepare", command(.prepare, pickup: pickup, disk: disk(writer.record)), session: session, limit: prepareLimit, writer: writer
            )
            if pickup, prepareRun.status == ToolCacheBuilderGuest.Exit.unverified.rawValue {
                throw StartAgain(line: "tool cache build: the half-built image \(writer.record?.newImage ?? "") did not pass \(volumeCheck) (\(Self.lastLine(prepareRun.stderr))); the build starts again from an empty image")
            }
            let prepareOutput = try checked(prepareRun, step: "prepare")
            facts.report = ToolCacheBuilderGuest.Report(stdout: prepareOutput)
            try note {
                try writer.update { record in
                    record.sharePath = ToolCacheSuspension.Scripts.guestPath(facts.report.first("share"))
                    record.guestInterface = ToolCacheSuspension.Scripts.interface(facts.report.first("interface"))
                }
            }
            refreshBlocker(session, writer: writer)
            let user = facts.report.first("user")?.split(separator: " ").first.map(String.init) ?? "unknown"
            let detail = target.spec.platform == .macOS
                ? "Spotlight \(facts.report.first("spotlight") ?? "unknown")"
                : "\(facts.report.field("volume", "mounted") ?? "mounted") on \(facts.report.field("volume", "disk") ?? "its disk") with the UUID \(writer.record?.uuid ?? "?")"
            log(.info, "volume ready after \(DoctorJobs.describe(ContinuousClock.now - started)), owned by \(user) (uid \(facts.report.field("user", "uid") ?? "?")), \(detail)")
            if let grew = facts.report.all("disk").first(where: { $0.hasPrefix("grew ") }) {
                log(.info, "grew the builder's own disk (\(grew.dropFirst("grew ".count)))")
            }
            stdout = prepareOutput
        }
        let tools = prepared.plan.tools
        // Only macOS keeps a Python version's framework on the builder's own disk until the python step copies it.
        let pythonAgain = kept["python"] == nil && target.spec.platform == .macOS
        let again = tools.indices.filter { kept["tool \($0 + 1)"] == nil || (mode == .pickup && tools[$0].tool == .python && pythonAgain) }
        if pickup, !again.isEmpty {
            let run = try await detached("cleanup", as: "cleanup", command(.cleanup, lines: again.map { $0 + 1 }), session: session, limit: limits.guestStep, writer: writer)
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
            let output = try checked(try await detached(key, as: step, command(.tool, line: index + 1), session: session, limit: limits.tool, writer: writer), step: step)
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
            if let report = kept["python"], !pythonAgain {
                stdout += report
            } else {
                let output = try checked(try await detached("python", as: "python", command(.python), session: session, limit: limits.guestStep, writer: writer), step: "python")
                stdout += output
                let report = ToolCacheBuilderGuest.Report(stdout: output)
                for line in report.all("python") {
                    let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
                    log(.info, "Python \(parts.first ?? "?") runs from \(target.spec.platform == .macOS ? "the volume" : target.spec.platform.jobToolFolder) (\(parts.count > 3 ? parts[3] : "?"))")
                }
                for skipped in report.all("skipped") {
                    log(.warning, "skipped \(skipped)")
                }
            }
        }
        // The token the steps got is the one the scan looks for, even if the file changes meanwhile. On a builder an
        // earlier sand suspended during or after its steps, the steps have it already.
        var delivered: String?
        if let steps = prepared.steps {
            if kept["steps"] != nil || resumedIn == "steps" {
                delivered = try givenToken(writer)
            } else {
                delivered = try await deliverToken(steps.takesToken, session: session, writer: writer)
            }
            if let report = kept["steps"] {
                facts.steps = ToolCacheStepReport.decode(ToolCacheBuilderGuest.Report(stdout: report).first(ToolCacheStepReport.reportKey))
            } else {
                // The steps have no limit of their own beyond what is left of buildTimeout.
                let run = try await detached("steps", as: "steps", command(.steps), session: session, limit: target.spec.buildTimeout, writer: writer)
                facts.steps = ToolCacheStepReport.decode(ToolCacheBuilderGuest.Report(stdout: run.stdout).first(ToolCacheStepReport.reportKey))
                logSteps(facts.steps, prepared: steps)
                guard run.status == 0 else {
                    let last = Self.lastLine(run.stderr)
                    if run.paused {
                        throw pauseNotSurvived("steps", run: run)
                    }
                    // The driver's own failure line names the step; any other is the builder script's.
                    throw ToolCacheBuildFailure(step: "steps", reason: run.status == ToolCacheBuilderGuest.Exit.steps.rawValue && last.hasPrefix("step ")
                        ? "toolCaches.\(name) \(StepText.escaped(last))" : ToolCacheBuilderGuest.reason(exitCode: run.status, stderr: run.stderr, guest: target.spec.platform.guest))
                }
                guard facts.steps != nil else {
                    throw ToolCacheBuildFailure(step: "steps", reason: "the steps ended, but the driver's report of them cannot be read")
                }
                if run.ownGroup, let pid = run.pid {
                    _ = try await repeated(ToolCacheBuilderGuest.stopGroupScript(pid: pid), ssh: session.ssh, step: "steps")
                }
            }
        }
        if let script = target.spec.script, kept["script"] == nil {
            let scriptStarted = ContinuousClock.now
            let text = ToolCacheBuilderGuest.userScript(script, name: name, platform: target.spec.platform, env: target.spec.env, steps: prepared.steps != nil)
            // The script has no limit of its own beyond what is left of buildTimeout.
            let run = try await detached("script", as: "script", text, session: session, limit: target.spec.buildTimeout, writer: writer)
            guard run.status == 0 else {
                if run.paused {
                    throw pauseNotSurvived("script", run: run)
                }
                let last = StepText.escaped(Self.lastLine(run.stderr))
                throw ToolCacheBuildFailure(step: "script", reason: "the script exited with \(run.status)" + (last.isEmpty ? "" : " (\(last))"))
            }
            if run.ownGroup, let pid = run.pid {
                _ = try await repeated(ToolCacheBuilderGuest.stopGroupScript(pid: pid), ssh: session.ssh, step: "script")
            }
            log(.info, "script finished (\(DoctorJobs.describe(ContinuousClock.now - scriptStarted)))")
        }
        facts.stdout = stdout
        facts.delivered = delivered
        return facts
    }

    // sand's own archive step, the end-of-build checks and the finish, which read and follow what is on the volume and
    // run nothing from it. An archive step that a stopped build of only tools and actions finished keeps its report.
    private func endSteps(
        _ prepared: ToolCachePrepared, session: BuilderSession, writer: ToolCacheBuildRecordWriter, facts: GuestFacts, lists: ToolCacheBuilderGuest.ListSums,
        keptActions: String?
    ) async throws -> GuestFacts {
        let name = target.spec.name
        let limits = environment.limits
        var facts = facts
        if let report = keptActions {
            facts.stdout += report
        } else {
            let actions = try checked(try await detached("actions", as: "actions", command(.actions, lists: lists), session: session, limit: limits.guestStep, writer: writer), step: "actions")
            facts.stdout += actions
            let actionReport = ToolCacheBuilderGuest.Report(stdout: actions)
            log(.info, "action archives: \(actionReport.field("actions", "repositories") ?? "0") repositories, \(actionReport.field("actions", "archives") ?? "0") archives")
        }
        if let delivered = facts.delivered {
            try await secret(ToolCacheBuilderGuest.scanFile, Self.tokenPatterns(delivered), ssh: session.ssh, step: "checks")
        }
        // Only a macOS Python entry links into the framework sand's own step copied.
        let python = target.spec.platform == .macOS ? prepared.plan.tools.filter { $0.tool == .python }.map(\.version) : []
        let checks = try await detached("checks", as: "checks", command(.checks, scan: facts.delivered != nil, python: python), session: session, limit: limits.guestStep, writer: writer)
        let found = StepText.escaped(Self.lastLine(checks.stderr))
        switch checks.status {
        case ToolCacheBuilderGuest.Exit.link.rawValue:
            throw ToolCacheBuildFailure(step: "checks", reason: "toolCaches.\(name): \(found); tool-cache entries must be real folders, so the build is discarded")
        case ToolCacheBuilderGuest.Exit.token.rawValue:
            throw ToolCacheBuildFailure(step: "checks", reason: "toolCaches.\(name): \(found) holds the token from host.caches.dotComTokenPath; the build is discarded")
        case ToolCacheBuilderGuest.Exit.scan.rawValue:
            throw ToolCacheBuildFailure(step: "checks", reason: "toolCaches.\(name): the token scan could not read the whole volume (\(found)); the build is discarded")
        default:
            facts.checks = ToolCacheChecks(report: ToolCacheBuilderGuest.Report(stdout: try checked(checks, step: "checks")))
        }
        let finished = try checked(try await detached("finish", as: "finish", command(.finish), session: session, limit: limits.guestStep, writer: writer), step: "finish")
        if let uuid = writer.record?.uuid {
            let read = ToolCacheBuilderGuest.Report(stdout: finished).first("uuid") ?? ""
            guard read.lowercased() == uuid.lowercased() else {
                throw ToolCacheBuildFailure(step: "finish", reason: "the volume's UUID reads \(read.isEmpty ? "as nothing" : StepText.escaped(read)) at the end, and sand formatted it with \(uuid)")
            }
        }
        facts.stdout += finished
        facts.report = ToolCacheBuilderGuest.Report(stdout: facts.stdout)
        return facts
    }

    // MARK: The sealing builder

    // The steps and the script ran the operator's code in the first builder, as a user with sudo, and what they started
    // may run on there out of their process group, as root or as a launch daemon. So that builder is gone before this
    // one boots: a fresh clone of the same base, with the half-built image and a share sand writes again from its own
    // files on the Mac, where only sand's own steps run.
    private func seal(
        _ prepared: ToolCachePrepared, base: Config.RunnerConfig, slot: String, coordinator: VMShutdownCoordinator, writer: ToolCacheBuildRecordWriter, facts: GuestFacts,
        pickup: Bool
    ) async throws -> GuestFacts {
        let vm = target.sealerVM
        guard let newImage = writer.record?.newImage else {
            throw ToolCacheBuildFailure(step: "sealer share", reason: "the build record is gone")
        }
        control?.seals()
        try stopForARequest(at: "the change of builder")
        await step("sealer share")
        let share = target.files.share(Self.shareToken())
        let shareCheck = Self.randomHex()
        let lists: ToolCacheBuilderGuest.ListSums
        do {
            lists = try writeShare(
                share, plan: prepared.plan, verified: prepared.verified, archives: prepared.archives, steps: nil, shareCheck: shareCheck,
                candidates: Self.candidateLines(facts.steps) {
                    ToolCacheSuggestions.onVolume($0, mountPoint: target.spec.platform.mountPoint(for: target.spec.name), linux: target.spec.platform.guest == .linux)
                }
            )
        } catch {
            try? FileManager.default.removeItem(at: share)
            throw ToolCacheBuildFailure(step: "sealer share", reason: "cannot make \(share.path): \(fileErrorReason(error))")
        }
        try note {
            try writer.update { record in
                record.share = share.path
                record.shareCheck = shareCheck
                record.sharePath = nil
                record.guestAddress = nil
                record.guestInterface = nil
            }
        }

        let lifecycle = environment.lifecycle(name: vm, base: base, coordinator: coordinator)
        var attachments = try await keepingBuild { try await clone(vm, lifecycle: lifecycle, step: "sealer clone") }
        try stopForARequest(at: "sealer clone")
        log(.info, "sealing builder VM \(vm) from \(base.vm.source.resolvedSource) \(slot), with \(URL(fileURLWithPath: newImage).lastPathComponent) and a share sand wrote again; nothing \(target.spec.operatorSteps) started runs in it")
        attachments.mounts = [Tart.DirectoryMount(hostPath: share.path, name: ToolCacheBuilderGuest.shareName, readOnly: true)]
        attachments.builderDisk = newImage
        attachments.suspendable = false
        let session = try await keepingBuild {
            try await boot(vm, base: base, lifecycle: lifecycle, coordinator: coordinator, attachments: attachments, key: nil, blocker: nil, writer: writer, step: "sealer boot", seals: true)
        }
        try stopForARequest(at: "sealer boot")
        let limits = environment.limits
        let sealed = try await watchingSpace {
            // On a half-built image prepare may check the volume twice, each with a wait of its own.
            let limit = limits.guestStep + (pickup ? 2 * ToolCacheBuilderGuest.verifyWait : 0)
            let run = try await detached(
                "sealer prepare", as: "sealer prepare", command(.prepare, pickup: pickup, seal: true, filesSum: lists.files, disk: disk(writer.record)), session: session, limit: limit,
                writer: writer
            )
            if pickup, run.status == ToolCacheBuilderGuest.Exit.unverified.rawValue {
                throw StartAgain(line: "tool cache build: the half-built image \(newImage) did not pass \(volumeCheck) (\(Self.lastLine(run.stderr))); the build starts again from an empty image")
            }
            _ = try checked(run, step: "sealer prepare")
            return try await endSteps(prepared, session: session, writer: writer, facts: facts, lists: lists, keptActions: nil)
        }
        try await shutDown(session, step: "sealer shutdown", sealerFollows: false)
        return sealed
    }

    // A sealing builder that did not start has not touched the finished build, so the next try seals it again.
    private func keepingBuild<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch var failure as ToolCacheBuildFailure {
            failure.keepsBuild = true
            throw failure
        }
    }

    static let sealingStop = "a sealing builder is never suspended"

    // Its steps are short and are done again from the build record, so a sealing builder gives its place up by a stop.
    private func stopSealing(_ control: ToolCacheSuspendControl, at step: String) -> ToolCacheBuildStopped {
        control.answer(.stopped(Self.sealingStop))
        return ToolCacheBuildStopped(
            reason: Self.sealingStop,
            line: "tool cache build of \(target.spec.name): \(Self.sealingStop), so sand stops the build part way at \(step) to free its place; the next build seals the image again in a fresh builder",
            level: .info
        )
    }

    // Between the sealing builder's own steps, where no poll would see a request: a clone and a boot can take minutes.
    private func stopForARequest(at step: String) throws {
        if let control, control.hasRequest {
            throw stopSealing(control, at: step)
        }
    }

    // The builder that ran the steps and the script must be gone before the sealing builder boots. The leftover cleanup
    // deletes what a stopped build left, so this finds it gone unless that delete failed.
    private func endFirstBuilder(_ vm: String) async throws {
        guard (try? await environment.tart.status(name: vm)) != .missing else {
            return
        }
        do {
            try await VMDestroyer(tart: environment.tart, logger: logger, sshFiles: environment.sshFiles).destroy(name: vm)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolCacheBuildFailure(step: "sealer clone", reason: "the builder VM \(vm) that ran \(target.spec.operatorSteps) could not be deleted (\(String(describing: error))), and the sealing builder boots only once it is gone")
        }
    }

    // What the first builder of a build stopped after it ended reported, from the build record, and the token its steps
    // were given, which the token file must still hold.
    private func keptFacts(_ prepared: ToolCachePrepared, writer: ToolCacheBuildRecordWriter) throws -> GuestFacts {
        let kept = writer.record?.stepReports ?? [:]
        var facts = GuestFacts()
        facts.stdout = kept[ToolCacheBuildRecord.prepare] ?? ""
        for index in prepared.plan.tools.indices {
            facts.stdout += kept["tool \(index + 1)"] ?? ""
        }
        facts.stdout += kept["python"] ?? ""
        if prepared.steps != nil {
            facts.steps = ToolCacheStepReport.decode(kept["steps"].flatMap { ToolCacheBuilderGuest.Report(stdout: $0).first(ToolCacheStepReport.reportKey) })
            facts.delivered = try givenToken(writer)
        }
        return facts
    }

    // MARK: Booting and ending a builder

    private func clone(_ vm: String, lifecycle: VMLifecycle, step name: String) async throws -> BootAttachments {
        await step(name)
        do {
            try await lifecycle.prepareSource(refresh: false)
            return try await lifecycle.cloneFresh(name: vm, deleteLeftover: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch let refused as PullRefused {
            throw ToolCacheBuildFailure(step: "pull", reason: refused.line)
        } catch {
            throw ToolCacheBuildFailure(step: name, reason: String(describing: error))
        }
    }

    private func boot(
        _ vm: String, base: Config.RunnerConfig, lifecycle: VMLifecycle, coordinator: VMShutdownCoordinator, attachments: BootAttachments, key: ToolCacheSuspension.Key?,
        blocker: String?, writer: ToolCacheBuildRecordWriter, step name: String, seals: Bool = false
    ) async throws -> BuilderSession {
        await step(name)
        let (outcome, suspendRefusal) = try await lifecycle.bootBuilder(name: vm, attachments: attachments)
        var attachments = attachments
        var blocker = blocker
        if let suspendRefusal {
            attachments.suspendable = false
            blocker = "Tart refused to run the builder suspendable: \(suspendRefusal)"
            if let key {
                environment.suspension?.refusals.record(suspendRefusal, source: base.vm.source.resolvedSource, key: key)
            }
        }
        switch outcome {
        case let .ready(handle, ip, readySSH):
            try note { try writer.update { $0.guestAddress = ip } }
            return BuilderSession(
                vm: vm, base: base, lifecycle: lifecycle, coordinator: coordinator, attachments: attachments, key: key, blocker: blocker, tartRun: handle, ssh: readySSH, seals: seals
            )
        case .ipNotReady, .refusedBesideSuspendedBuilder:
            throw ToolCacheBuildFailure(step: name, reason: "the builder did not come up: tart run ended before it was ready, or it got no IP address (Tart may have refused the new image)")
        case .sshNotReady:
            throw ToolCacheBuildFailure(step: name, reason: "SSH to the builder did not answer")
        case .untrusted(let reason):
            throw ToolCacheBuildFailure(step: name, reason: reason)
        }
    }

    // The guest shuts down from inside, so everything reaches the image, and the builder VM goes. One whose image a
    // sealing builder takes next must be gone first, and a request that waits is left for the change of builder to
    // answer at once, rather than refused for a reason the placer would hold on to through the sealing.
    private func shutDown(_ session: BuilderSession, step name: String, sealerFollows: Bool) async throws {
        control?.setBlocker("it is shutting down")
        if !sealerFollows {
            control?.refuseWaiting()
        }
        await step(name)
        let ssh = session.ssh
        _ = try? await runWithTimeout(30) {
            try await ssh.exec(command: "sudo -n /sbin/shutdown -h now")
        }
        let limit = environment.limits.shutdown
        let tartRun = session.tartRun
        let exit: ProcessResult
        do {
            exit = try await runWithTimeout(limit) {
                try await tartRun.waitAsync(terminateOnCancel: false)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ToolCacheBuildFailure(step: name, reason: "the guest did not shut down cleanly (\(error.localizedDescription))")
        }
        guard exit.exitCode == 0 else {
            throw ToolCacheBuildFailure(step: name, reason: "the guest did not shut down cleanly (tart run exited with \(exit.exitCode))")
        }
        await session.coordinator.deactivate()
        do {
            try await VMDestroyer(tart: environment.tart, logger: logger, sshFiles: environment.sshFiles).destroy(name: session.vm, stop: false)
            log(.info, "guest shut down cleanly; builder VM \(session.vm) deleted")
        } catch {
            if sealerFollows {
                throw ToolCacheBuildFailure(step: name, reason: "the guest shut down cleanly, but the builder VM \(session.vm) could not be deleted (\(String(describing: error))), and the sealing builder boots only once it is gone")
            }
            log(.warning, "guest shut down cleanly, but the builder VM \(session.vm) could not be deleted (\(String(describing: error))); the next start tries again")
        }
    }

    // What the token scan looks for: the token, and its base64 at each of the three offsets it can start at inside a
    // longer encoded value, as in an x-access-token credential. Only the characters that the token's bytes alone decide
    // are kept, so the encoded text around it does not matter.
    static func tokenPatterns(_ token: String) -> String {
        let bytes = Data(token.utf8)
        var patterns = [token]
        for offset in 0..<3 {
            patterns.append(encodedCore(Data(repeating: 0, count: offset) + bytes, offset: offset))
        }
        patterns.append(encodedCore(Data("x-access-token:".utf8) + bytes, offset: 0))
        return patterns.filter { !$0.isEmpty }.map { $0 + "\n" }.joined()
    }

    private static func encodedCore(_ data: Data, offset: Int) -> String {
        var text = data.base64EncodedString()
        while text.hasSuffix("=") {
            text.removeLast()
        }
        if data.count % 3 != 0 {
            text.removeLast()
        }
        return String(text.dropFirst([0, 2, 3][offset]))
    }

    // The build record keeps the token's SHA-256, never the token, and keeps it before the token goes in, also when the
    // steps get none.
    private func deliverToken(_ takes: Bool, session: BuilderSession, writer: ToolCacheBuildRecordWriter) async throws -> String? {
        let token = takes ? dotComToken() : nil
        try note { try writer.update { $0.stepsTokenSHA256 = Self.tokenDigest(token) } }
        if let token {
            try await secret(ToolCacheBuilderGuest.tokenFile, token, ssh: session.ssh, step: "steps")
        }
        return token
    }

    // No token is kept as the digest of the empty text, so a record of steps that ran with no digest is from a sand
    // that kept none.
    static func tokenDigest(_ token: String?) -> String {
        ToolCacheBuildSpec.sha256Hex(Data((token ?? "").utf8))
    }

    // The token an earlier builder's steps were given, which the scan must look for: the file must still hold it.
    private func givenToken(_ writer: ToolCacheBuildRecordWriter) throws -> String? {
        let given = writer.record?.stepsTokenSHA256
        if given == Self.tokenDigest(nil) {
            return nil
        }
        let token = dotComToken()
        guard let given, Self.tokenDigest(token) == given else {
            let held = if given == nil {
                "the build record does not say which token from host.caches.dotComTokenPath its steps were given"
            } else if token == nil {
                "host.caches.dotComTokenPath no longer holds the token its steps were given"
            } else {
                "host.caches.dotComTokenPath has held another token since its steps ran"
            }
            throw StartAgain(line: "tool cache build of \(target.spec.name): \(held), so the token scan could not look for the right one; the build starts again from an empty image")
        }
        return token
    }

    // A process the step moved out of its group runs on through a pause, which the connection check does not see, so a
    // failure after one says nothing sure of the cache.
    private func pauseNotSurvived(_ step: String, run: StepRun) -> ToolCacheBuildStopped {
        let last = StepText.escaped(Self.lastLine(run.stderr))
        return ToolCacheBuildStopped(
            reason: "the \(step) step did not survive its pause",
            line: "tool cache build of \(target.spec.name): the \(step) step exited with \(run.status)\(last.isEmpty ? "" : " (\(last))") after the builder was suspended and resumed during it, so the step did not survive its pause; sand stops the build part way rather than count a failure, and the next build starts again from an empty image"
        )
    }

    private func secret(_ file: String, _ text: String, ssh: SSHClient, step: String) async throws {
        do {
            _ = try await runWithTimeout(environment.limits.command) {
                try await ssh.exec(command: ToolCacheBuilderGuest.secretScript(file), standardInput: Data(text.utf8))
            }
        } catch {
            throw stepFailure(error, step: step)
        }
    }

    // What the driver said about each step, every text from a step escaped before it is printed.
    private func logSteps(_ report: ToolCacheStepReport?, prepared: ToolCachePreparedSteps) {
        guard let report else {
            return
        }
        let name = target.spec.name
        for note in report.notes {
            log(.warning, "toolCaches.\(name) step \(note.step): \(note.kind): \(StepText.quoted(note.text))")
        }
        for step in report.nodeOptions {
            log(.warning, "toolCaches.\(name) step \(step): Can't store NODE_OPTIONS output parameter using '$GITHUB_ENV' command. The line is ignored, as the runner ignores it.")
        }
        for kept in report.kept {
            log(.warning, "toolCaches.\(name) step \(kept.step) wrote \(StepText.escaped(kept.name)) to GITHUB_ENV; later steps keep the value sand set, and the line is recorded")
        }
        for step in report.steps {
            let uses = prepared.steps.first { $0.resolved.number == step.number }?.resolved.uses ?? ""
            log(.info, "step \(step.number) \(uses): \(step.result) in \(DoctorJobs.describe(.seconds(step.seconds ?? 0)))")
        }
    }

    private func checked(_ run: StepRun, step: String) throws -> String {
        guard run.status == 0 else {
            throw ToolCacheBuildFailure(step: step, reason: ToolCacheBuilderGuest.reason(exitCode: run.status, stderr: run.stderr, guest: target.spec.platform.guest))
        }
        return run.stdout
    }

    // A step's text for the builder of this image's platform.
    private func command(
        _ step: ToolCacheBuilderGuest.Step, line: Int? = nil, lines: [Int] = [], pickup: Bool = false, seal: Bool = false, filesSum: String? = nil,
        lists: ToolCacheBuilderGuest.ListSums? = nil, scan: Bool = false, python: [String] = [], disk: ToolCacheBuilderGuest.Disk? = nil
    ) -> String {
        ToolCacheBuilderGuest.command(
            step, name: target.spec.name, guest: target.spec.platform.guest, disk: disk, line: line, lines: lines, pickup: pickup, seal: seal, filesSum: filesSum, lists: lists,
            scan: scan, python: python
        )
    }

    // What the Linux builder proves the disk by, as the build record keeps it.
    private func disk(_ record: ToolCacheBuildRecord?) -> ToolCacheBuilderGuest.Disk? {
        guard let record, let uuid = record.uuid, let mark = record.diskMark, let bytes = record.diskBytes else {
            return nil
        }
        return .init(uuid: uuid, mark: mark, bytes: bytes)
    }

    private var volumeCheck: String {
        target.spec.platform == .macOS ? "diskutil verifyVolume" : "e2fsck -fn"
    }

    // One step, started detached in the builder in a process group of its own and polled until it leaves its exit
    // status, so that the end of an SSH session never ends it. key names it in the build record, name in attempt.json
    // and in a failure. Between polls the placer may ask the build to give its place to a job; time suspended counts
    // toward no limit. A start sent to a builder resumed from an earlier sand finds the step it was at.
    private func detached(_ key: String, as name: String, _ text: String, session: BuilderSession, limit: TimeInterval, writer: ToolCacheBuildRecordWriter) async throws -> StepRun {
        await step(name)
        let limits = environment.limits
        let id = key.replacingOccurrences(of: " ", with: "-")
        let started = environment.clock()
        var suspended = Duration.zero
        var paused = session.takePaused(key)
        try note { try writer.update { $0.stepRunning = key } }
        var ownGroup = true
        let pid: Int32?
        do {
            let result = try await repeated(ToolCacheBuilderGuest.startScript(id: id, text: text), ssh: session.ssh, step: name)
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
        refreshBlocker(session, writer: writer)
        var unanswered = 0
        let status: Int32
        while true {
            if let control, control.hasRequest, let pause = try await serveSuspend(session, writer: writer, pid: pid, step: key, control: control) {
                suspended += pause
                paused = true
            }
            guard environment.clock() - started - suspended < .seconds(limit) else {
                throw ToolCacheBuildFailure(step: name, reason: "did not finish within \(DoctorJobs.describe(.seconds(limit)))")
            }
            try await Task.sleep(for: .seconds(limits.poll))
            let answer: String
            do {
                answer = Self.lastLine(try await command(ToolCacheBuilderGuest.pollScript(id: id), ssh: session.ssh))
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
            stdout = try await repeated(ToolCacheBuilderGuest.outputScript(id: id), ssh: session.ssh, step: name)
            stderr = status == 0 ? "" : try await repeated(ToolCacheBuilderGuest.errorScript(id: id), ssh: session.ssh, step: name)
        } catch {
            throw stepFailure(error, step: name)
        }
        let seconds = Int((environment.clock() - started - suspended).components.seconds)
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
        refreshBlocker(session, writer: writer)
        return StepRun(stdout: stdout, stderr: stderr, status: status, pid: pid, ownGroup: ownGroup, paused: paused)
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
            return ToolCacheBuildFailure(step: step, reason: ToolCacheBuilderGuest.reason(exitCode: exitCode, stderr: stderr, guest: target.spec.platform.guest))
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
        _ prepared: ToolCachePrepared, guest: GuestFacts, suggestions: ToolCacheSuggestions, base: Config.RunnerConfig, identity: ToolCacheLock.Image, now: Date,
        record: ToolCacheBuildRecord?, runningSeconds: Double
    ) -> ToolCacheLock {
        let facts = guest.report
        let spec = target.spec
        let mountPoint = spec.platform.mountPoint(for: spec.name)
        let plan = prepared.plan
        var skipped = plan.skipped
        var tools: [ToolCacheLock.Tool] = []
        let skippedByBuilder = facts.all("skipped")
        let rubyNeeds = facts.all("needs")
        for (index, tool) in plan.tools.enumerated() {
            let name = "\(tool.tool.title) \(tool.version)"
            if let line = skippedByBuilder.first(where: { $0.hasPrefix(name + " ") }) {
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
        let entries = Self.entries(tools: tools, found: guest.checks.entries, builderMacOS: facts.first("macos"))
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
                os: facts.first("os"),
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
            sizes: .init(
                hostedtoolcache: size("hostedtoolcache"), frameworks: size("Library"), actionarchivecache: size("actionarchivecache"),
                volume: facts.first("used").flatMap { Int64($0) }
            ),
            platform: spec.platform.stem,
            uuid: record?.uuid,
            majors: plan.majors,
            toolsets: Dictionary(uniqueKeysWithValues: plan.toolsets.map { (String($0.key), $0.value) }),
            toolset: plan.toolset,
            toolCache: entries,
            startedAt: record?.startedAt ?? prepared.startedAt,
            downloadSeconds: record?.downloadSeconds ?? prepared.downloadSeconds,
            runningSeconds: runningSeconds,
            suspendedSeconds: record?.suspendedSeconds ?? 0,
            suspends: record?.suspends ?? 0,
            addressChanges: record?.addressChanges ?? 0,
            buildTimeout: record?.buildTimeout ?? Int(target.spec.buildTimeout),
            steps: stepRecords(prepared.steps, report: guest.steps),
            exported: .init(
                volume: mountPoint, env: spec.env.filter { suggestions.given(value: $0.value, command: false) },
                commands: spec.commands.filter { suggestions.given(value: $0.value, command: true) }, toolCache: entries.map(\.entry)
            ),
            suggested: guest.steps == nil ? nil : .init(env: suggestions.suggested),
            executables: guest.steps == nil ? nil : suggestions.executables,
            notSuggested: guest.steps == nil ? nil : suggestions.notSuggested,
            checked: suggestions.checked
        )
    }

    // An entry a step or the script made carries the builder's macOS major, since sand cannot know what it needs: every
    // guest of that major links it. A name the guest would not link is left out.
    static func entries(tools: [ToolCacheLock.Tool], found: [String], builderMacOS: String?) -> [ToolCacheLock.Entry] {
        let made = tools.map { ToolCacheLock.Entry(entry: "\($0.tool.folder)/\($0.version)/\(ToolCacheBuildSpec.architecture)", minimumOS: $0.minimumOS, madeBy: "tools") }
        let builder = builderMacOS.flatMap { MachOMinimum.parts($0).first }.map { "\($0).0" }
        let known = Set(made.map(\.entry))
        return made + found.filter { !known.contains($0) && ToolCacheGuest.isEntry($0) }.sorted().map { .init(entry: $0, minimumOS: builder, madeBy: "steps") }
    }

    // Tokens and inputs that hold a masked value are recorded as ***.
    private func stepRecords(_ prepared: ToolCachePreparedSteps?, report: ToolCacheStepReport?) -> [ToolCacheLock.Step]? {
        guard let prepared else {
            return nil
        }
        return prepared.steps.map { step in
            let ran = report?.steps.first { $0.number == step.resolved.number }
            let masked = Set(ran?.maskedInputs ?? [])
            var inputs = step.check.inputs
            for name in inputs.keys where inputs[name]?.token == true || masked.contains(name) {
                inputs[name]?.value = "***"
            }
            return ToolCacheLock.Step(
                number: step.resolved.number, uses: step.resolved.uses, ref: step.ref, sha: step.resolved.sha, archiveSHA256: step.archiveSHA256, using: step.action.using,
                node: ran?.node, runner: prepared.runner.version, inputs: inputs, outputs: ran?.outputs ?? [:], additions: ran?.additions ?? .init(), seconds: ran?.seconds,
                result: ran?.result ?? "unknown", lastLine: ran?.lastLine
            )
        }
    }
}

// The token's scopes are said once per resolve of a cache.
private final class ScopeWarning: Sendable {
    private let said = Mutex(false)

    func first() -> Bool {
        said.withLock { said in
            defer { said = true }
            return !said
        }
    }
}

// The builder as the build reaches it: a resume gives it a new tart run, and a new address and SSH client.
private final class BuilderSession: Sendable {
    let vm: String
    let base: Config.RunnerConfig
    let lifecycle: VMLifecycle
    let coordinator: VMShutdownCoordinator
    let attachments: BootAttachments
    let key: ToolCacheSuspension.Key?
    // Why this builder may never be suspended, or nil.
    let blocker: String?
    // The builder that seals an image whose steps or script ran in another, which is never suspended.
    let seals: Bool
    private let state: Mutex<(tartRun: ProcessHandle, ssh: SSHClient)>
    // The step an earlier sand suspended this builder in, until the build attaches to its first step.
    private let pausedStep: Mutex<String?>
    private let unreadConnections = Mutex(false)

    init(
        vm: String, base: Config.RunnerConfig, lifecycle: VMLifecycle, coordinator: VMShutdownCoordinator, attachments: BootAttachments,
        key: ToolCacheSuspension.Key?, blocker: String?, tartRun: ProcessHandle, ssh: SSHClient, pausedStep: String? = nil, seals: Bool = false
    ) {
        self.vm = vm
        self.seals = seals
        self.base = base
        self.lifecycle = lifecycle
        self.coordinator = coordinator
        self.attachments = attachments
        self.key = key
        self.blocker = blocker
        state = Mutex((tartRun, ssh))
        self.pausedStep = Mutex(pausedStep)
    }

    // Whether this step is the one the builder was suspended in before sand restarted. True once.
    func takePaused(_ step: String) -> Bool {
        pausedStep.withLock { paused in
            defer { paused = nil }
            return paused == step
        }
    }

    // True the first time a step's network connections could not be read on this builder.
    func firstUnreadConnections() -> Bool {
        unreadConnections.withLock { seen in
            defer { seen = true }
            return !seen
        }
    }

    var tartRun: ProcessHandle {
        state.withLock { $0.tartRun }
    }

    var ssh: SSHClient {
        state.withLock { $0.ssh }
    }

    func resumed(_ resumed: ToolCacheSuspension.Resumed, processRunner: ProcessRunning) {
        state.withLock { $0 = (resumed.tartRun, resumed.builder.client(processRunner)) }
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
