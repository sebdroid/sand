import Foundation

struct ConfigValidationIssue: Equatable, Sendable {
    enum Severity: String, Sendable {
        case warning
        case error
    }

    let severity: Severity
    let message: String

    static func warningsPhrase(ifValid issues: [ConfigValidationIssue]) -> String? {
        guard !issues.isEmpty, !issues.contains(where: { $0.severity == .error }) else {
            return nil
        }
        return issues.count == 1 ? "with 1 warning" : "with \(issues.count) warnings"
    }
}

final class ConfigValidator {
    static let macOSGuestsPerHost = 2
    static let servesNothing = "the config serves nothing: define runnerTypes, and the github or script entries that use them."

    let detector: GuestOSDetector?

    // Without a detector only vm.guest tells a guest's OS, which keeps validation free of the host's Tart state.
    init(detector: GuestOSDetector? = nil) {
        self.detector = detector
    }

    func guest(for vm: Config.VM) -> GuestOS? {
        detector?.guest(for: vm) ?? vm.guestOverride
    }

    func validate(_ config: Config, only: [String] = []) -> [ConfigValidationIssue] {
        var issues = config.keyIssues + Self.hostIssues(config) + Self.runnerCacheFolderIssues(config)
        if config.runnerTypes.isEmpty, config.github.isEmpty, config.script.isEmpty {
            issues.append(.init(severity: .error, message: Self.servesNothing))
            return issues
        }
        let types = config.resolvedRunnerTypes
        issues.append(contentsOf: validateSharedImageRefresh(types.compactMap { type in type.vm.map { (type.name, $0) } }))
        issues.append(contentsOf: validateRunnerTypes(config, types: types, only: only))
        issues.append(contentsOf: validateAppNames(config))
        issues.append(contentsOf: validateToolCaches(config, types: types))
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
        return servers.compactMap { server in
            guard let numbers = byNumber[server], let clientIds = byClientId[server] else {
                return nil
            }
            return .init(severity: .warning, message: "on \(server), the App of \(Self.list(numbers)) is named by appId and the App of \(Self.list(clientIds)) by clientId. sand cannot tell whether these are the same App, so they share no token and no rate-limit hold; if they are, name it the same way everywhere.")
        }
    }

    // Every warm VM is deleted before each clone under its name, so no VM name may be a local source image's name. Tart VMs are directories,
    // and macOS volumes are case-insensitive by default, so names are compared lowercased.
    static func localSourceNames(_ vms: [Config.VM]) -> Set<String> {
        Set(vms.compactMap { $0.source.type == .local ? $0.source.name?.lowercased() : nil })
    }

    static func toolCacheBuildImages(types: [Config.ResolvedRunnerType]) -> [String] {
        var seen = Set<String>()
        return types.compactMap(\.vm).flatMap(\.resolvedToolCaches).filter(\.builds).map(\.image)
            .filter { seen.insert($0).inserted }
    }

    static func toolCacheImages(types: [Config.ResolvedRunnerType]) -> [String] {
        var seen = Set<String>()
        let images = types.compactMap(\.vm).flatMap(\.resolvedToolCaches).map(\.image)
        return images.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seen.insert($0).inserted }
    }

    static func runnerCacheDirs(_ config: Config, types: [Config.ResolvedRunnerType]) -> [(path: String, shared: Bool)] {
        config.vmsInstallingRunner(types: types).filter { $0.runnerCache != .off }.map { ($0.runnerCacheFolder, $0.runnerCache == .linked) }
    }

    // The runner cache is one folder per Mac. vm.cache.host still names it for one release, so long as every VM agrees.
    static func runnerCacheFolderIssues(_ config: Config) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let legacy = config.legacyRunnerCacheHosts
        let oneFolder = "the runner cache is now one folder per Mac, set in host.caches.runner"
        if let runner = config.host?.caches?.runner {
            for host in legacy where host != runner {
                issues.append(.init(severity: .error, message: "vm.cache.host \(host) differs from host.caches.runner \(runner); \(oneFolder)"))
            }
        } else if legacy.count > 1 {
            issues.append(.init(severity: .error, message: "vm.cache.host differs between VMs (\(legacy.joined(separator: ", "))); \(oneFolder)"))
        }
        if !legacy.isEmpty, issues.isEmpty {
            issues.append(.init(severity: .warning, message: "vm.cache.host is now host.caches.runner"))
        }
        guard let (key, path) = config.runnerCacheFolderSetting else {
            return issues
        }
        let folder = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if folder.isEmpty {
            issues.append(.init(severity: .error, message: "\(key) must not be empty."))
            return issues
        }
        if folder.contains(":") {
            issues.append(.init(severity: .error, message: "\(key) must not contain ':', because tart run --dir reads ':' as a separator: \(folder)."))
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), !isDirectory.boolValue {
            issues.append(.init(severity: .error, message: "\(key) must be a directory: \(folder)."))
        }
        return issues
    }

    // A warm VM whose guest is not known yet counts as macOS, as MacOSSlots counts it, but only a known macOS guest
    // makes an error, since an image pulled later may still turn out to be Linux.
    func validateMacOSGuests(_ config: Config, only: [String] = []) -> [ConfigValidationIssue] {
        let routes = config.routes(guest: guest(for:)).filter { Config.serves($0.name, only: only) }
        let warm = warmVMs(config, routes: routes, only: only)
        let known = warm.filter { $0.guest == .macos }
        let unknown = warm.filter { $0.guest == nil }
        let knownTotal = known.reduce(0) { $0 + $1.count }
        let total = knownTotal + unknown.reduce(0) { $0 + $1.count }
        let limit = Self.macOSGuestsPerHost
        let maybeMacOS = warm.filter { $0.guest != .linux }
        let names = Self.list(maybeMacOS.map(\.name))
        let note = Self.warmPerTargetNote(maybeMacOS.compactMap(\.route))
        var issues: [ConfigValidationIssue] = []
        if knownTotal > limit {
            issues.append(.init(
                severity: .error,
                message: "warm macOS VMs (\(Self.list(known.map(\.name)))) add up to \(knownTotal), but a Mac runs at most \(limit) macOS VMs at a time. Lower warm, or make some of them on demand, so that at most \(limit) are warm.\(Self.warmPerTargetNote(known.compactMap(\.route)))"
            ))
        } else if total > limit {
            let they = unknown.count == 1 ? "it boots" : "they boot"
            issues.append(.init(
                severity: .warning,
                message: "warm VMs that may boot macOS (\(names)) add up to \(total), but a Mac runs at most \(limit) macOS VMs at a time. sand cannot tell the guest of \(Self.list(unknown.map(\.name))) yet. If \(they) macOS, some of these VMs wait for a free slot, and the next start of sand refuses this config. Set vm.guest now, or lower warm, to settle it.\(note)"
            ))
        }
        let onDemand = Self.unique(routes.filter { $0.isOnDemand && $0.guest != .linux }.map(\.name))
        if total >= limit, !onDemand.isEmpty {
            issues.append(.init(
                severity: .warning,
                message: "warm macOS VMs (\(names)) take every macOS slot, so the on-demand macOS runners of \(Self.list(onDemand)) never boot while they run. Lower warm, or make some of them on demand, to leave a slot free.\(note)"
            ))
        }
        return issues
    }

    private struct WarmVMs {
        let name: String
        let count: Int
        let guest: GuestOS?
        var route: RunnerRoute? = nil
    }

    private func warmVMs(_ config: Config, routes: [RunnerRoute], only: [String]) -> [WarmVMs] {
        let types = config.resolvedRunnerTypes
        let scripts: [WarmVMs] = config.script.compactMap { entry in
            guard entry.resolvedWarm > 0, Config.serves(entry.name, only: only), let type = config.scriptRunnerType(entry), let vm = types[type].vm else {
                return nil
            }
            return WarmVMs(name: entry.label, count: entry.resolvedWarm, guest: guest(for: vm))
        }
        return routes.filter { $0.warm > 0 }.map { WarmVMs(name: $0.warmTitle, count: $0.warm, guest: $0.guest, route: $0) } + scripts
    }

    // When this holds, validateMacOSGuests already warns that every on-demand route that may boot macOS never boots.
    func warmTakesEveryMacOSSlot(_ config: Config, routes: [RunnerRoute], only: [String]) -> Bool {
        warmVMs(config, routes: routes.filter { Config.serves($0.name, only: only) }, only: only).filter { $0.guest != .linux }.reduce(0) { $0 + $1.count } >= Self.macOSGuestsPerHost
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
    static func diskIssues(_ config: Config, only: [String] = [], detector: GuestOSDetector, facts: ImageFactsStore?, reading: DiskReading = SystemDiskReading()) -> [ConfigValidationIssue] {
        let total = reading.totalBytes(at: detector.tartHome.deletingLastPathComponent()) ?? 0
        guard hostIssues(config).isEmpty, let use = config.diskLimit(totalBytes: total)?.useBytes else {
            return []
        }
        let caches = HostDisk.caches(config: config, only: only, detector: detector, facts: facts)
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

    // A github entry's key source. Returns the key file when it is the source and can be read.
    @discardableResult
    func validatePrivateKeySource(path: String?, command: [String]?, issues: inout [ConfigValidationIssue]) -> String? {
        func error(_ message: String) {
            issues.append(.init(severity: .error, message: message))
        }
        switch (path, command) {
        case (.some, .some):
            error("sets both privateKeyPath and privateKeyCommand; set exactly one.")
        case (nil, nil):
            error("needs one of privateKeyPath or privateKeyCommand.")
        case let (path?, nil):
            let keyPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if keyPath.isEmpty {
                error("privateKeyPath must not be empty.")
            } else if let problem = Self.privateKeyProblem(keyPath) {
                error(problem)
            } else {
                return keyPath
            }
        case let (nil, command?):
            if command.isEmpty {
                error("privateKeyCommand must not be empty.")
            } else if command[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("privateKeyCommand[0] (the program) must not be empty.")
            }
        }
        return nil
    }

    func validateRunnerCache(_ vm: Config.VM, github: Bool, issues: inout [ConfigValidationIssue]) {
        guard github else {
            return
        }
        if vm.cache?.name != nil {
            issues.append(.init(severity: .warning, message: "vm.cache.name is ignored and goes in the next release"))
        }
        guard vm.runnerCache == .linked else {
            return
        }
        for mount in vm.mounts {
            let name = Config.resolveMountName(hostPath: mount.hostPath, name: mount.name)
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == RunnerShare.name {
                issues.append(.init(severity: .error, message: "vm.mounts name \(name) is the name of the runner cache's shared folder; give the mount another name."))
            }
        }
    }

    // Every VM clones the image, so a job that could write to it would change what every later job runs. sand builds
    // an image from downloads and folders next to it, so a writable mount anywhere in that folder is refused too.
    func validateMountsAvoidToolCache(_ mounts: [Config.DirectoryMount], images: [String], buildImages: [String] = [], issues: inout [ConfigValidationIssue]) {
        for mount in mounts where mount.mode != .ro {
            for image in images where Self.path(mount.hostPath, contains: image) {
                issues.append(.init(
                    severity: .error,
                    message: "the tool cache image \(image) is inside the writable mount \(mount.hostPath); a job could change the image that every later VM clones. Set mode: ro, or move the image out of the mount."
                ))
            }
            for image in buildImages where !Self.path(mount.hostPath, contains: image) {
                let folder = URL(fileURLWithPath: image).deletingLastPathComponent().path
                if Self.path(folder, contains: mount.hostPath) {
                    issues.append(.init(
                        severity: .error,
                        message: "the writable mount \(mount.hostPath) is inside \(folder), where sand keeps the downloads it builds the tool cache image \(image) from; a job could change what goes onto the image. Set mode: ro, or move host.caches.tools elsewhere."
                    ))
                }
            }
        }
    }

    // With vm.runnerCache linked, later VMs run the unpacked runner in the cache folder without hashing it again, so a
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
                        message: "vm.mounts \(mount.hostPath) is writable and contains the runner cache \(expandedCacheDir), whose unpacked runner vm.runnerCache: linked hands to later VMs; a job could change the runner they run. Set mode: ro, or move host.caches.runner elsewhere."
                    ) : .init(
                        severity: .warning,
                        message: "vm.mounts \(mount.hostPath) is writable and contains the runner cache \(expandedCacheDir); a job could plant a runner tarball that later runs trust. Set mode: ro, or move host.caches.runner elsewhere."
                    ))
                } else if cacheDir.shared, Self.path(cacheDir.path, contains: mount.hostPath) {
                    issues.append(.init(
                        severity: .error,
                        message: "vm.mounts \(mount.hostPath) is writable and inside the runner cache \(expandedCacheDir), whose unpacked runner vm.runnerCache: linked hands to later VMs; a job could change the runner they run. Set mode: ro, or move the mount out of host.caches.runner."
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
