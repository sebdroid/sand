import Darwin
import Foundation

// What sand doctor says about each image sand builds, from the files alone: no network, no diskutil, no lock taken.
struct ToolCacheDoctor: Sendable {
    let disk: ToolCacheDisk
    let stateDirectory: URL
    var now: @Sendable () -> Date = { Date() }
    var capacity: @Sendable (URL) -> Int64? = ToolCacheBuildEnvironment.freeBytes
    // host.disk.reserve, which a build keeps free when it is more than the build's own margin.
    var diskReserve: Int64 = 0
    // The Tart in use, when doctor read it, so a suspension record of another Tart is said to be proven again.
    var tartVersion: String? = nil
    // What the host budget a Linux builder needs room in is worked out on.
    var host = HostFacts.thisMac

    static func date(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    func report(_ config: Config) -> (lines: [String], issues: [ConfigValidationIssue]) {
        let detector = disk.detector
        let guest = { (vm: Config.VM) in detector.guest(for: vm) }
        let facts = ImageFactsStore.standard(stateDirectory: stateDirectory)
        let vms = config.resolvedRunnerTypes.compactMap(\.vm)
        var lines: [String] = []
        var issues: [ConfigValidationIssue] = []
        let root = ToolCacheGuard.root(stateDirectory: stateDirectory)
        var specs: [ToolCacheBuildSpec] = []
        var takers: [String: [Config.VMSource]] = [:]
        for vm in vms {
            guard let platform = ToolCacheBuilds.platform(of: vm, guest: guest(vm), facts: facts, detector: detector) else {
                continue
            }
            for cache in vm.resolvedToolCaches where cache.builds {
                guard let spec = ToolCacheBuildSpec(cache, platform: platform) else {
                    continue
                }
                if !specs.contains(where: { $0.image == spec.image }) {
                    specs.append(spec)
                }
                if !(takers[spec.image] ?? []).contains(where: { $0.resolvedSource == vm.source.resolvedSource }) {
                    takers[spec.image, default: []].append(vm.source)
                }
            }
        }
        let names = specs.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        specs.sort { a, b in
            let (i, j) = (names.firstIndex(of: a.name) ?? 0, names.firstIndex(of: b.name) ?? 0)
            return i != j ? i < j : a.platform < b.platform
        }
        if let prepare = ServeLock.holder(root: root) {
            lines.append(Self.preparing(prepare))
        }
        let unbuildable = ToolCacheBuilds.unbuildable(config: config, only: [], guest: guest, facts: facts, detector: detector, host: host, now: now())
        let onDemand = Set(config.routes(guest: guest).filter(\.isOnDemand).compactMap { route in
            MemoryPlan.vm(of: route, config: config).map { guest($0) == .linux ? GuestOS.linux : .macos } ?? .macos
        })
        for spec in specs {
            let stem = ToolCacheFiles(image: spec.image).stem
            let result = describe(
                spec, root: root, sources: takers[spec.image] ?? [], unbuildable: unbuildable.first { $0.name == spec.name && $0.stem == stem },
                onDemand: onDemand.contains(spec.platform.guest)
            )
            lines += result.lines
            issues += result.issues
        }
        lines += imageLines(vms, guest: guest, facts: facts)
        lines += ToolCacheSuspension.statusLines(config: config, guest: guest, store: .standard(root: root), tartVersion: tartVersion)
        return (lines, issues)
    }

    // Per image the VMs boot from: why a Linux one boots without tool caches, and a cache image that did not mount in
    // it while neither has changed since.
    private func imageLines(_ vms: [Config.VM], guest: (Config.VM) -> GuestOS?, facts: ImageFactsStore) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        for vm in vms where !vm.resolvedToolCaches.isEmpty && seen.insert(vm.source.resolvedSource).inserted {
            let source = vm.source.resolvedSource
            let found = ImageFactsStore.key(for: vm.source, detector: disk.detector).flatMap { facts.load($0) }
            let linux = guest(vm) == .linux
            if linux, let refusal = ToolCachePlatform.linuxRefusal(found) {
                lines.append("tool caches: \(refusal.reason(source: source, subject: "its VMs boot"))")
                continue
            }
            let platform = linux ? found?.toolCacheImagePlatform(guest: .linux) : .macOS
            for image in Set(vms.filter { $0.source.resolvedSource == source }.flatMap(\.resolvedToolCaches).compactMap { cache in platform.flatMap(cache.image(for:)) }).sorted() {
                guard let stamp = ToolCacheDisk.stamp(of: image), let failure = found?.toolCacheMountFailure(image: image, stamp: stamp, hostOSBuild: disk.hostOSBuild) else {
                    continue
                }
                lines.append("tool cache image \(image): did not mount in VMs of image \(source) (\(failure)); they boot without it until the image, the cache or this Mac's macOS changes")
            }
        }
        return lines
    }

    static func preparing(_ record: ServeLock.Record) -> String {
        guard let cache = record.cache, let image = record.image else {
            return "sand prepare (pid \(record.pid)) runs since \(date(record.since))"
        }
        return "sand prepare (pid \(record.pid)) is building \(cache) \(ToolCacheFiles(image: image).stem) since \(date(record.since))"
    }

    // What the idle rule waits for; a job matters only where on-demand runners of the platform are served. A Linux
    // builder takes no slot, and needs its room in the host budget when it starts.
    static func notBuiltYet(onDemand: Bool, platform: ToolCachePlatform = .macOS) -> String {
        let os = platform == .macOS ? "macOS" : "Linux"
        let job = onDemand ? ", no job sand could boot a \(os) VM for is queued" : ""
        let slot = platform == .macOS ? " a macOS slot is free of VMs and of what warm runners are owed," : ""
        let room = platform == .macOS ? "" : ", and the host budget has room for its builder"
        return "not built yet; sand builds it once, for 5 minutes in a row,\(slot) no \(os) VM is coming up\(job) and no other build or system check boot runs\(room); or now with sand prepare while sand is stopped"
    }

    // Where a build of the platform waits to start.
    static func place(_ platform: ToolCachePlatform) -> String {
        platform == .macOS ? "a free macOS slot" : "room in the host budget"
    }

    private func describe(
        _ spec: ToolCacheBuildSpec, root: URL, sources: [Config.VMSource], unbuildable: ToolCacheBuilds.Unbuildable?, onDemand: Bool
    ) -> (lines: [String], issues: [ConfigValidationIssue]) {
        let image = spec.image
        let files = ToolCacheFiles(image: image)
        let prefix = "tool cache image \(image):"
        let directory = ToolCacheGuard.directory(root: root, image: image)
        var lines: [String] = []
        var issues: [ConfigValidationIssue] = []
        var lockFile: ToolCacheLock?
        let holder = ToolCacheGuard.holder(directory)
        let building = holder.map { $0.builderRuns != false } ?? false
        if let holder, !building {
            lines.append("\(prefix) pid \(holder.pid) holds it since \(Self.date(holder.since)) for a build whose builder has not started: it fetches what to install, or waits for an idle moment with \(Self.place(spec.platform))")
        }
        let record = ToolCacheBuildRecord.read(files.buildRecord)
        if let holder, building {
            let suspended = record.flatMap { $0.suspended ? $0.suspendedAt : nil }.map { ", suspended since \(Self.date($0))" } ?? ""
            let builder = record?.sealerVM.map { "sealing builder VM \($0)" } ?? "builder VM \(holder.builderVM)"
            lines.append("\(prefix) a build is running in pid \(holder.pid) (\(builder), started \(Self.date(holder.since))\(suspended))")
        } else if let identity = toolCacheFileIdentity(image) {
            switch ToolCacheLock.read(files.lockFile) {
            case .missing:
                lines.append("\(prefix) was not built by sand (no lock file); sand uses it as it is and never replaces it")
            case .unreadable(let reason):
                lines.append("\(prefix) its lock file cannot be read (\(reason)); sand uses it as it is")
            case .lock(let lock):
                lockFile = lock
                if lock.image.inode != identity.inode {
                    lines.append("\(prefix) was replaced by hand (its lock file describes another file); sand uses it as it is and never builds over it")
                } else if lock.fingerprint != spec.fingerprint, unbuildable == nil {
                    lines.append("\(prefix) the config changed since the last build; sand rebuilds it")
                } else {
                    lines.append("\(prefix) \(Self.built(lock, refresh: spec.refresh))")
                    lines += Self.givenLines(spec, lock)
                    lines += leftOut(lock, sources: sources).map { "\(prefix) \($0)" }
                }
            }
        } else if unbuildable == nil {
            lines.append("\(prefix) \(Self.notBuiltYet(onDemand: onDemand, platform: spec.platform))")
        }
        if let unbuildable, !building {
            if unbuildable.isWarning {
                issues.append(.init(severity: .warning, message: unbuildable.text))
            } else {
                lines.append(unbuildable.text)
            }
        }
        if let attempt = ToolCacheAttempt.read(directory), attempt.fingerprint == spec.fingerprint, attempt.state == .failed, attempt.step == "facts" {
            var line = "\(prefix) not built yet, and nothing is wrong: sand first needs the macOS version of a VM image that uses this cache, which it reads the first time a VM boots from that image; sand run does that by itself and then builds the cache when the Mac is idle, or run sand prepare again while sand is stopped"
            if attempt.sandVersion == ImageFactsStore.runningSandVersion, let retryAt = attempt.retryAt {
                line += "; next check at \(Self.date(retryAt))"
            }
            lines.append(line)
        } else if let attempt = ToolCacheAttempt.read(directory), attempt.fingerprint == spec.fingerprint, attempt.state == .failed {
            var line = "\(prefix) last build failed at \(Self.date(attempt.startedAt)) \(ToolCacheBuildFailure.phrase(attempt.step)): \(attempt.reason ?? "no reason recorded")"
            if attempt.sandVersion != ImageFactsStore.runningSandVersion {
                line += "; another version of sand recorded it, so it does not hold this one back"
            } else if attempt.parked {
                line += "; it failed this way \(attempt.failures) times, so sand tries again only once GitHub's list or the config changes"
            } else if let retryAt = attempt.retryAt {
                line += "; next try at \(Self.date(retryAt))"
            }
            if attempt.step == "empty image", spec.platform == .macOS {
                line += "; make the empty image once with: \(ToolCacheImageMaker.templateCommand(files, name: spec.name)); sand then clones it and never runs diskutil"
            }
            lines.append(line)
        }
        if let attempt = ToolCacheAttempt.read(directory), attempt.fingerprint == spec.fingerprint, attempt.state == .cancelled, let hint = attempt.hint {
            lines.append("\(prefix) the last build was stopped part way at \(Self.date(attempt.startedAt)) \(ToolCacheBuildFailure.phrase(attempt.step)): \(attempt.reason ?? "no reason recorded"); \(hint)")
        }
        if ToolCacheGuard.holder(directory) == nil {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
            let kept = record.flatMap { $0.fingerprint == spec.fingerprint && FileManager.default.fileExists(atPath: $0.newImage) ? $0 : nil }
            // Tart keeps a suspended VM's saved state in its folder until a resume restores it.
            let suspended = kept.flatMap { kept in
                kept.suspended && FileManager.default.fileExists(atPath: ToolCacheSuspension.Order.stateFile(tartHome: disk.detector.tartHome, vm: kept.builderVM).path) ? kept : nil
            }
            if let suspended {
                let since = suspended.suspendedAt.map { " since \(Self.date($0))" } ?? ""
                let total = DoctorJobs.describe(.seconds(Int(suspended.suspendedSeconds)))
                let otherwise = spec.halfWritten.map { "; a build that cannot be resumed starts again from an empty image, because \($0)" } ?? ""
                lines.append("\(prefix) the builder \(suspended.builderVM) is suspended at \(suspended.stepRunning ?? "a step boundary")\(since) (\(suspended.suspends) suspends, \(total) suspended in all), with \(URL(fileURLWithPath: suspended.newImage).lastPathComponent) and its saved state on disk; the next start resumes it\(otherwise)")
            } else if let kept {
                let left = "\(prefix) a build stopped part way at \(kept.stepRunning ?? "a step boundary") left \(URL(fileURLWithPath: kept.newImage).lastPathComponent)"
                if kept.sealerVM != nil {
                    lines.append("\(left) after the builder that ran \(spec.operatorSteps) ended; the next build seals it in a fresh builder without running \(spec.operatorSteps) again")
                } else if let halfWritten = spec.halfWritten {
                    lines.append("\(left); the next build starts again from an empty image, because \(halfWritten), and keeps the downloads")
                } else {
                    lines.append("\(left) with \(kept.stepsDone.filter { $0 != ToolCacheBuildRecord.prepare }.count) steps done; the next build picks it up from its build record")
                }
            }
            let keptShare = suspended?.share
            var left = names.filter { name in
                let path = files.folder.appendingPathComponent(name).path
                return (files.isNewImage(name) && path != kept?.newImage) || (files.isShare(name) && path != keptShare)
            }
            if record != nil, kept == nil {
                left.append(URL(fileURLWithPath: files.buildRecord).lastPathComponent)
            }
            if !left.isEmpty {
                lines.append("\(prefix) a stopped build left \(left.sorted().joined(separator: ", ")); the next start removes them")
            }
        }
        if spec.platform == .macOS, FileManager.default.fileExists(atPath: files.template), let problem = ToolCacheImageMaker.problem(files.template) {
            issues.append(.init(severity: .warning, message: "\(prefix) the template is not an empty image sand can use: \(problem), so every build fails at the empty image; delete it and make it again with: \(ToolCacheImageMaker.templateCommand(files, name: spec.name))"))
        }
        let vms = disk.vmsDirectory.path
        if let imageVolume = disk.volume(image), let vmsVolume = disk.volume(vms), imageVolume != vmsVolume {
            issues.append(.init(severity: .warning, message: "\(prefix) its folder is not on the same volume as Tart's VMs in \(vms), so its clones cannot be made; \(spec.platform.title) VMs boot without the tool cache."))
        }
        if let path = spec.dotComTokenPath {
            var info = stat()
            if stat(path, &info) != 0 {
                issues.append(.init(severity: .warning, message: "host.caches.dotComTokenPath \(path) does not exist; builds ask api.github.com without a token."))
            } else if info.st_mode & 0o077 != 0 {
                issues.append(.init(severity: .warning, message: "host.caches.dotComTokenPath \(path) can be read by group or others (mode \(String(info.st_mode & 0o777, radix: 8))); chmod 600 it."))
            }
        }
        if let lock = lockFile, let sizes = lock.sizes, let free = capacity(files.folder) {
            let used = sizes.usedBytes
            let margin = ToolCacheLimits().margin
            let kept = diskReserve > margin ? "host.disk.reserve \(ToolCacheBuildCycle.gigabytes(diskReserve))" : "10 GB"
            let wanted = used + max(margin, diskReserve)
            if free < wanted {
                issues.append(.init(severity: .warning, message: "\(prefix) its volume has \(ToolCacheBuildCycle.gigabytes(free)) free, less than the last build used plus \(kept) (\(ToolCacheBuildCycle.gigabytes(wanted))); the next build may fail for space."))
            }
        }
        return (lines, issues)
    }

    // Per image of the VMs that take the cache, as far as its facts know its macOS version, the entries its guests
    // leave out because they need a newer macOS.
    private func leftOut(_ lock: ToolCacheLock, sources: [Config.VMSource]) -> [String] {
        let facts = ImageFactsStore.standard(stateDirectory: stateDirectory)
        return sources.compactMap { source in
            guard let key = ImageFactsStore.key(for: source, detector: disk.detector), let version = facts.load(key)?.macOS else {
                return nil
            }
            let left = (lock.toolCache ?? []).compactMap { entry -> String? in
                guard let minimum = entry.minimumOS, !MachOMinimum.runs(minimum, on: version) else {
                    return nil
                }
                let parts = entry.entry.split(separator: "/")
                return "\(parts.prefix(2).joined(separator: " ")) (needs \(minimum))"
            }
            return left.isEmpty ? nil : "VMs of image \(source.resolvedSource) (macOS \(version)) leave out \(left.joined(separator: ", "))"
        }
    }

    // What sits in host.caches.tools under no cache's name, the single image of the old default folder that came
    // before named caches, and a cache's image for an Ubuntu version that no Linux VM taking it runs. sand neither uses
    // nor deletes them, so doctor names them for the operator to remove. A cache that a Linux VM of an image with
    // unknown facts takes may still use any Ubuntu image, so none of its images is named.
    static func unownedLines(
        _ config: Config, oldDefaultRoot: String = Config.expandPath(HostConfig.Caches.defaultTools), guest: (Config.VM) -> GuestOS?, facts: (Config.VMSource) -> ImageFacts?
    ) -> [String] {
        let catalog = config.toolCacheCatalog
        let owned = Set(catalog.definedNames.map { $0.lowercased() })
        func entries(_ folder: String, where keep: (String) -> Bool) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix(".") && keep($0) }.sorted()
                .map { (folder as NSString).appendingPathComponent($0) }
        }
        let root = catalog.root
        let line = { (path: String) in "tool caches: \(path) belongs to no tool cache in this config; sand neither uses nor deletes it" }
        var lines = entries(root) { !owned.contains($0.lowercased()) }.map(line)
        if URL(fileURLWithPath: oldDefaultRoot).standardized.path != URL(fileURLWithPath: root).standardized.path {
            lines += entries(oldDefaultRoot) { $0.hasPrefix("macos-arm64.") }.map(line)
        }
        let linux = config.resolvedRunnerTypes.compactMap(\.vm).filter { guest($0) == .linux }
        for folder in entries(root, where: { owned.contains($0.lowercased()) }) {
            let name = URL(fileURLWithPath: folder).lastPathComponent
            let takers = linux.filter { vm in vm.resolvedToolCaches.contains { $0.builds && $0.name.lowercased() == name.lowercased() } }
            let platforms = takers.map { facts($0.source) }
            guard !platforms.contains(where: { $0?.sudo == nil || $0?.toolCachePlatform(guest: .linux) == nil }) else {
                continue
            }
            let served = Set(platforms.compactMap { $0?.toolCacheImagePlatform(guest: .linux) })
            let prefix = "linux-\(ToolCacheBuildSpec.architecture)-ubuntu"
            for path in entries(folder, where: { $0.hasPrefix(prefix) && $0.hasSuffix(".img") }) {
                let version = String(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.dropFirst(prefix.count))
                guard ToolCachePlatform.isUbuntuVersion(version), !served.contains(.ubuntu(version)) else {
                    continue
                }
                lines.append("tool caches: \(path) is the image of \(name) for Ubuntu \(version), which no Linux VM that takes \(name) runs; sand neither uses nor deletes it")
            }
        }
        return lines
    }

    // What jobs get from a built cache, what its steps asked for that they do not get, and its commands as the last
    // build found them.
    static func givenLines(_ spec: ToolCacheBuildSpec, _ lock: ToolCacheLock) -> [String] {
        var lines: [String] = []
        let name = spec.name
        if let exported = lock.exported {
            let env = exported.env.keys.sorted()
            let commands = exported.commands.keys.sorted()
            let entries = exported.toolCache.map { StepText.escaped($0) }
            var line = "toolCaches.\(name) (built \(date(lock.builtAt))): jobs get \(env.isEmpty ? "no variables" : env.joined(separator: ", ")), "
                + "\(commands.isEmpty ? "no commands" : "the commands " + commands.joined(separator: ", ")), "
                + "and \(entries.isEmpty ? "no tool-cache entries" : "the tool-cache entries " + entries.joined(separator: ", "))."
            let asked = lock.steps == nil ? [] : (lock.notSuggested ?? []).map { StepText.quoted($0.name ?? $0.path ?? "") } + (lock.executables ?? []).map { StepText.quoted($0.folder) }
                + (lock.suggested?.env ?? [:]).keys.sorted()
            if !asked.isEmpty {
                line += " The steps also asked for \(asked.joined(separator: ", ")), which jobs do not get"
                let copy = (lock.suggested?.env ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
                line += copy.isEmpty ? "." : "; lines you can copy: \(copy.joined(separator: "; "))"
            }
            lines.append(line)
        }
        let checked = Dictionary((lock.checked ?? []).map { ($0.value, $0) }, uniquingKeysWith: { first, _ in first })
        for command in spec.commands.keys.sorted() {
            guard let value = spec.commands[command] else {
                continue
            }
            if checked[value]?.exists == false {
                lines.append("toolCaches.\(name).commands.\(command) was not found in the last build")
            } else if checked[value]?.inside == false {
                lines.append("toolCaches.\(name).commands.\(command) led outside the cache volume in the last build")
            } else if lock.exported?.commands[command] != value {
                lines.append("toolCaches.\(name).commands.\(command) was added after the last build and has not been checked yet")
            }
        }
        return lines
    }

    static func built(_ lock: ToolCacheLock, refresh: ToolCacheBuildSpec.Refresh) -> String {
        var from = lock.defaults.value
        if let commit = lock.defaults.commit {
            from = "\(lock.defaults.repository ?? ToolCacheResolver.runnerImages)@\(commit.prefix(7))"
            let toolsets = Set(lock.toolsets?.values.map { $0 } ?? []).sorted { (ToolCacheResolver.toolsetNumber($0) ?? 0) < (ToolCacheResolver.toolsetNumber($1) ?? 0) }
            if !toolsets.isEmpty {
                from += " (\(toolsets.joined(separator: ", ")))"
            }
        }
        if let majors = lock.majors, !majors.isEmpty {
            from += " for macOS \(ToolCacheBuildCycle.majorsText(majors))"
        }
        var archives = "action archives \(lock.actions.release?.tag ?? "none")"
        var counts: [String] = []
        if let count = lock.actions.archives {
            counts.append("\(count) archives")
        }
        if !lock.actions.removed.isEmpty {
            counts.append("\(lock.actions.removed.count) removed")
        }
        if !lock.actions.added.isEmpty {
            counts.append("\(lock.actions.added.count) added")
        }
        if !lock.actions.skipped.isEmpty {
            counts.append("\(lock.actions.skipped.count) skipped")
        }
        if !counts.isEmpty {
            archives += " (\(counts.joined(separator: ", ")))"
        }
        let next = refresh.seconds.map { "next refresh check \(date(lock.checkedAt.addingTimeInterval(TimeInterval($0))))" } ?? "refresh: never"
        var took = ""
        if let running = lock.runningSeconds, let limit = lock.buildTimeout {
            took = " in \(DoctorJobs.describe(.seconds(Int(running)))) of a \(ToolCacheBuildSpec.durationText(TimeInterval(limit))) limit"
            if let downloads = lock.downloadSeconds {
                took += " (downloads \(DoctorJobs.describe(.seconds(Int(downloads)))))"
            }
        }
        return "built \(date(lock.builtAt))\(took) from \(from): \(lock.toolSummary); \(archives); \(next)"
    }
}
