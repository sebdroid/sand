import Foundation

struct ConfigValidationIssue: Equatable, Sendable {
    enum Severity: String, Sendable {
        case warning
        case error
    }

    let severity: Severity
    let message: String
}

final class ConfigValidator {
    static let macOSGuestsPerHost = 2

    let detector: GuestOSDetector?

    // Without a detector only vm.guest tells a guest's OS, which keeps validation free of the host's Tart state.
    init(detector: GuestOSDetector? = nil) {
        self.detector = detector
    }

    func guest(for vm: Config.VM) -> GuestOS? {
        detector?.guest(for: vm) ?? vm.guestOverride
    }

    func validate(_ config: Config) -> [ConfigValidationIssue] {
        var issues = config.keyIssues + Self.hostIssues(config)
        if config.runners.isEmpty, config.runnerTypes.isEmpty, config.github.isEmpty, config.script.isEmpty {
            issues.append(.init(severity: .error, message: "runners must not be empty."))
            return issues
        }
        let types = config.resolvedRunnerTypes
        issues.append(contentsOf: validateRunners(config.runners, types: types))
        issues.append(contentsOf: validateSharedImageRefresh(
            config.runners.map { ($0.name, $0.vm) } + types.compactMap { type in type.vm.map { (type.name, $0) } }
        ))
        issues.append(contentsOf: validateRunnerTypes(config, types: types))
        issues.append(contentsOf: validateAppNames(config))
        issues.append(contentsOf: validateSharedToolCacheImages(config, types: types))
        issues.append(contentsOf: missingToolCacheImages(runners: config.runners, types: types))
        return issues
    }

    static func hostIssues(_ config: Config) -> [ConfigValidationIssue] {
        guard let host = config.host else {
            return []
        }
        var messages: [String] = []
        switch host.memory {
        case .invalid(let text):
            messages.append("host.memory must be a map of use, reserve and liveCheck, or unlimited; '\(text)' is neither.")
        case .limited(let memory):
            messages += amountIssues(memory.use, key: "host.memory.use", kind: .memory, mustBePositive: true)
            messages += amountIssues(memory.reserve, key: "host.memory.reserve", kind: .memory, mustBePositive: false)
            if let liveCheck = memory.liveCheck, LiveCheck(rawValue: liveCheck) == nil {
                messages.append("host.memory.liveCheck must be all, onDemand or off; '\(liveCheck)' is none of them.")
            }
        case .unlimited, nil:
            break
        }
        switch host.cores {
        case .invalid(let text):
            messages.append("host.cores must be a map of use and reserve, or unlimited; '\(text)' is neither.")
        case .limited(let cores):
            messages += amountIssues(cores.use, key: "host.cores.use", kind: .cores, mustBePositive: true)
            messages += amountIssues(cores.reserve, key: "host.cores.reserve", kind: .cores, mustBePositive: false)
        case .unlimited, nil:
            break
        }
        switch host.disk {
        case .invalid(let text):
            messages.append("host.disk must be a map of use and reserve, or unlimited; '\(text)' is neither.")
        case .limited(let disk):
            messages += amountIssues(disk.use, key: "host.disk.use", kind: .storage, mustBePositive: true)
            messages += amountIssues(disk.reserve, key: "host.disk.reserve", kind: .storage, mustBePositive: false)
        case .unlimited, nil:
            break
        }
        return messages.map { .init(severity: .error, message: $0) }
    }

    private static func amountIssues(_ text: String?, key: String, kind: HostAmount.Kind, mustBePositive: Bool) -> [String] {
        guard let text else {
            return []
        }
        switch HostAmount.parse(text, as: kind) {
        case .failure(let error):
            return ["\(key) \(error)."]
        case .success(let amount):
            return mustBePositive && [.bytes(0), .percent(0), .count(0)].contains(amount) ? ["\(key) must be more than 0."] : []
        }
    }

    // GitHub does not document the format of a client ID, so it is only checked for being text without spaces.
    static func appIssues(appId: Int?, clientId: String?, prefix: String) -> [String] {
        switch (appId, clientId) {
        case (nil, nil):
            return ["set one of \(prefix)appId and \(prefix)clientId."]
        case (.some, .some):
            return ["\(prefix)appId and \(prefix)clientId are both set; set only one of them."]
        case let (appId?, nil):
            return appId <= 0 ? ["\(prefix)appId must be greater than 0."] : []
        case let (nil, clientId?):
            return clientId.isEmpty || clientId.contains(where: \.isWhitespace) ? ["\(prefix)clientId must be non-empty text without spaces."] : []
        }
    }

    // An App ID and a client ID give sand two Apps, even when GitHub knows them as one.
    private func validateAppNames(_ config: Config) -> [ConfigValidationIssue] {
        var servers: [String] = []
        var byNumber: [String: [String]] = [:]
        var byClientId: [String: [String]] = [:]
        func add(_ label: String, serverUrl: String?, app: GitHubApp?) {
            guard let app, let server = try? GitHubHost(serverUrl: serverUrl).webURL else {
                return
            }
            if !servers.contains(server) {
                servers.append(server)
            }
            switch app {
            case .appId:
                byNumber[server, default: []].append(label)
            case .clientId:
                byClientId[server, default: []].append(label)
            }
        }
        for (index, server) in config.github.enumerated() {
            add(config.githubLabel(index), serverUrl: server.serverUrl, app: server.app)
        }
        for runner in config.runners {
            if runner.provisioner.type == .github, let github = runner.provisioner.github {
                add("runner \(runner.name)", serverUrl: github.serverUrl, app: github.app)
            }
        }
        return servers.compactMap { server in
            guard let numbers = byNumber[server], let clientIds = byClientId[server] else {
                return nil
            }
            return .init(severity: .warning, message: "on \(server), the App of \(Self.list(numbers)) is named by appId and the App of \(Self.list(clientIds)) by clientId. sand cannot tell whether these are the same App, so they share no token and no rate-limit hold; if they are, name it the same way everywhere.")
        }
    }

    // Each runner's VM is named after the runner and deleted before every clone,
    // so it must never share a name with a local source image. Tart VMs are directories,
    // and macOS volumes are case-insensitive by default, so names are compared lowercased.
    static func localSourceNames(_ vms: [Config.VM]) -> Set<String> {
        Set(vms.compactMap { $0.source.type == .local ? $0.source.name?.lowercased() : nil })
    }

    static func toolCacheBuildImages(runners: [Config.RunnerConfig], types: [Config.ResolvedRunnerType]) -> [String] {
        var seen = Set<String>()
        return (runners.map(\.vm) + types.compactMap(\.vm)).filter { $0.toolCache?.builds == true }.compactMap { $0.toolCache?.activeImage }
            .filter { seen.insert($0).inserted }
    }

    static func toolCacheImages(
        runners: [Config.RunnerConfig],
        types: [Config.ResolvedRunnerType],
        where uses: (Config.VM) -> Bool = { _ in true }
    ) -> [String] {
        var seen = Set<String>()
        let images = (runners.map(\.vm) + types.compactMap(\.vm)).filter(uses).compactMap { $0.toolCache?.activeImage }
        return images.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted }
    }

    // A missing image is the host's state, not a mistake in the file, so it is said once and never refuses a start.
    // Only macOS VMs clone it, an image with ':' already has its error, and an image sand builds is missing until then.
    private func missingToolCacheImages(runners: [Config.RunnerConfig], types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        Self.toolCacheImages(runners: runners, types: types, where: { guest(for: $0) != .linux && $0.toolCache?.builds != true })
            .filter { !$0.contains(":") && !FileManager.default.fileExists(atPath: $0) }
            .map { .init(severity: .warning, message: "vm.toolCache.image \($0) does not exist yet; macOS VMs boot without the tool cache until it does.") }
    }

    static func runnerCacheDirs(runners: [Config.RunnerConfig], types: [Config.ResolvedRunnerType]) -> [(path: String, shared: Bool)] {
        let vms = runners.filter { $0.provisioner.type == .github }.map(\.vm) + types.compactMap(\.vm)
        return vms.map { ($0.cache?.hostPath ?? Config.Cache.defaultHostPath, $0.cache?.sharesRunner == true) }
    }

    private func validateRunners(_ runners: [Config.RunnerConfig], types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var seenNames = Set<String>()
        let runnerCacheDirs = Self.runnerCacheDirs(runners: runners, types: types)
        let toolCacheImages = Self.toolCacheImages(runners: runners, types: types)
        let toolCacheBuildImages = Self.toolCacheBuildImages(runners: runners, types: types)
        let localSourceNames = Self.localSourceNames(runners.map(\.vm) + types.compactMap(\.vm))

        for runner in runners {
            let trimmedName = runner.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmedName.isEmpty ? "runner <unnamed>" : "runner \(trimmedName)"
            if trimmedName.isEmpty {
                issues.append(.init(severity: .error, message: "runner name must not be empty."))
            } else if !seenNames.insert(trimmedName.lowercased()).inserted {
                issues.append(.init(severity: .error, message: "runner name must be unique: \(trimmedName)."))
            }
            if let stopAfter = runner.stopAfter, stopAfter <= 0 {
                issues.append(.init(
                    severity: .warning,
                    message: "\(label): stopAfter is \(stopAfter); sand will exit immediately."
                ))
            }
            var runnerIssues: [ConfigValidationIssue] = []
            if let preRun = runner.preRun, preRun.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                runnerIssues.append(.init(severity: .error, message: "preRun must not be empty when provided."))
            }
            if let postRun = runner.postRun, postRun.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                runnerIssues.append(.init(severity: .error, message: "postRun must not be empty when provided."))
            }
            if localSourceNames.contains(runner.name.lowercased()) {
                runnerIssues.append(.init(severity: .error, message: "runner name must differ from every local vm.source.name."))
            }
            validateCapacity(runner, issues: &runnerIssues)
            runnerIssues += Self.parkIssues(after: runner.parkAfter, for: runner.parkFor, resolvedAfter: runner.parkAfter, stopAfter: runner.stopAfter != nil)
            validateVM(runner.vm, issues: &runnerIssues)
            validateProvisioner(runner.provisioner, issues: &runnerIssues)
            if let healthCheck = runner.healthCheck {
                validateHealthCheck(healthCheck, issues: &runnerIssues)
            }
            validateRunnerCache(runner.vm, github: runner.provisioner.type == .github, issues: &runnerIssues)
            validateMountsAvoidRunnerCache(runner.vm.mounts, cacheDirs: runnerCacheDirs, issues: &runnerIssues)
            validateMountsAvoidToolCache(runner.vm.mounts, images: toolCacheImages, buildImages: toolCacheBuildImages, issues: &runnerIssues)
            validatePrivateKeyPermissions(runner.provisioner, issues: &runnerIssues)
            issues.append(contentsOf: runnerIssues.map {
                ConfigValidationIssue(
                    severity: $0.severity,
                    message: "\(label): \($0.message)"
                )
            })
        }
        return issues
    }

    private func validateCapacity(_ runner: Config.RunnerConfig, issues: inout [ConfigValidationIssue]) {
        if let warm = runner.warm, warm != 0, warm != 1 {
            issues.append(.init(severity: .error, message: "warm must be 0 or 1, not \(warm)."))
        }
        if let maxRunners = runner.maxRunners {
            if maxRunners <= 0 {
                issues.append(.init(severity: .error, message: "maxRunners must be greater than 0."))
            } else if maxRunners < runner.resolvedWarm {
                issues.append(.init(severity: .error, message: "maxRunners (\(maxRunners)) must not be below warm (\(runner.resolvedWarm))."))
            }
        }
        Self.checkDuration(runner.idleTimeout, key: "idleTimeout", label: nil, issues: &issues)
        guard runner.isOnDemand else {
            if runner.idleTimeout != nil {
                issues.append(.init(severity: .warning, message: "idleTimeout has no effect, since this entry keeps \(runner.resolvedWarm) warm and boots none on demand."))
            }
            return
        }
        let capacity = "warm: \(runner.resolvedWarm), maxRunners: \(runner.resolvedMaxRunners)"
        if runner.stopAfter != nil {
            issues.append(.init(severity: .error, message: "stopAfter cannot be combined with on-demand VMs (\(capacity)); remove one of them."))
        }
        switch runner.provisioner.type {
        case .script:
            issues.append(.init(severity: .error, message: "on-demand VMs (\(capacity)) need a github provisioner; a script runner has no job queue to read."))
        case .github:
            if runner.provisioner.github?.resolvedRegistration == .token {
                issues.append(.init(severity: .error, message: "on-demand VMs (\(capacity)) need provisioner.config.registration: jit."))
            }
        }
    }

    // A warm VM whose guest is not known yet counts as macOS, as MacOSSlots counts it, but only a known macOS guest
    // makes an error, since an image pulled later may still turn out to be Linux.
    func validateMacOSGuests(_ config: Config, only: [String] = []) -> [ConfigValidationIssue] {
        struct Warm {
            let name: String
            let count: Int
            let guest: GuestOS?
        }
        let routes = config.routes(guest: guest(for:)).filter { Config.serves($0.name, only: only) }
        let runners = config.runners.filter { Config.serves($0.name, only: only) && $0.resolvedWarm > 0 }
        let typeRoutes = routes.filter { if case .runnerType = $0.source { return true } else { return false } }
        let types = config.resolvedRunnerTypes
        let scripts: [Warm] = config.script.compactMap { entry in
            guard entry.resolvedWarm > 0, Config.serves(entry.name, only: only), let type = config.scriptRunnerType(entry), let vm = types[type].vm else {
                return nil
            }
            return Warm(name: entry.label, count: entry.resolvedWarm, guest: guest(for: vm))
        }
        let warm = (runners.map { Warm(name: "runner \($0.name)", count: $0.resolvedWarm, guest: guest(for: $0.vm)) }
            + typeRoutes.filter { $0.warm > 0 }.map { Warm(name: $0.title, count: $0.warm, guest: $0.guest) }
            + scripts)
        let known = warm.filter { $0.guest == .macos }
        let unknown = warm.filter { $0.guest == nil }
        let knownTotal = known.reduce(0) { $0 + $1.count }
        let total = knownTotal + unknown.reduce(0) { $0 + $1.count }
        let limit = Self.macOSGuestsPerHost
        let names = Self.list(warm.filter { $0.guest != .linux }.map(\.name))
        var issues: [ConfigValidationIssue] = []
        if knownTotal > limit {
            issues.append(.init(
                severity: .error,
                message: "warm macOS VMs (\(Self.list(known.map(\.name)))) add up to \(knownTotal), but a Mac runs at most \(limit) macOS VMs at a time. Lower warm, or make some of them on demand, so that at most \(limit) are warm."
            ))
        } else if total > limit {
            let they = unknown.count == 1 ? "it boots" : "they boot"
            issues.append(.init(
                severity: .warning,
                message: "warm VMs that may boot macOS (\(names)) add up to \(total), but a Mac runs at most \(limit) macOS VMs at a time. sand cannot tell the guest of \(Self.list(unknown.map(\.name))) yet. If \(they) macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it."
            ))
        }
        let onDemand = Self.unique(routes.filter { $0.isOnDemand && $0.guest != .linux }.map(\.name))
        if total >= limit, !onDemand.isEmpty {
            issues.append(.init(
                severity: .warning,
                message: "warm macOS VMs (\(names)) take every macOS slot, so the on-demand macOS runners of \(Self.list(onDemand)) never boot while they run. Lower warm, or make some of them on demand, to leave a slot free."
            ))
        }
        return issues
    }

    // Every issue is a warning, since the Mac that checks may not be the host. Nothing is checked while host.memory is
    // unlimited or a host value is an error.
    func validateMemory(_ config: Config, detector: GuestOSDetector, host: HostFacts = .thisMac, only: [String] = [], outsideMb: Int? = nil, outsideAssumed: Bool = false) -> [ConfigValidationIssue] {
        guard Self.hostIssues(config).isEmpty else {
            return []
        }
        let memory = config.memoryLimit(on: host).map { MemoryPlan(config: config, detector: detector, limit: $0, only: only, outsideMb: outsideMb, outsideAssumed: outsideAssumed).issues } ?? []
        return memory + CorePlan(config: config, detector: detector, host: host, only: only).issues
    }

    // What sand already takes on disk against host.disk.use, read on this Mac.
    static func diskIssues(_ config: Config, only: [String] = [], detector: GuestOSDetector, reading: DiskReading = SystemDiskReading()) -> [ConfigValidationIssue] {
        let total = reading.totalBytes(at: detector.tartHome.deletingLastPathComponent()) ?? 0
        guard hostIssues(config).isEmpty, let use = config.diskLimit(totalBytes: total)?.useBytes else {
            return []
        }
        let caches = HostDisk.caches(config: config, only: only, guest: { detector.guest(for: $0) })
        let held = HostDisk.heldBeforeBoots(caches: caches, reading: reading, tartHome: detector.tartHome)
        guard held.totalBytes >= use else {
            return []
        }
        return [.init(severity: .warning, message: "cached images and caches on this Mac already take \(DiskText.describe(held.totalBytes)), more than host.disk.use \(DiskText.describe(use)); sand boots nothing until they shrink.")]
    }

    private func validateSoftnet(_ run: Config.RunOptions, issues: inout [ConfigValidationIssue]) {
        if !run.softnet, !run.softnetAllow.isEmpty || !run.softnetBlock.isEmpty {
            issues.append(.init(severity: .error, message: "vm.run.softnetAllow/softnetBlock require vm.run.softnet: true."))
        }
        if !run.softnet, run.softnetBlockHost == true {
            issues.append(.init(severity: .error, message: "vm.run.softnetBlockHost requires vm.run.softnet: true."))
        }
        for (key, entries) in [("softnetAllow", run.softnetAllow), ("softnetBlock", run.softnetBlock)] {
            for entry in entries {
                if entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues.append(.init(severity: .error, message: "vm.run.\(key) entries must not be empty."))
                } else if entry.contains(",") {
                    issues.append(.init(severity: .error, message: "vm.run.\(key) entry must not contain a comma: \(entry)."))
                }
            }
        }
        for entry in SoftnetHostBlock.ineffectiveAllows(run) {
            issues.append(.init(
                severity: .warning,
                message: "vm.run.softnetAllow entry '\(entry)' opens nothing while vm.run.softnetBlockHost is on, because the built-in block on the Mac outranks it. To let jobs reach one service on the Mac, allow its port, such as 'out proto tcp @host port 8080', or set softnetBlockHost: false."
            ))
        }
    }

    static func isPlainUserName(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter || first == "_", name.count <= 64 else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    func validateVM(_ vm: Config.VM, issues: inout [ConfigValidationIssue]) {
        switch vm.source.type {
        case .oci:
            if (vm.source.image ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "vm.source.image is required for OCI sources."))
            }
        case .local:
            if (vm.source.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "vm.source.name is required for local sources."))
            }
        }
        if let refresh = vm.source.refresh {
            if let policy = vm.source.refreshPolicy {
                if vm.source.type == .local, policy != .never {
                    issues.append(.init(severity: .warning, message: "vm.source.refresh only applies to oci sources and is ignored for local sources."))
                }
            } else {
                issues.append(.init(
                    severity: .error,
                    message: "vm.source.refresh must be never, always or an interval, not '\(refresh)'. An interval is \(ConfigDuration.acceptedForms)"
                ))
            }
        }

        if let guest = vm.guest, vm.guestOverride == nil {
            issues.append(.init(severity: .error, message: "vm.guest must be macos or linux, not '\(guest)'."))
        }

        if let ramGb = vm.hardware?.ramGb, ramGb <= 0 {
            issues.append(.init(severity: .error, message: "vm.hardware.ramGb must be greater than 0."))
        }
        if let cpuCores = vm.hardware?.cpuCores, cpuCores <= 0 {
            issues.append(.init(severity: .error, message: "vm.hardware.cpuCores must be greater than 0."))
        }
        if let display = vm.hardware?.display {
            if display.width <= 0 || display.height <= 0 {
                issues.append(.init(severity: .error, message: "vm.hardware.display width/height must be greater than 0."))
            }
        }
        if let diskSizeGb = vm.diskSizeGb, diskSizeGb <= 0 {
            issues.append(.init(severity: .error, message: "vm.diskSizeGb must be greater than 0."))
        }
        if let rootDiskOpts = vm.run.rootDiskOpts, rootDiskOpts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(severity: .error, message: "vm.run.rootDiskOpts must not be empty when set."))
        }
        validateSoftnet(vm.run, issues: &issues)

        if vm.ssh.user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(severity: .error, message: "vm.ssh.user must not be empty."))
        }
        if vm.ssh.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, vm.ssh.resolvedVerify != .required {
            issues.append(.init(severity: .error, message: "vm.ssh.password must not be empty unless vm.ssh.verify is required."))
        }
        if vm.ssh.resolvedVerify != .off, !vm.ssh.user.isEmpty, !Self.isPlainUserName(vm.ssh.user) {
            issues.append(.init(severity: .error, message: "vm.ssh.user '\(vm.ssh.user)' may hold only letters, digits, '.', '_' and '-', and must start with a letter or '_', because vm.ssh.verify \(vm.ssh.resolvedVerify.rawValue) passes it to the guest to install the login key. Set vm.ssh.verify: off to keep this user name."))
        }
        if vm.ssh.port <= 0 || vm.ssh.port > 65_535 {
            issues.append(.init(severity: .error, message: "vm.ssh.port must be between 1 and 65535."))
        }
        if let connectMaxRetries = vm.ssh.connectMaxRetries, connectMaxRetries <= 0 {
            issues.append(.init(severity: .error, message: "vm.ssh.connectMaxRetries must be greater than 0."))
        }
        if let agentTimeout = vm.ssh.agentTimeout {
            if ConfigDuration(agentTimeout) == nil {
                issues.append(.init(severity: .error, message: "vm.ssh.agentTimeout must be an interval, not '\(agentTimeout)'. An interval is \(ConfigDuration.acceptedForms)"))
            } else if vm.ssh.resolvedVerify == .off {
                issues.append(.init(severity: .warning, message: "vm.ssh.agentTimeout has no effect with vm.ssh.verify: off, which never waits for the guest agent."))
            }
        }
        if let toolCache = vm.toolCache {
            validateToolCache(toolCache, issues: &issues)
            if vm.diskSizeGb != nil, toolCache.activeImage != nil, guest(for: vm) != .linux {
                issues.append(.init(
                    severity: .warning,
                    message: "vm.diskSizeGb does not grow a macOS guest's own disk while vm.toolCache attaches a disk, because the Tart guest agent grows that disk at boot only when no other APFS disk is attached, so the guest keeps its image's disk size. Use an image with a larger disk, or set vm.toolCache.enabled: false for this VM."
                ))
            }
        }

        for mount in vm.mounts {
            let hostPath = mount.hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if hostPath.isEmpty {
                issues.append(.init(severity: .error, message: "vm.mounts.host must not be empty."))
            } else {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: hostPath, isDirectory: &isDirectory), !isDirectory.boolValue {
                    issues.append(.init(severity: .error, message: "vm.mounts.host must be a directory: \(hostPath)."))
                }
            }
            let resolvedName = Config.resolveMountName(hostPath: mount.hostPath, name: mount.name)
            validateMountName(resolvedName, label: "vm.mounts.name", issues: &issues)
            if mount.mode == nil {
                issues.append(.init(
                    severity: .warning,
                    message: "vm.mounts \(resolvedName) has no mode and defaults to rw; jobs can leave files that later jobs read. Set mode: ro, or mode: rw to share writes on purpose."
                ))
            }
        }
    }

    private func validateSharedImageRefresh(_ entries: [(name: String, vm: Config.VM)]) -> [ConfigValidationIssue] {
        var images: [String] = []
        var entriesByImage: [String: [(name: String, vm: Config.VM)]] = [:]
        for entry in entries where entry.vm.source.type == .oci {
            let image = Tart.normalizeOCI(entry.vm.source.resolvedSource)
            if entriesByImage[image] == nil {
                images.append(image)
            }
            entriesByImage[image, default: []].append(entry)
        }
        return images.compactMap { image in
            let sharing = entriesByImage[image] ?? []
            let policies = sharing.compactMap(\.vm.source.refreshPolicy)
            guard policies.count == sharing.count, let first = policies.first, policies.contains(where: { $0 != first }) else {
                return nil
            }
            let settings = sharing.map { "\($0.name): \($0.vm.source.refresh ?? Config.VMSource.defaultRefresh)" }.joined(separator: ", ")
            return .init(
                severity: .warning,
                message: "runners sharing image \(image) set different vm.source.refresh values (\(settings)); they share one schedule, so the most frequent one applies to all of them."
            )
        }
    }

    func validateHealthCheck(_ healthCheck: Config.HealthCheck, issues: inout [ConfigValidationIssue]) {
        if healthCheck.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(severity: .error, message: "healthCheck.command must not be empty."))
        }
        if healthCheck.interval <= 0 {
            issues.append(.init(severity: .error, message: "healthCheck.interval must be greater than 0."))
        }
        if healthCheck.delay < 0 {
            issues.append(.init(severity: .error, message: "healthCheck.delay must be greater than or equal to 0."))
        }
    }

    private func validateProvisioner(_ provisioner: Config.Provisioner, issues: inout [ConfigValidationIssue]) {
        switch provisioner.type {
        case .script:
            let script = provisioner.script?.run.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if script.isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.run must not be empty for script provisioner."))
            }
        case .github:
            guard let github = provisioner.github else {
                issues.append(.init(severity: .error, message: "provisioner.config is required for github provisioner."))
                return
            }
            for message in Self.appIssues(appId: github.appId, clientId: github.clientId, prefix: "provisioner.config.") {
                issues.append(.init(severity: .error, message: message))
            }
            if github.organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.organization must not be empty."))
            }
            if github.runnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.runnerName must not be empty."))
            }
            validatePrivateKeySource(path: github.privateKeyPath, command: github.privateKeyCommand, prefix: "provisioner.config", issues: &issues)
            do {
                let host = try GitHubHost(serverUrl: github.serverUrl)
                if host.webURL.hasPrefix("http://") {
                    issues.append(.init(severity: .warning, message: "provisioner.config.serverUrl uses http; the GitHub App token and the runner registration token are sent unencrypted."))
                }
            } catch {
                issues.append(.init(severity: .error, message: "provisioner.config.serverUrl \(error)"))
            }
            if let repository = github.repository, repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .warning, message: "provisioner.config.repository is set but empty."))
            }
            if let runnerGroup = github.runnerGroup {
                if runnerGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues.append(.init(severity: .error, message: "provisioner.config.runnerGroup must not be empty when set."))
                }
                if github.repository != nil {
                    issues.append(.init(severity: .error, message: "provisioner.config.runnerGroup requires organization-level registration; remove provisioner.config.repository."))
                }
            }
            if github.resolvedRegistration == .token {
                issues.append(.init(severity: .warning, message: "provisioner.config.registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."))
            }
        }
    }

    // One entry's key source, whose settings sit under `prefix`, such as provisioner.config. Returns the key file when
    // it is the source and can be read.
    @discardableResult
    func validatePrivateKeySource(path: String?, command: [String]?, prefix: String?, issues: inout [ConfigValidationIssue]) -> String? {
        func error(_ message: String) {
            issues.append(.init(severity: .error, message: message))
        }
        let entry = prefix.map { "\($0) " } ?? ""
        let key = { (name: String) in prefix.map { "\($0).\(name)" } ?? name }
        switch (path, command) {
        case (.some, .some):
            error("\(entry)sets both privateKeyPath and privateKeyCommand; set exactly one.")
        case (nil, nil):
            error("\(entry)needs one of privateKeyPath or privateKeyCommand.")
        case let (path?, nil):
            let keyPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if keyPath.isEmpty {
                error("\(key("privateKeyPath")) must not be empty.")
            } else if let problem = Self.privateKeyProblem(keyPath) {
                error(problem)
            } else {
                return keyPath
            }
        case let (nil, command?):
            if command.isEmpty {
                error("\(key("privateKeyCommand")) must not be empty.")
            } else if command[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("\(key("privateKeyCommand"))[0] (the program) must not be empty.")
            }
        }
        return nil
    }

    func validateRunnerCache(_ vm: Config.VM, github: Bool, issues: inout [ConfigValidationIssue]) {
        guard let cache = vm.cache else {
            return
        }
        if !github, cache.sharesRunner {
            issues.append(.init(severity: .error, message: "vm.cache.share needs a github provisioner; a script runner installs no Actions runner."))
        } else if !github {
            issues.append(.init(
                severity: .warning,
                message: "vm.cache is set but provisioner is not github; cache will be ignored."
            ))
        }
        if cache.shareLayout != nil, !cache.sharesRunner {
            issues.append(.init(severity: .error, message: "vm.cache.shareLayout needs vm.cache.share: true, because it only chooses how the guest puts the shared runner together."))
        }
        let hostPath = cache.hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if hostPath.isEmpty {
            issues.append(.init(severity: .error, message: "vm.cache.host must not be empty."))
        } else {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: hostPath, isDirectory: &isDirectory), !isDirectory.boolValue {
                issues.append(.init(
                    severity: .error,
                    message: "vm.cache.host must be a directory: \(hostPath)."
                ))
            }
        }
        if cache.name != nil {
            issues.append(.init(
                severity: .warning,
                message: "vm.cache.name is ignored; the runner cache stays on the host and is copied into each VM."
            ))
        }
        if github, cache.sharesRunner {
            validateRunnerShare(vm, hostPath: hostPath, issues: &issues)
        }
    }

    private func validateRunnerShare(_ vm: Config.VM, hostPath: String, issues: inout [ConfigValidationIssue]) {
        if hostPath.contains(":") {
            issues.append(.init(severity: .error, message: "vm.cache.host must not contain ':' while vm.cache.share is on, because tart run --dir reads ':' as a separator: \(hostPath)."))
        }
        for mount in vm.mounts {
            let name = Config.resolveMountName(hostPath: mount.hostPath, name: mount.name)
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == RunnerShare.name {
                issues.append(.init(severity: .error, message: "vm.mounts name \(name) is the name of the runner share while vm.cache.share is on; give the mount another name."))
            }
        }
        let guest = guest(for: vm)
        if guest == .macos {
            for mount in vm.mounts where mount.mode != .ro {
                issues.append(.init(
                    severity: .error,
                    message: "vm.mounts \(mount.hostPath) is writable while vm.cache.share is on; a macOS guest sees it on the same shared device as the runner, so a job might link a runner file into it and change what later VMs run. Set mode: ro, or turn vm.cache.share off for this VM."
                ))
            }
        }
        if guest == nil {
            let why = detector == nil ? "vm.guest is not set" : "vm.guest is not set and the image is not pulled yet"
            issues.append(.init(
                severity: .warning,
                message: "vm.cache.share: sand cannot tell whether this VM boots macOS or Linux before it starts (\(why)), so it copies the runner in until it can. Set vm.guest to use the share from the first boot."
            ))
        }
    }

    private func validateToolCache(_ toolCache: Config.ToolCache, issues: inout [ConfigValidationIssue]) {
        guard toolCache.isEnabled else {
            return
        }
        // Once expanded, only build: false leaves an enabled cache without an image.
        guard let image = toolCache.image else {
            issues.append(.init(severity: .error, message: "vm.toolCache.build is false, but vm.toolCache.image is not set; name the disk image to clone, or remove build: false to have sand build one."))
            return
        }
        if image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(severity: .error, message: "vm.toolCache.image must not be empty."))
            return
        }
        if image.contains(":") {
            issues.append(.init(severity: .error, message: "vm.toolCache.image must not contain ':', which Tart reads as the start of disk options: \(image)."))
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: image, isDirectory: &isDirectory), isDirectory.boolValue {
            issues.append(.init(severity: .error, message: "vm.toolCache.image must be a disk image file, not a directory: \(image)."))
        }
        if let suffix = ToolCacheFiles.reservedSuffix(of: image) {
            issues.append(.init(severity: .error, message: "vm.toolCache.image must not contain '\(suffix)', which sand uses for the files it keeps next to the image: \(image)."))
        }
        guard toolCache.build == true else {
            let ignored = toolCache.builderKeysSet
            if !ignored.isEmpty {
                let why = toolCache.build == false ? "build is false" : "an image named without build: true is used as it is"
                let keys = ignored.map { "vm.toolCache.\($0)" }
                issues.append(.init(severity: .warning, message: "\(Self.prose(keys)) \(keys.count == 1 ? "is" : "are") ignored, since \(why); sand never builds this image."))
            }
            return
        }
        if let defaults = toolCache.defaults, ToolCacheBuildSpec.Defaults(defaults) == nil {
            issues.append(.init(severity: .error, message: "vm.toolCache.defaults must be github, none, or github@ followed by 7 to 40 lowercase hex characters of an actions/runner-images commit, not '\(defaults)'."))
        }
        for (list, lists) in [("add", toolCache.tools?.add), ("remove", toolCache.tools?.remove)] {
            for key in (lists ?? [:]).keys.sorted() {
                let prefix = "vm.toolCache.tools.\(list).\(key)"
                guard ToolCacheBuildSpec.Tool.named(key) != nil else {
                    let known = ToolCacheBuildSpec.Tool.allCases.map(\.rawValue).sorted().joined(separator: ", ")
                    let message = key.lowercased() == "java"
                        ? "\(prefix): sand does not cache Java, since setup-java downloads from each vendor's own API; the tools are \(known)."
                        : "\(prefix) is not a tool sand caches; the tools are \(known)."
                    issues.append(.init(severity: .error, message: message))
                    continue
                }
                for pattern in lists?[key] ?? [] {
                    if let problem = VersionPattern.problem(pattern.trimmingCharacters(in: .whitespaces)) {
                        issues.append(.init(severity: .error, message: "\(prefix): the version pattern '\(pattern)' \(problem); write it as GitHub's toolset files do, such as 3.12.*."))
                    }
                }
            }
        }
        for action in toolCache.actions?.add ?? [] where ToolCacheBuildSpec.ActionRef(action) == nil {
            issues.append(.init(severity: .error, message: "vm.toolCache.actions.add: '\(action)' is not owner/repo@ref or owner/repo/path@ref."))
        }
        for repository in toolCache.actions?.remove ?? [] where !ToolCacheBuildSpec.ActionRef.isRepository(repository) {
            issues.append(.init(severity: .error, message: "vm.toolCache.actions.remove: '\(repository)' is not owner/repo."))
        }
        if let path = toolCache.actions?.dotComTokenPath, path.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(.init(severity: .error, message: "vm.toolCache.actions.dotComTokenPath must not be empty when set."))
        }
        if let refresh = toolCache.refresh {
            if refresh.trimmingCharacters(in: .whitespaces) == "always" {
                issues.append(.init(severity: .error, message: "vm.toolCache.refresh: always would rebuild the image on every start of sand; use an interval such as 7d, or never."))
            } else if ToolCacheBuildSpec.Refresh(refresh) == nil {
                issues.append(.init(severity: .error, message: "vm.toolCache.refresh must be an interval or never, not '\(refresh)'. An interval is \(ConfigDuration.acceptedForms)"))
            }
        }
        let addsNothing = (toolCache.tools?.add ?? [:]).values.allSatisfy(\.isEmpty) && (toolCache.actions?.add ?? []).isEmpty
            && (toolCache.script ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if toolCache.defaults.flatMap(ToolCacheBuildSpec.Defaults.init) == ToolCacheBuildSpec.Defaults.none, addsNothing {
            issues.append(.init(severity: .warning, message: "vm.toolCache.defaults is none and nothing is added, so sand builds an empty tool cache."))
        }
    }

    // One image is built one way, so every macOS VM that names it must ask for the same contents. Private actions on
    // it can be read by every job of every runner that clones it, which matters once those runners serve different
    // owners or hosts.
    private func validateSharedToolCacheImages(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var entries: [(label: String, vm: Config.VM, readers: [String])] = config.runners.map { runner in
            var readers: [String] = []
            if runner.provisioner.type == .github, let github = runner.provisioner.github {
                readers.append("\(github.organization) on \(Config.githubHostName(serverUrl: github.serverUrl) ?? "github.com")")
            }
            return ("runner \(runner.name)", runner.vm, readers)
        }
        for (index, type) in types.enumerated() {
            guard let vm = type.vm else {
                continue
            }
            var readers: [String] = []
            for server in config.github where config.offeredTypeIndices(server).contains(index) {
                let host = Config.githubHostName(serverUrl: server.serverUrl) ?? "github.com"
                let owners = server.organizations + server.repositories.compactMap { $0.split(separator: "/").first.map(String.init) }
                readers += owners.map { "\($0) on \(host)" }
            }
            entries.append(("runnerType \(type.name)", vm, readers))
        }
        var order: [String] = []
        var byImage: [String: [(label: String, vm: Config.VM, readers: [String])]] = [:]
        for entry in entries where guest(for: entry.vm) != .linux {
            guard let image = entry.vm.toolCache?.activeImage, !image.trimmingCharacters(in: .whitespaces).isEmpty else {
                continue
            }
            if byImage[image] == nil {
                order.append(image)
            }
            byImage[image, default: []].append(entry)
        }
        var issues: [ConfigValidationIssue] = []
        for image in order {
            let group = byImage[image] ?? []
            let keys = group.map { ToolCacheBuildSpec($0.vm.toolCache)?.fingerprint ?? "used as it is" }
            if let different = keys.firstIndex(where: { $0 != keys[0] }) {
                issues.append(.init(
                    severity: .error,
                    message: "vm.toolCache.image \(image) is used by \(group[0].label) and \(group[different].label) with different build, defaults, tools, actions or script; an image is built one way, so give them the same settings or different images."
                ))
                continue
            }
            let addsActions = group.contains { !(ToolCacheBuildSpec($0.vm.toolCache)?.actionsAdd.isEmpty ?? true) }
            var readers: [String] = []
            for reader in group.flatMap(\.readers) where !readers.contains(reader.lowercased()) {
                readers.append(reader.lowercased())
            }
            if addsActions, readers.count > 1 {
                issues.append(.init(
                    severity: .warning,
                    message: "vm.toolCache.actions.add puts actions on \(image), which the runners of \(Self.prose(readers)) all clone; every job of every runner whose VMs use this image can read them, so give runners that must not share private actions an image of their own."
                ))
            }
        }
        // sand names the files it keeps next to a built image from the name without its extension.
        var stems: [String: String] = [:]
        for image in order where byImage[image]?.contains(where: { $0.vm.toolCache?.builds == true }) == true {
            let files = ToolCacheFiles(image: image)
            let key = files.folder.standardizedFileURL.appendingPathComponent(files.stem).path
            if let first = stems[key] {
                issues.append(.init(
                    severity: .error,
                    message: "vm.toolCache.image \(first) and \(image) are built by sand in one folder with the same name before the extension, so their downloads and build files would mix; give one of them another name."
                ))
            } else {
                stems[key] = image
            }
        }
        return issues
    }

    // Every VM clones the image, so a job that could write to it would change what every later job runs. sand builds
    // an image from downloads and folders next to it, so a writable mount anywhere in that folder is refused too.
    func validateMountsAvoidToolCache(_ mounts: [Config.DirectoryMount], images: [String], buildImages: [String] = [], issues: inout [ConfigValidationIssue]) {
        for mount in mounts where mount.mode != .ro {
            for image in images where Self.path(mount.hostPath, contains: image) {
                issues.append(.init(
                    severity: .error,
                    message: "vm.toolCache.image \(image) is inside the writable mount \(mount.hostPath); a job could change the image that every later VM clones. Set mode: ro, or move the image out of the mount."
                ))
            }
            for image in buildImages where !Self.path(mount.hostPath, contains: image) {
                let folder = URL(fileURLWithPath: image).deletingLastPathComponent().path
                if Self.path(folder, contains: mount.hostPath) {
                    issues.append(.init(
                        severity: .error,
                        message: "the writable mount \(mount.hostPath) is inside \(folder), where sand keeps the downloads it builds vm.toolCache.image \(image) from; a job could change what goes onto the image. Set mode: ro, or move the image to a folder of its own."
                    ))
                }
            }
        }
    }

    // With vm.cache.share on, later VMs run the unpacked runner in the cache folder without hashing it again, so a
    // writable mount over any part of that folder is an error rather than a warning.
    func validateMountsAvoidRunnerCache(
        _ mounts: [Config.DirectoryMount],
        cacheDirs: [(path: String, shared: Bool)],
        issues: inout [ConfigValidationIssue]
    ) {
        var order: [[String]] = []
        var unique: [[String]: (path: String, shared: Bool)] = [:]
        for cacheDir in cacheDirs {
            let key = Self.resolvedComponents(cacheDir.path)
            if let seen = unique[key] {
                unique[key] = (seen.path, seen.shared || cacheDir.shared)
            } else {
                order.append(key)
                unique[key] = cacheDir
            }
        }
        for mount in mounts where mount.mode != .ro {
            for cacheDir in order.compactMap({ unique[$0] }) {
                let expandedCacheDir = Config.expandPath(cacheDir.path)
                if Self.path(mount.hostPath, contains: cacheDir.path) {
                    issues.append(cacheDir.shared ? .init(
                        severity: .error,
                        message: "vm.mounts \(mount.hostPath) is writable and contains the runner cache \(expandedCacheDir), whose unpacked runner vm.cache.share hands to later VMs; a job could change the runner they run. Set mode: ro, or move vm.cache.host elsewhere."
                    ) : .init(
                        severity: .warning,
                        message: "vm.mounts \(mount.hostPath) is writable and contains the runner cache \(expandedCacheDir); a job could plant a runner tarball that later runs trust. Set mode: ro, or move vm.cache.host elsewhere."
                    ))
                } else if cacheDir.shared, Self.path(cacheDir.path, contains: mount.hostPath) {
                    issues.append(.init(
                        severity: .error,
                        message: "vm.mounts \(mount.hostPath) is writable and inside the runner cache \(expandedCacheDir), whose unpacked runner vm.cache.share hands to later VMs; a job could change the runner they run. Set mode: ro, or move the mount out of vm.cache.host."
                    ))
                }
            }
        }
    }

    private static func path(_ ancestor: String, contains path: String) -> Bool {
        resolvedComponents(path).starts(with: resolvedComponents(ancestor))
    }

    // Symlinks are resolved on the longest existing prefix, so a cache directory that is
    // not created yet is still compared by its real location.
    private static func resolvedComponents(_ path: String) -> [String] {
        let url = URL(fileURLWithPath: Config.expandPath(path)).standardizedFileURL
        var existing = url
        var missing: [String] = []
        while existing.pathComponents.count > 1, !FileManager.default.fileExists(atPath: existing.path) {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return (existing.resolvingSymlinksInPath().pathComponents + missing).map { $0.lowercased() }
    }

    private func validatePrivateKeyPermissions(_ provisioner: Config.Provisioner, issues: inout [ConfigValidationIssue]) {
        guard provisioner.type == .github, let github = provisioner.github, case let .file(path)? = github.privateKeySource else {
            return
        }
        validatePrivateKeyPermissions(path, key: "provisioner.config.privateKeyPath", issues: &issues)
    }

    static func privateKeyProblem(_ keyPath: String) -> String? {
        fileProblem(keyPath, what: "Private key")
    }

    static func secretFileProblem(_ path: String, name: String) -> String? {
        fileProblem(path, what: "Secret \(name)")
    }

    private static func fileProblem(_ path: String, what: String) -> String? {
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            return "\(what) not found at \(path)."
        }
        if isDirectory.boolValue {
            return "\(what) at \(path) is a directory."
        }
        if !FileManager.default.isReadableFile(atPath: path) {
            return "\(what) at \(path) cannot be read."
        }
        return nil
    }

    func validatePrivateKeyPermissions(_ path: String, key: String, issues: inout [ConfigValidationIssue]) {
        let keyPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        var info = stat()
        guard !keyPath.isEmpty, stat(keyPath, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return
        }
        let permissions = info.st_mode & 0o777
        if permissions & 0o077 != 0 {
            let mode = String(permissions, radix: 8)
            issues.append(.init(
                severity: .warning,
                message: "\(key) is accessible by other users (mode \(mode)); run chmod 600 \(keyPath)."
            ))
        }
    }

    private func validateMountName(_ name: String, label: String, issues: inout [ConfigValidationIssue]) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            issues.append(.init(severity: .error, message: "\(label) must not be empty."))
            return
        }
        if trimmed.contains("/") {
            issues.append(.init(severity: .error, message: "\(label) must not contain '/'."))
        }
        if trimmed.contains(":") {
            issues.append(.init(severity: .error, message: "\(label) must not contain ':'."))
        }
    }
}
