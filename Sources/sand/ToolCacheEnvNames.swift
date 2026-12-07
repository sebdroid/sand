import Foundation

// What a cache's env and commands may give jobs. A cache's exports reach every program of every job of every type
// that takes the cache, and the workflow never shows them, so names that change how the runner, shells or other
// programs start are refused, and names that change where tools fetch from are warned about.
enum ToolCacheEnvNames {
    enum Group: Sendable, Equatable {
        case path
        case home
        case sandSets
        case runnerReads
        case runnerSets
        case loadOrShell
        case fetchOrTrust

        var severity: ConfigValidationIssue.Severity {
            self == .fetchOrTrust ? .warning : .error
        }

        // Why the name is refused or warned about, as the second sentence of the name-rule message.
        func sentence(_ name: String) -> String {
            switch self {
            case .path: "PATH is written by sand, from commands."
            case .home: "Every login, SSH command and tool in the guest depends on HOME."
            case .sandSets: "sand sets \(name.uppercased()) for the tool cache links."
            case .runnerReads: "It is read by the runner from its own environment and changes how every job runs."
            case .runnerSets: "It is a name the runner sets itself or keeps out of GITHUB_ENV."
            case .loadOrShell: "It changes what programs load or how shells start."
            case .fetchOrTrust: "It changes where tools fetch from or which certificates they trust."
            }
        }
    }

    struct Entry: Sendable, Equatable {
        let name: String
        let prefix: Bool
        let group: Group
    }

    private static func exact(_ group: Group, _ names: [String]) -> [Entry] {
        names.map { Entry(name: $0, prefix: false, group: group) }
    }

    private static func prefixes(_ group: Group, _ names: [String]) -> [Entry] {
        names.map { Entry(name: $0, prefix: true, group: group) }
    }

    static let table: [Entry] = exact(.path, ["PATH"])
        + exact(.home, ["HOME"])
        + exact(.sandSets, ["RUNNER_TOOL_CACHE", "AGENT_TOOLSDIRECTORY", "ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE"])
        + prefixes(.runnerReads, ["ACTIONS_"])
        + exact(.runnerSets, ["NODE_OPTIONS"])
        + prefixes(.runnerSets, ["GITHUB_", "RUNNER_"])
        + exact(.loadOrShell, [
            "BASH_ENV", "ENV", "ZDOTDIR", "SHELLOPTS", "BASHOPTS", "LD_PRELOAD", "LD_LIBRARY_PATH", "DOTNET_STARTUP_HOOKS",
            "DOTNET_ADDITIONAL_DEPS", "CORECLR_ENABLE_PROFILING", "CORECLR_PROFILER", "CORECLR_PROFILER_PATH", "JAVA_TOOL_OPTIONS",
            "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "PYTHONPATH", "PYTHONHOME", "RUBYOPT", "RUBYLIB", "PERL5OPT", "PERL5LIB",
            "XDG_CONFIG_HOME", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "GIT_SSL_NO_VERIFY",
            "NUGET_PLUGIN_PATHS", "NUGET_NETCORE_PLUGIN_PATHS", "NUGET_CREDENTIALPROVIDERS_PATH",
        ])
        + prefixes(.loadOrShell, ["DYLD_", "GIT_CONFIG_"])
        + exact(.fetchOrTrust, [
            "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY", "CURL_CA_BUNDLE", "SSL_CERT_FILE", "SSL_CERT_DIR",
            "REQUESTS_CA_BUNDLE", "NODE_EXTRA_CA_CERTS",
        ])
        + prefixes(.fetchOrTrust, ["NPM_CONFIG_"])

    // Matched ignoring case, an exact entry before any prefix, so RUNNER_TOOL_CACHE gets sand's own message.
    static func group(of name: String) -> Group? {
        let upper = name.uppercased()
        if let entry = table.first(where: { !$0.prefix && $0.name == upper }) {
            return entry.group
        }
        return table.first { $0.prefix && upper.hasPrefix($0.name) }?.group
    }

    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || ("A"..."Z").contains(first) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    private static let reach = "A cache's env reaches every program of every job of every type that takes the cache"
    private static let fleet = "a setting meant for the whole fleet belongs in the image or in preRun."

    static func nameIssue(cache: String, name: String) -> ConfigValidationIssue? {
        let prefix = "toolCaches.\(cache).env:"
        guard isValidName(name) else {
            var message = "\(prefix) \(name) is not a valid name; use A-Z, 0-9 and _, starting with a letter or _. Lower-case names cannot be set in a cache's env."
            if let group = group(of: name) {
                message += " \(group.sentence(name)) \(reach); \(fleet)"
            }
            return .init(severity: .error, message: message)
        }
        guard let group = group(of: name) else {
            return nil
        }
        let message = switch group {
        case .path:
            "\(prefix) PATH cannot be set here; name the programs inside the cache under toolCaches.\(cache).commands, and sand adds them to the end of PATH"
        case .home:
            "\(prefix) HOME cannot be set here; every login, SSH command and tool in the guest depends on it"
        case .sandSets:
            "\(prefix) \(name) is set by sand for the tool cache links, so a cache cannot set it"
        case .runnerReads:
            "\(prefix) \(name) is read by the runner from its own environment and changes how every job runs. \(reach), so it cannot be set here; \(fleet)"
        case .runnerSets:
            "\(prefix) \(name) is a name the runner sets itself or keeps out of GITHUB_ENV. \(reach), so it cannot be set here; \(fleet)"
        case .loadOrShell:
            "\(prefix) \(name) changes what programs load or how shells start. \(reach), so it cannot be set here; \(fleet)"
        case .fetchOrTrust:
            "\(prefix) \(name) changes where tools fetch from or which certificates they trust. \(reach); if this is meant for the whole fleet, as proxy and CA settings often are, it belongs in the image or in preRun."
        }
        return .init(severity: group.severity, message: message)
    }

    static let volume = "${volume}"
    private static let valueCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:,=+@-")
    private static let commandCharacters = valueCharacters.subtracting([":"])
    static let maxValueLength = 1024

    // A literal, or ${volume} alone or followed by a path that stays inside it. The character set is what lets the
    // guest step write each value in single quotes.
    static func valueIssue(cache: String, name: String, value: String) -> ConfigValidationIssue? {
        let prefix = "toolCaches.\(cache).env:"
        let rest = value.hasPrefix(volume) ? String(value.dropFirst(volume.count)) : value
        guard value.count <= maxValueLength, rest.allSatisfy(valueCharacters.contains) else {
            return .init(severity: .error, message: "\(prefix) \(name) may only use A-Z a-z 0-9 _ . / : , = + @ - after an optional leading ${volume}, with no other $, and at most \(maxValueLength) characters")
        }
        guard value.hasPrefix(volume) else {
            return nil
        }
        guard rest.isEmpty || rest.hasPrefix("/") else {
            return .init(severity: .error, message: "\(prefix) \(name) must be ${volume} alone or start with ${volume}/")
        }
        guard !hasDotFolder(rest) else {
            return .init(severity: .error, message: "\(prefix) \(name) uses a . or .. folder after ${volume}; a value under ${volume} must stay inside the volume")
        }
        return nil
    }

    static func tokenIssues(cache: String, env: [String: String], token: String) -> [String] {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return []
        }
        return env.keys.sorted().filter { env[$0]?.contains(token) == true }.map {
            "toolCaches.\(cache).env: \($0) holds the token from host.caches.dotComTokenPath; a cache's env reaches every job, so it cannot hold a token"
        }
    }

    private static func hasDotFolder(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == "." || $0 == ".." }
    }

    // The runner, its shells and checkout run these by name in every job, and macOS volumes ignore case.
    static let refusedCommands: Set<String> = ["bash", "sh", "zsh", "env", "sudo", "ssh", "git"]
    static let maxCommands = 32
    static let maxCommandNameLength = 64

    static func isValidCommandName(_ name: String) -> Bool {
        guard name.count <= maxCommandNameLength, let first = name.first, first.isASCII, first.isLetter || first.isNumber else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0)) }
    }

    static func commandIssues(cache: String, commands: [String: String]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if commands.count > maxCommands {
            issues.append(.init(severity: .error, message: "toolCaches.\(cache).commands has \(commands.count) entries; at most \(maxCommands) are allowed"))
        }
        let byCase = Dictionary(grouping: commands.keys.sorted(), by: { $0.lowercased() })
        for names in byCase.keys.sorted().compactMap({ byCase[$0] }) where names.count > 1 {
            issues.append(.init(severity: .error, message: "toolCaches.\(cache).commands: \(names.joined(separator: " and ")) differ only in case; the folder sand links commands into ignores case on macOS, so only one could be linked"))
        }
        for name in commands.keys.sorted() {
            let value = commands[name] ?? ""
            if !isValidCommandName(name) {
                issues.append(.init(severity: .error, message: "toolCaches.\(cache).commands: \(name) is not a valid command name; use A-Z a-z 0-9 . _ + -, starting with a letter or digit, at most \(maxCommandNameLength) characters"))
            } else if refusedCommands.contains(name.lowercased()) {
                issues.append(.init(severity: .error, message: "toolCaches.\(cache).commands: \(name) is run by the runner, its shells or checkout in every job, so a cache cannot provide it"))
            } else if name.lowercased().hasPrefix("git-") {
                issues.append(.init(severity: .warning, message: "toolCaches.\(cache).commands: \(name) is a git helper; git runs it during any job's checkout when the image has none of its own"))
            }
            let key = "toolCaches.\(cache).commands.\(name):"
            guard value.hasPrefix(volume + "/") else {
                issues.append(.init(severity: .error, message: "\(key) \(value) must start with ${volume}/; jobs get commands only from inside the cache's own volume"))
                continue
            }
            let rest = String(value.dropFirst(volume.count))
            if value.count > maxValueLength || !rest.allSatisfy(commandCharacters.contains) || hasDotFolder(rest) || rest.hasSuffix("/") {
                issues.append(.init(severity: .error, message: "\(key) \(value) may only use A-Z a-z 0-9 _ . / , = + @ - after ${volume}, with no . or .. folder, no trailing /, and at most \(maxValueLength) characters"))
            }
        }
        return issues
    }
}
