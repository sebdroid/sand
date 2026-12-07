import Foundation

// What the driver reports at the end of the steps, every value already masked: a masked value is ***.
struct ToolCacheStepReport: Codable, Sendable, Equatable {
    struct Additions: Codable, Sendable, Equatable {
        var path: [String] = []
        var env: [String: String] = [:]
    }

    struct Step: Codable, Sendable, Equatable {
        var number: Int
        var seconds: Int?
        var result: String
        var lastLine: String?
        var node: String?
        var outputs: [String: String] = [:]
        var additions = Additions()
        // Inputs whose value holds a value a step masked, which the lock file records as ***.
        var maskedInputs: [String] = []
    }

    struct Named: Codable, Sendable, Equatable {
        var step: Int
        var name: String
    }

    struct Note: Codable, Sendable, Equatable {
        var step: Int
        var kind: String
        var text: String
    }

    // A path a step asked for, which the end-of-build checks resolve in the builder.
    struct Candidate: Codable, Sendable, Equatable {
        var id: String
        var step: Int
        var kind: String
        var name: String?
        var value: String
    }

    var steps: [Step] = []
    var kept: [Named] = []
    var nodeOptions: [Int] = []
    var notes: [Note] = []
    var candidates: [Candidate] = []

    static let reportKey = "stepsreport"

    static func decode(_ line: String?) -> ToolCacheStepReport? {
        guard let line, let data = Data(base64Encoded: line) else {
            return nil
        }
        return try? JSONDecoder().decode(ToolCacheStepReport.self, from: data)
    }
}

// What the end-of-build checks found in the builder, by the id of each value sand or the driver asked about.
struct ToolCacheChecks: Sendable, Equatable {
    struct Resolved: Sendable, Equatable {
        var exists: Bool
        var inside: Bool
        var resolved: String
    }

    var resolved: [String: Resolved] = [:]
    var executables: [String: (total: Int, names: [String])] = [:]
    // Every <tool>/<version>/<arch> under hostedtoolcache with its <arch>.complete.
    var entries: [String] = []

    init() {}

    init(report: ToolCacheBuilderGuest.Report) {
        for line in report.all("checked") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else {
                continue
            }
            resolved[fields[0]] = Resolved(exists: fields[1] == "1", inside: fields[2] == "1", resolved: fields.count > 3 ? Self.decoded(fields[3]) : "")
        }
        for line in report.all("exec") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count >= 2, let total = Int(fields[1]) else {
                continue
            }
            executables[fields[0]] = (total, fields.dropFirst(2).map(Self.decoded))
        }
        entries = report.all("entry")
    }

    private static func decoded(_ field: String) -> String {
        Data(base64Encoded: field).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func == (lhs: ToolCacheChecks, rhs: ToolCacheChecks) -> Bool {
        lhs.resolved == rhs.resolved && lhs.entries == rhs.entries
            && lhs.executables.mapValues { "\($0.total) \($0.names)" } == rhs.executables.mapValues { "\($0.total) \($0.names)" }
    }
}

// What the steps asked to add, what of it sand suggests, and what the checks found for each command and ${volume}
// value. A suggestion never applies by itself: only the cache's env and commands reach jobs.
struct ToolCacheSuggestions: Sendable, Equatable {
    static let toolLocationNames: Set<String> = ["DOTNET_ROOT", "JAVA_HOME", "GRAALVM_HOME", "GOROOT", "ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_NDK_HOME"]
    static let maxExecutables = 50

    var suggested: [String: String] = [:]
    var notSuggested: [ToolCacheLock.NotSuggested] = []
    var executables: [ToolCacheLock.Executables] = []
    var checked: [ToolCacheLock.Checked] = []

    // Exact names, with one form for setup-java's per-version names, so no suffix rule can match XDG_CONFIG_HOME.
    static func isToolLocation(_ name: String) -> Bool {
        if toolLocationNames.contains(name) {
            return true
        }
        let parts = name.split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "JAVA" && parts[1] == "HOME" && !parts[2].isEmpty && parts[2].allSatisfy { $0.isASCII && $0.isNumber }
            && ["ARM64", "AARCH64", "X64"].contains(String(parts[3]))
    }

    // The names the driver sets for each step itself, whose GITHUB_ENV lines never replace its value.
    static func isSandSet(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper == "CI" || upper == "AGENT_TOOLSDIRECTORY" || ["INPUT_", "GITHUB_", "RUNNER_"].contains { upper.hasPrefix($0) }
    }

    // A path a step asked for, as it is on the volume. A Linux builder binds the volume's hostedtoolcache at GitHub's
    // tool folder, so the steps install there, and the sealing builder, which has no bind, finds it on the volume.
    static func onVolume(_ path: String, mountPoint: String, linux: Bool) -> String {
        let folder = ToolCachePlatform.linuxToolFolder + "/"
        return linux && path.hasPrefix(folder) ? mountPoint + "/hostedtoolcache/" + path.dropFirst(folder.count) : path
    }

    static func make(
        cache: String, env: [String: String], commands: [String: String], mountPoint: String, linux: Bool = false, report: ToolCacheStepReport?, checks: ToolCacheChecks
    ) -> ToolCacheSuggestions {
        var result = ToolCacheSuggestions()
        func volumeForm(_ path: String) -> String? {
            if path == mountPoint {
                return ToolCacheEnvNames.volume
            }
            return path.hasPrefix(mountPoint + "/") ? ToolCacheEnvNames.volume + path.dropFirst(mountPoint.count) : nil
        }
        func record(_ id: String, _ value: String) -> ToolCacheChecks.Resolved? {
            guard let found = checks.resolved[id] else {
                return nil
            }
            result.checked.append(.init(value: value, resolved: found.resolved, exists: found.exists, inside: found.inside))
            return found
        }
        for name in commands.keys.sorted() {
            _ = record("command.\(name)", commands[name] ?? "")
        }
        for name in env.keys.sorted() where (env[name] ?? "").hasPrefix(ToolCacheEnvNames.volume) {
            _ = record("env.\(name)", env[name] ?? "")
        }
        guard let report else {
            return result
        }
        let candidates = Dictionary(report.candidates.map { ("\($0.step) \($0.kind) \($0.name ?? $0.value)", $0.id) }, uniquingKeysWith: { first, _ in first })
        for step in report.steps {
            for name in step.additions.env.keys.sorted() {
                let raw = step.additions.env[name] ?? ""
                let value = onVolume(raw, mountPoint: mountPoint, linux: linux)
                let found = candidates["\(step.number) env \(name)"].flatMap { record($0, volumeForm(value) ?? value) }
                let reason: String?
                let written = volumeForm(value)
                if value == "***" {
                    reason = "holds a masked value"
                } else if isSandSet(name) {
                    reason = "a name sand sets"
                } else if !value.hasPrefix("/") {
                    reason = "a value, not a path inside the cache volume; write it yourself if jobs need it"
                } else if !isToolLocation(name) {
                    reason = "not a tool location name; write it yourself if jobs need it"
                } else if let set = env[name] {
                    reason = "env already sets \(name) to \(set)"
                } else if written == nil {
                    reason = "outside the cache volume"
                } else if found?.inside != true {
                    reason = "resolves outside the cache volume"
                } else if ToolCacheEnvNames.valueIssue(cache: cache, name: name, value: written ?? "") != nil {
                    reason = "holds characters a cache's env cannot"
                } else {
                    reason = nil
                }
                if let reason {
                    result.notSuggested.append(.init(step: step.number, kind: "env", name: name, path: nil, reason: reason))
                } else if result.suggested[name] == nil, let written {
                    result.suggested[name] = written
                }
            }
            for path in step.additions.path {
                let value = onVolume(path, mountPoint: mountPoint, linux: linux)
                let found = candidates["\(step.number) path \(path)"].flatMap { id in record(id, volumeForm(value) ?? value).map { (id, $0) } }
                let reason: String
                if path == "***" {
                    reason = "holds a masked value"
                } else if !path.hasPrefix("/") {
                    reason = "a value, not a path inside the cache volume; write it yourself if jobs need it"
                } else if volumeForm(value) == nil {
                    reason = "outside the cache volume"
                } else if found?.1.inside != true {
                    reason = "resolves outside the cache volume"
                } else {
                    let listed = found.flatMap { checks.executables[$0.0] } ?? (0, [])
                    let names = Array(listed.names.prefix(maxExecutables))
                    result.executables.append(.init(step: step.number, folder: volumeForm(value) ?? value, names: names, more: listed.total > names.count ? listed.total - names.count : nil))
                    continue
                }
                result.notSuggested.append(.init(step: step.number, kind: "path", name: nil, path: path, reason: reason))
            }
        }
        return result
    }

    // Whether jobs get a command or ${volume} env value as the build left it: a command must exist inside the volume,
    // and an env value must not lead out of it, though it may not exist yet.
    func given(value: String, command: Bool) -> Bool {
        guard let check = checked.first(where: { $0.value == value }) else {
            return true
        }
        return check.inside && (check.exists || !command)
    }

    // The end-of-build report of what the steps asked for, and the tool-cache entries jobs get when a step or the script
    // made any, every text from a step printed by StepText.
    func lines(cache: String, report: ToolCacheStepReport?, entries: [ToolCacheLock.Entry]) -> [String] {
        let given = entries.map { StepText.escaped($0.entry) }.joined(separator: ", ")
        guard let report else {
            return entries.contains { $0.madeBy == "steps" } ? ["toolCaches.\(cache): tool-cache entries jobs get: \(given)"] : []
        }
        let paths = report.steps.reduce(0) { $0 + $1.additions.path.count }
        let variables = report.steps.reduce(0) { $0 + $1.additions.env.count }
        guard paths + variables > 0 else {
            return ["toolCaches.\(cache): the steps asked to add nothing beyond what toolCaches.\(cache).env and .commands already give jobs"]
        }
        var lines = ["toolCaches.\(cache): the steps asked to add \(paths) PATH entries and \(variables) variables; jobs get none of them, only toolCaches.\(cache).env and .commands. Read each line before you copy it, because it applies to every job of every type that takes this cache."]
        lines += suggested.keys.sorted().map { "  env: \($0): \(suggested[$0] ?? "")" }
        for found in executables {
            let folder = StepText.escaped(found.folder)
            if found.names.isEmpty {
                lines.append("  executables in \"\(folder)\" (step \(found.step)): none")
                continue
            }
            let names = found.names.map { StepText.escaped($0) }.joined(separator: ", ") + (found.more.map { ", and \($0) more" } ?? "")
            lines.append("  executables in \"\(folder)\" (step \(found.step)): \(names); to expose one, write commands: { \(StepText.escaped(found.names[0])): \(folder)/\(StepText.escaped(found.names[0])) }")
        }
        lines += notSuggested.map { "  not suggested: \(StepText.quoted($0.name ?? $0.path ?? "")) (step \($0.step)): \($0.reason)" }
        if !entries.isEmpty {
            lines.append("  tool-cache entries jobs get: \(given)")
        }
        return lines
    }

    // A command or ${volume} value that the build did not leave inside the volume.
    func problems(cache: String, env: [String: String], commands: [String: String]) -> [String] {
        var lines: [String] = []
        let found = Dictionary(checked.map { ($0.value, $0) }, uniquingKeysWith: { first, _ in first })
        for name in commands.keys.sorted() {
            guard let value = commands[name], let check = found[value] else {
                continue
            }
            if !check.exists {
                lines.append("toolCaches.\(cache).commands.\(name): \(value) does not exist after the build; jobs do not get \(name)")
            } else if !check.inside {
                lines.append("toolCaches.\(cache).commands.\(name): \(value) resolves outside the cache volume (\(StepText.escaped(check.resolved))); jobs do not get \(name)")
            }
        }
        for name in env.keys.sorted() {
            guard let value = env[name], value.hasPrefix(ToolCacheEnvNames.volume), let check = found[value] else {
                continue
            }
            if check.exists && !check.inside {
                lines.append("toolCaches.\(cache).env: \(name): \(value) resolves outside the cache volume (\(StepText.escaped(check.resolved))); jobs do not get \(name)")
            } else if !check.exists && !check.inside {
                lines.append("toolCaches.\(cache).env: \(name): \(value) does not exist after the build and its folder resolves outside the cache volume; jobs do not get \(name)")
            } else if !check.exists {
                lines.append("toolCaches.\(cache).env: \(name): \(value) does not exist after the build; jobs still get it, since a job may make it")
            }
        }
        return lines
    }
}
