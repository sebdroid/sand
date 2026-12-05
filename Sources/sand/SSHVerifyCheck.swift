import Foundation

/// What `sand doctor` checks for vm.ssh.verify: a Tart whose `exec` command can run the setup. `tart exec` came in
/// 2.27.0, and 2.27.1 and 2.27.2 ended every call after one second. sand itself needs macOS 15, past the macOS 14 that
/// `tart exec` needs on the host, so the host needs no check of its own.
enum SSHVerifyCheck {
    static let minimumTart = [2, 27, 3]

    /// The entries that use the guest agent, by mode, named the way validation names them.
    static func entries(in config: Config) -> [Config.SSH.Verify: [String]] {
        var found: [Config.SSH.Verify: [String]] = [:]
        for runner in config.runners {
            found[runner.vm.ssh.resolvedVerify, default: []].append("runner \(runner.name)")
        }
        for type in config.resolvedRunnerTypes {
            guard let vm = type.vm else {
                continue
            }
            found[vm.ssh.resolvedVerify, default: []].append("runnerType \(type.name)")
        }
        found[.off] = nil
        return found
    }

    static func needsTart(_ config: Config) -> Bool {
        !entries(in: config).isEmpty
    }

    /// One issue when the Tart version is unknown or too old: an error when an entry requires the setup, a warning
    /// when every entry falls back.
    static func issues(config: Config, tartVersion: String?) -> [ConfigValidationIssue] {
        let entries = entries(in: config)
        guard !entries.isEmpty else {
            return []
        }
        let version = tartVersion.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let parsed = version.flatMap(parse), !isOlder(parsed, than: minimumTart) {
            return []
        }
        let required = entries[.required] ?? []
        let severity: ConfigValidationIssue.Severity = required.isEmpty ? .warning : .error
        let names = required.isEmpty ? entries[.auto] ?? [] : required
        let mode = required.isEmpty ? "auto" : "required"
        let found: String
        if let version, !version.isEmpty {
            found = parse(version) == nil ? "tart --version printed '\(version)', which sand cannot compare" : "Tart \(version) is older"
        } else {
            found = "tart --version printed no version"
        }
        let consequence = required.isEmpty
            ? "each of their VMs will fall back to password login without a host key check"
            : "their VMs will not start"
        return [.init(
            severity: severity,
            message: "vm.ssh.verify: \(mode) (\(ConfigValidator.list(names))) runs its setup with tart exec, which needs Tart 2.27.3 or later, but \(found); \(consequence)."
        )]
    }

    /// The doctor's step: nothing when no entry of the config at `configPath` uses the guest agent, otherwise one
    /// line of what is checked and the issues found.
    static func doctor(configPath: String, runner: ProcessRunning, report: (String) -> Void) async -> [ConfigValidationIssue] {
        guard let config = try? Config.loadForCommand(path: configPath), needsTart(config) else {
            return []
        }
        report("- tart exec for vm.ssh.verify")
        return issues(config: config, tartVersion: await tartVersion(runner))
    }

    static func tartVersion(_ runner: ProcessRunning) async -> String? {
        let result = try? await runner.run(executable: "tart", arguments: ["--version"], wait: true)
        return result?.stdout.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    static func parse(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".").map { Int($0) }
        guard parts.count >= 2, parts.allSatisfy({ $0 != nil }) else {
            return nil
        }
        return parts.compactMap { $0 }
    }

    static func isOlder(_ version: [Int], than minimum: [Int]) -> Bool {
        for index in 0..<max(version.count, minimum.count) {
            let lhs = index < version.count ? version[index] : 0
            let rhs = index < minimum.count ? minimum[index] : 0
            if lhs != rhs {
                return lhs < rhs
            }
        }
        return false
    }
}
