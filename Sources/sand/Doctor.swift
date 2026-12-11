import ArgumentParser
import Foundation

struct StderrOutputStream: TextOutputStream {
    mutating func write(_ string: String) {
        if let data = string.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}

@available(macOS 15.0, *)
struct Doctor: AsyncParsableCommand {
    @OptionGroup
    var logLevel: LogLevelOptions
    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @Flag(name: .long, help: "Also read the queued jobs on each github server and show the route each would get. Sends only GET requests, plus the token mint every run makes.")
    var jobs = false

    func run() async throws {
        let allowedRoot = try RootCheck.check("doctor")
        var stderr = StderrOutputStream()
        var issues = await collectIssues { message in
            print(message, to: &stderr)
        }
        if let allowedRoot {
            issues.insert(.init(severity: .warning, message: allowedRoot), at: 0)
        }
        var configFound = true
        if case .notFound = ConfigLocation.lookup(config) {
            configFound = false
        }
        print(Self.heading(issues: issues, configFound: configFound), to: &stderr)
        for issue in issues {
            print("- [\(issue.severity.rawValue)] \(issue.message)", to: &stderr)
        }
        if issues.contains(where: { $0.severity == .error }) {
            throw ExitCode(1)
        }
    }

    static func heading(issues: [ConfigValidationIssue], configFound: Bool = true) -> String {
        if issues.isEmpty {
            return "Your system is ready to run sand."
        }
        if configFound, let warnings = ConfigValidationIssue.warningsPhrase(ifValid: issues) {
            return "Your system is ready to run sand, \(warnings):"
        }
        return "sand doctor found issues:"
    }

    private func collectIssues(_ report: (String) -> Void) async -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let dependencies = ["tart", "ssh", "scp"]
        let stateDirectory = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
        let serving = ServingSand.find(stateDirectory: stateDirectory)
        let version = DoctorVersion.current(readingContent: !serving.isEmpty)
        report("sand doctor checks:")
        ([version.line] + serving.compactMap(version.line(for:))).map(DoctorJobs.printable).forEach(report)
        report("- dependencies: \(dependencies.joined(separator: ", "))")
        let missing = DependencyChecker.missingCommands(dependencies)
        if !missing.isEmpty {
            issues.append(.init(severity: .error, message: DependencyChecker.missingMessage(missing)))
        } else {
            let tart = await checkTartHealth()
            if tart.isEmpty {
                report("- tart works: tart list ran without an error")
            }
            issues += tart
        }
        let location = ConfigLocation.lookup(config)
        report("- config at \(Config.expandPath(location.looked))")
        if missing.isEmpty, let configPath = try? location.path() {
            issues += await SSHVerifyCheck.doctor(configPath: Config.expandPath(configPath), runner: SystemProcessRunner(), report: report)
        }
        let parks = DoctorParks(stateDirectory: stateDirectory)
        let tartVersion = missing.isEmpty ? await SSHVerifyCheck.tartVersion(SystemProcessRunner()) : nil
        if jobs {
            let session = GitHubTransport.makeDemandSession()
            issues += await checkConfig(
                location, jobs: JobCheck(session: session, clock: .system, stateDirectory: stateDirectory), parks: parks, tartVersion: tartVersion, report: report
            )
            session.finishTasksAndInvalidate()
        } else {
            issues += await checkConfig(location, parks: parks, tartVersion: tartVersion, report: report)
        }
        return issues
    }

    private func checkTartHealth() async -> [ConfigValidationIssue] {
        do {
            let runner = SystemProcessRunner()
            _ = try await runner.run(executable: "tart", arguments: ["list"], wait: true)
            return []
        } catch {
            return [ConfigValidationIssue(severity: .error, message: "tart command failed to run. Verify Tart is installed and working.")]
        }
    }

    struct JobCheck {
        let session: URLSessionProtocol
        let clock: DemandClock
        let stateDirectory: URL?
    }

    func checkConfig(
        _ location: ConfigLocation,
        jobs: JobCheck? = nil,
        toolCacheDisk: ToolCacheDisk = ToolCacheDisk(detector: GuestOSDetector()),
        parks: DoctorParks? = nil,
        tartVersion: String? = nil,
        report: (String) -> Void = { _ in }
    ) async -> [ConfigValidationIssue] {
        parks?.lines.forEach(report)
        let stateDirectory = jobs?.stateDirectory ?? OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
        let facts = ImageFactsStore.standard(stateDirectory: stateDirectory)
        let loaded = loadConfig(location, facts: facts)
        var issues = location.unreadIssues + loaded.issues + (parks?.issues ?? [])
        var keys = GitHubAppKeys()
        if let config = loaded.config {
            let detector = toolCacheDisk.detector
            await Self.hostLines(config, detector: GuestOSDetector(), facts: facts, host: .thisMac).forEach(report)
            let toolCache = toolCacheDisk.doctorReport(config, facts: facts)
            toolCache.lines.forEach { report("- \($0)") }
            issues += toolCache.issues
            let reserve = HostDisk.make(config: config, only: [], detector: detector, facts: facts, reading: SystemDiskReading())?.limit.reserveBytes ?? 0
            let builds = ToolCacheDoctor(disk: toolCacheDisk, stateDirectory: stateDirectory, diskReserve: Int64(reserve), tartVersion: tartVersion).report(config)
            builds.lines.forEach { report("- \($0)") }
            ToolCacheDoctor.unownedLines(
                config, guest: { detector.guest(for: $0) }, facts: { source in ImageFactsStore.key(for: source, detector: detector).flatMap { facts.load($0) } }
            ).forEach { report("- \($0)") }
            issues += builds.issues
            let checked = await checkAppKeys(config, validationIssues: issues, report: report)
            issues += checked.issues
            keys = checked.keys
            issues += await Self.checkScriptSecrets(config, validationIssues: issues, report: report)
        }
        guard let jobs else {
            return issues
        }
        let detector = GuestOSDetector()
        let checked = await DoctorJobs.afterConfigCheck(
            config: loaded.config,
            issues: issues,
            session: jobs.session,
            auth: { try DoctorJobs.appAuth($0, keys: keys) },
            guest: { detector.guest(for: $0) },
            notPulled: { detector.notPulled($0) },
            version: ImageFactsStore.versionReader(facts, detector: detector),
            clock: jobs.clock,
            stateDirectory: jobs.stateDirectory,
            memory: (.thisMac, detector)
        )
        checked.lines.forEach(report)
        return issues + checked.issues
    }

    // What sand may take from this Mac and how many of each type fit in it now.
    static func hostLines(_ config: Config, detector: GuestOSDetector, facts: ImageFactsStore?, host: HostFacts, reading: HostReading = SystemHostReading(), diskReading: DiskReading = SystemDiskReading()) async -> [String] {
        let outside = reading.pages().map { OutsideUse.mb(pages: $0, processes: reading.vmProcesses(tartHome: detector.tartHome)) }
        var lines = memoryLines(config, detector: detector, host: host, outsideMb: outside)
        lines += CorePlan(config: config, detector: detector, host: host).doctorLines
        let disk = HostDisk.make(config: config, only: [], detector: detector, facts: facts, reading: diskReading)
        if let disk {
            lines.append("- \(await disk.startLine(measured: true))")
        } else {
            lines.append("- disk: \(HostDisk.unlimitedLine)")
        }
        return lines
    }

    static func memoryLines(_ config: Config, detector: GuestOSDetector, host: HostFacts, outsideMb: Int? = nil) -> [String] {
        guard let limit = config.memoryLimit(on: host) else {
            return ["- memory: \(MemoryPlan.unlimitedLine)"]
        }
        return MemoryPlan(config: config, detector: detector, limit: limit, outsideMb: outsideMb).doctorLines
    }

    func loadConfig(_ location: ConfigLocation, facts: ImageFactsStore?) -> (config: Config?, issues: [ConfigValidationIssue]) {
        let path: String
        switch location {
        case .given(let given), .found(let given, _):
            path = Config.expandPath(given)
        case .notFound:
            return (nil, [ConfigValidationIssue(severity: .warning, message: "No config file at \(location.looked); pass --config to check one.")])
        }
        do {
            let config = try Config.loadForCommand(path: path)
            let detector = GuestOSDetector()
            let validator = ConfigValidator(detector: detector)
            var issues = validator.validate(config)
            issues.append(contentsOf: ConfigValidator.deprecationIssues(config))
            issues.append(contentsOf: validator.validateMacOSGuests(config))
            issues.append(contentsOf: ConfigValidator.versionLookalikeIssues(config, only: [], detector: detector, facts: facts))
            let reading = SystemHostReading()
            let outside = reading.pages().map { OutsideUse.mb(pages: $0, processes: reading.vmProcesses(tartHome: detector.tartHome)) }
            issues.append(contentsOf: validator.validateMemory(config, detector: detector, host: .thisMac, outsideMb: outside))
            issues.append(contentsOf: ConfigValidator.diskIssues(config, detector: detector, facts: facts))
            issues.append(contentsOf: ConfigFileSafety.issues(for: config, at: path))
            issues.append(contentsOf: Self.checkRunnerCacheAssets(config))
            issues.append(contentsOf: Self.checkRunnerShare(config))
            return (config, issues)
        } catch {
            let problems = (error as? CommandFailure)?.problems ?? [error.localizedDescription]
            return (nil, problems.map { ConfigValidationIssue(severity: .error, message: $0) })
        }
    }

    static func checkRunnerShare(_ config: Config, tar: String = "/usr/bin/tar") -> [ConfigValidationIssue] {
        let vms = config.vmsInstallingRunner(types: config.resolvedRunnerTypes)
        guard vms.contains(where: { $0.runnerCache == .linked }), !FileManager.default.isExecutableFile(atPath: tar) else {
            return []
        }
        return [.init(severity: .error, message: "vm.runnerCache: linked unpacks the runner on this Mac with \(tar), which is missing or not executable.")]
    }

    // Loads each key the way `sand run` does, so a key store problem shows up before the daemon starts. The keys are
    // kept only for --jobs. An entry that already has a validation error is skipped.
    func checkAppKeys(_ config: Config, validationIssues: [ConfigValidationIssue], report: (String) -> Void) async -> (issues: [ConfigValidationIssue], keys: GitHubAppKeys) {
        let failed = validationIssues.filter { $0.severity == .error }.map(\.message)
        var issues: [ConfigValidationIssue] = []
        var keys = GitHubAppKeys()
        for var use in GitHubAppKeys.uses(in: config) {
            use.owners.removeAll { owner in failed.contains { $0.hasPrefix("\(owner.label): ") } }
            guard !use.owners.isEmpty else {
                continue
            }
            report("- GitHub App key for \(use.names.joined(separator: ", ")) from \(use.source.setting) (\(use.source.location))")
            keys = await keys.adding([use]) { line in
                issues.append(.init(severity: .error, message: line))
            }
        }
        return (issues, keys)
    }

    // Reads each secret the way sand run does and says only how long it is. An entry that already has a validation
    // error is skipped.
    static func checkScriptSecrets(
        _ config: Config,
        validationIssues: [ConfigValidationIssue],
        runner: PrivateKeyCommand = PrivateKeyCommand(),
        report: (String) -> Void
    ) async -> [ConfigValidationIssue] {
        let failed = validationIssues.filter { $0.severity == .error }.map(\.message)
        var issues: [ConfigValidationIssue] = []
        for entry in config.script where !failed.contains(where: { $0.hasPrefix("\(entry.label): ") }) {
            for name in entry.secretNames {
                guard let secret = entry.secrets[name] else {
                    continue
                }
                do {
                    let value = try await ScriptSecretLoader.load(secret, runner: runner)
                    report("- secret \(name) of \(entry.label) from \(secret.setting) (\(secret.location)): \(value.utf8.count) bytes")
                } catch {
                    report("- secret \(name) of \(entry.label) from \(secret.setting) (\(secret.location))")
                    issues.append(.init(severity: .error, message: ScriptSecretLoader.failureLine(entry: entry, name: name, secret: secret, error)))
                }
            }
        }
        return issues
    }

    static func checkRunnerCacheAssets(_ config: Config) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let fileManager = FileManager.default
        let vms = config.vmsInstallingRunner(types: config.resolvedRunnerTypes).filter { $0.runnerCache != .off }
        for hostPath in ConfigValidator.unique(vms.map { $0.runnerCacheFolder.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            guard !hostPath.isEmpty else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: hostPath, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            guard let entries = try? fileManager.contentsOfDirectory(atPath: hostPath) else {
                continue
            }
            let hasRunnerAsset = entries.contains { name in
                name.hasPrefix("actions-runner-") && name.hasSuffix(".tar.gz")
            }
            if !hasRunnerAsset {
                issues.append(.init(
                    severity: .warning,
                    message: "Runner cache directory has no actions-runner-*.tar.gz at \(hostPath); sand will download the runner on first boot."
                ))
            }
        }
        return issues
    }

}
