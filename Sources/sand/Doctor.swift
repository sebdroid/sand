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
    @Option(name: .shortAndLong, help: "Config file to check (default: \(Config.defaultPath)).")
    var config: String?
    @Flag(name: .long, help: "Also read the queued jobs on each github server and show the route each would get. Sends only GET requests, plus the token mint every run makes.")
    var jobs = false

    func run() async throws {
        var stderr = StderrOutputStream()
        let issues = await collectIssues { message in
            print(message, to: &stderr)
        }
        let errors = issues.filter { $0.severity == .error }
        if issues.isEmpty {
            print("Your system is ready to run sand.", to: &stderr)
            return
        }
        print("sand doctor found issues:", to: &stderr)
        for issue in issues {
            print("- [\(issue.severity.rawValue)] \(issue.message)", to: &stderr)
        }
        if !errors.isEmpty {
            throw ExitCode(1)
        }
    }

    private func collectIssues(_ report: (String) -> Void) async -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let dependencies = ["tart", "ssh", "scp"]
        report("sand doctor checks:")
        report("- dependencies: \(dependencies.joined(separator: ", "))")
        let missing = DependencyChecker.missingCommands(dependencies)
        if !missing.isEmpty {
            issues.append(.init(severity: .error, message: DependencyChecker.missingMessage(missing)))
        } else {
            report("- tart command health")
            issues.append(contentsOf: await checkTartHealth())
        }
        let configPath = Config.expandPath(config ?? Config.defaultPath)
        report("- config at \(configPath)")
        let loaded = loadConfig(at: configPath, explicit: config != nil)
        issues.append(contentsOf: loaded.issues)
        if jobs {
            let session = GitHubTransport.makeDemandSession()
            let detector = GuestOSDetector()
            let checked = await DoctorJobs.afterConfigCheck(
                config: loaded.config,
                issues: loaded.issues,
                session: session,
                auth: DoctorJobs.appAuth,
                guest: { detector.guest(for: $0) },
                clock: .system,
                stateDirectory: OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
            )
            session.finishTasksAndInvalidate()
            checked.lines.forEach(report)
            issues.append(contentsOf: checked.issues)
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

    func checkConfig(at path: String, explicit: Bool) -> [ConfigValidationIssue] {
        loadConfig(at: path, explicit: explicit).issues
    }

    func loadConfig(at path: String, explicit: Bool) -> (config: Config?, issues: [ConfigValidationIssue]) {
        if !explicit, !FileManager.default.fileExists(atPath: path) {
            return (nil, [ConfigValidationIssue(severity: .warning, message: "No config file at \(path); pass --config to check one.")])
        }
        do {
            let config = try Config.loadForCommand(path: path)
            let detector = GuestOSDetector()
            let validator = ConfigValidator(detector: detector)
            var issues = validator.validate(config)
            issues.append(contentsOf: validator.validateMacOSGuests(config, detector: detector))
            issues.append(contentsOf: checkRunnerCacheAssets(config))
            issues.append(contentsOf: Self.checkRunnerShare(config))
            return (config, issues)
        } catch {
            let problems = (error as? CommandFailure)?.problems ?? [error.localizedDescription]
            return (nil, problems.map { ConfigValidationIssue(severity: .error, message: $0) })
        }
    }

    static func checkRunnerShare(_ config: Config, tar: String = "/usr/bin/tar") -> [ConfigValidationIssue] {
        let vms = config.runners.filter { $0.provisioner.type == .github }.map(\.vm) + config.resolvedRunnerTypes.compactMap(\.vm)
        guard vms.contains(where: { $0.cache?.sharesRunner == true }), !FileManager.default.isExecutableFile(atPath: tar) else {
            return []
        }
        return [.init(severity: .error, message: "vm.cache.share unpacks the runner on this Mac with \(tar), which is missing or not executable.")]
    }

    private func checkRunnerCacheAssets(_ config: Config) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let fileManager = FileManager.default
        for runner in config.runners where runner.provisioner.type == .github {
            guard let cache = runner.vm.cache else { continue }
            let hostPath = cache.hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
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
