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

    func validate(_ config: Config) -> [ConfigValidationIssue] {
        var issues = config.keyIssues
        if config.runners.isEmpty, config.runnerTypes.isEmpty {
            issues.append(.init(severity: .error, message: "runners must not be empty."))
            return issues
        }
        issues.append(contentsOf: validateRunners(config.runners))
        return issues
    }

    private func validateRunners(_ runners: [Config.RunnerConfig]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var seenNames = Set<String>()
        // Each runner's VM is named after the runner and deleted before every clone,
        // so it must never share a name with a local source image. Tart VMs are directories,
        // and macOS volumes are case-insensitive by default, so names are compared lowercased.
        let runnerCacheDirs = runners.filter { $0.provisioner.type == .github }.map {
            $0.vm.cache?.hostPath ?? Config.Cache.defaultHostPath
        }
        let localSourceNames = Set(runners.compactMap { $0.vm.source.type == .local ? $0.vm.source.name?.lowercased() : nil })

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
            validateVM(runner.vm, issues: &runnerIssues)
            validateProvisioner(runner.provisioner, issues: &runnerIssues)
            if let healthCheck = runner.healthCheck {
                validateHealthCheck(healthCheck, issues: &runnerIssues)
            }
            validateRunnerCache(runner, issues: &runnerIssues)
            validateMountsAvoidRunnerCache(runner.vm.mounts, cacheDirs: runnerCacheDirs, issues: &runnerIssues)
            validatePrivateKeyPermissions(runner.provisioner, issues: &runnerIssues)
            issues.append(contentsOf: runnerIssues.map {
                ConfigValidationIssue(
                    severity: $0.severity,
                    message: "\(label): \($0.message)"
                )
            })
        }
        issues.append(contentsOf: validateSharedImageRefresh(runners))

        return issues
    }

    // Entries whose guest is unknown are left out, so this can miss an overcommit but never invents one.
    func validateMacOSGuests(_ config: Config, detector: GuestOSDetector) -> [ConfigValidationIssue] {
        let macOS = config.runners.filter { detector.guest(for: $0.vm) == .macos }
        guard macOS.count > Self.macOSGuestsPerHost else {
            return []
        }
        let names = macOS.map(\.name).joined(separator: ", ")
        return [.init(
            severity: .warning,
            message: "runners \(names) boot macOS guests, but a Mac runs at most \(Self.macOSGuestsPerHost) macOS VMs at a time; the others fail to boot and keep retrying."
        )]
    }

    private func validateSoftnet(_ run: Config.RunOptions, issues: inout [ConfigValidationIssue]) {
        if !run.softnet, !run.softnetAllow.isEmpty || !run.softnetBlock.isEmpty {
            issues.append(.init(severity: .error, message: "vm.run.softnetAllow/softnetBlock require vm.run.softnet: true."))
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
    }

    private func validateVM(_ vm: Config.VM, issues: inout [ConfigValidationIssue]) {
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
        if vm.ssh.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(severity: .error, message: "vm.ssh.password must not be empty."))
        }
        if vm.ssh.port <= 0 || vm.ssh.port > 65_535 {
            issues.append(.init(severity: .error, message: "vm.ssh.port must be between 1 and 65535."))
        }
        if let connectMaxRetries = vm.ssh.connectMaxRetries, connectMaxRetries <= 0 {
            issues.append(.init(severity: .error, message: "vm.ssh.connectMaxRetries must be greater than 0."))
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

    private func validateSharedImageRefresh(_ runners: [Config.RunnerConfig]) -> [ConfigValidationIssue] {
        var images: [String] = []
        var runnersByImage: [String: [Config.RunnerConfig]] = [:]
        for runner in runners where runner.vm.source.type == .oci {
            let image = Tart.normalizeOCI(runner.vm.source.resolvedSource)
            if runnersByImage[image] == nil {
                images.append(image)
            }
            runnersByImage[image, default: []].append(runner)
        }
        return images.compactMap { image in
            let sharing = runnersByImage[image] ?? []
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

    private func validateHealthCheck(_ healthCheck: Config.HealthCheck, issues: inout [ConfigValidationIssue]) {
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
            if github.appId <= 0 {
                issues.append(.init(severity: .error, message: "provisioner.config.appId must be greater than 0."))
            }
            if github.organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.organization must not be empty."))
            }
            if github.runnerName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.runnerName must not be empty."))
            }
            let keyPath = github.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if keyPath.isEmpty {
                issues.append(.init(severity: .error, message: "provisioner.config.privateKeyPath must not be empty."))
            } else if !FileManager.default.fileExists(atPath: keyPath) {
                issues.append(.init(severity: .error, message: "Private key not found at \(keyPath)."))
            }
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

    private func validateRunnerCache(_ runner: Config.RunnerConfig, issues: inout [ConfigValidationIssue]) {
        guard let cache = runner.vm.cache else {
            return
        }
        if runner.provisioner.type != .github {
            issues.append(.init(
                severity: .warning,
                message: "vm.cache is set but provisioner is not github; cache will be ignored."
            ))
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
    }

    private func validateMountsAvoidRunnerCache(
        _ mounts: [Config.DirectoryMount],
        cacheDirs: [String],
        issues: inout [ConfigValidationIssue]
    ) {
        var seen = Set<[String]>()
        let uniqueCacheDirs = cacheDirs.filter { seen.insert(Self.resolvedComponents($0)).inserted }
        for mount in mounts where mount.mode != .ro {
            for cacheDir in uniqueCacheDirs where Self.path(mount.hostPath, contains: cacheDir) {
                let expandedCacheDir = Config.expandPath(cacheDir)
                issues.append(.init(
                    severity: .warning,
                    message: "vm.mounts \(mount.hostPath) is writable and contains the runner cache \(expandedCacheDir); a job could plant a runner tarball that later runs trust. Set mode: ro, or move vm.cache.host elsewhere."
                ))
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
        guard provisioner.type == .github, let github = provisioner.github else {
            return
        }
        let keyPath = github.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var info = stat()
        guard !keyPath.isEmpty, stat(keyPath, &info) == 0 else {
            return
        }
        let permissions = info.st_mode & 0o777
        if permissions & 0o077 != 0 {
            let mode = String(permissions, radix: 8)
            issues.append(.init(
                severity: .warning,
                message: "provisioner.config.privateKeyPath is accessible by other users (mode \(mode)); run chmod 600 \(keyPath)."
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
