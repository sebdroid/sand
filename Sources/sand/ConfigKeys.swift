import Foundation
import Yams

// Decoding ignores keys it does not know, so a mistyped key would silently fall back to its default.
// This walks the raw YAML instead: unknown keys are errors in the sections that resolve runner types and in host,
// where a typo would turn a limit off, and warnings at the top level and anywhere in runners entries, so files that
// load today keep loading.
indirect enum ConfigKeys: Sendable {
    case map([String: ConfigKeys])
    // A map whose keys are the operator's own names, such as environment variables, each value checked against one schema.
    case dictionary(ConfigKeys)
    case list(ConfigKeys)
    case value
    // A key sand no longer reads: an error wherever it is written, with what replaced it. {path} in the message
    // becomes the key's path, for keys under a map of the operator's own names.
    case retired(String)

    static let topLevel = ["runners", "defaults", "runnerTypes", "github", "script", "pollInterval", "host", "toolCaches"]

    static let vm = ConfigKeys.map([
        "source": .map(["type": .value, "image": .value, "name": .value, "refresh": .value]),
        "guest": .value,
        "hardware": .map([
            "ramGb": .value,
            "cpuCores": .value,
            "display": .map(["width": .value, "height": .value, "unit": .value, "refit": .value]),
            "audio": .value,
        ]),
        "mounts": .list(.map(["host": .value, "name": .value, "mode": .value])),
        "cache": .map([
            "host": .value,
            "name": .value,
            "share": .retired("vm.cache.share is now vm.runnerCache: linked (the default) or copy"),
            "shareLayout": .retired("vm.cache.shareLayout is gone: links is now vm.runnerCache: linked; mixed and copy were removed"),
        ]),
        "runnerCache": .value,
        "run": .map([
            "noGraphics": .value,
            "noClipboard": .value,
            "nested": .value,
            "rootDiskOpts": .value,
            "softnet": .value,
            "softnetAllow": .value,
            "softnetBlock": .value,
            "softnetBlockHost": .value,
        ]),
        "diskSizeGb": .value,
        "ssh": .map([
            "user": .value,
            "password": .value,
            "port": .value,
            "connectMaxRetries": .value,
            "verify": .value,
            "agentTimeout": .value,
        ]),
        "toolCache": .retired("vm.toolCache is now a toolCaches entry keyed by its name; list the name in vm.toolCaches, or rely on the built-in github cache"),
        "toolCaches": .value,
    ])

    // env and commands are the operator's own names, and the tool names are free keys too; the validator checks them.
    static let toolCache = ConfigKeys.map([
        "from": .value,
        "tools": .map(["add": .value, "remove": .value]),
        "actions": .map([
            "add": .value,
            "remove": .value,
            "dotComTokenPath": .retired("{path} is now host.caches.dotComTokenPath"),
        ]),
        "steps": .list(.map(["uses": .value, "with": .value])),
        "script": .value,
        "env": .value,
        "commands": .value,
        "refresh": .value,
        "buildTimeout": .value,
        "image": .value,
    ])

    // Each resource is a map of its limits or the word unlimited. Keys for more than limits can sit beside them.
    static let host = ConfigKeys.map([
        "memory": .map(["use": .value, "reserve": .value, "liveCheck": .value]),
        "cores": .map(["use": .value, "reserve": .value]),
        "disk": .map(["use": .value, "reserve": .value]),
        "caches": .map(["runner": .value, "tools": .value, "dotComTokenPath": .value]),
    ])

    static let healthCheck = ConfigKeys.map(["command": .value, "interval": .value, "delay": .value])

    static let githubProvisioner = ConfigKeys.map([
        "appId": .value,
        "clientId": .value,
        "organization": .value,
        "repository": .value,
        "privateKeyPath": .value,
        "privateKeyCommand": .value,
        "runnerName": .value,
        "extraLabels": .value,
        "runnerGroup": .value,
        "serverUrl": .value,
        "registration": .value,
    ])

    // What provisioner.config holds depends on provisioner.type. An unknown type fails to load, so its config is left alone.
    static func runnerEntry(provisionerType: String?) -> ConfigKeys {
        let config: ConfigKeys = switch provisionerType.flatMap(Config.Provisioner.ProvisionerType.init(rawValue:)) {
        case .script: .map(["run": .value])
        case .github: githubProvisioner
        case nil: .value
        }
        return .map([
            "name": .value,
            "vm": vm,
            "provisioner": .map(["type": .value, "config": config]),
            "preRun": .value,
            "postRun": .value,
            "stopAfter": .value,
            "healthCheck": healthCheck,
            "warm": .value,
            "maxRunners": .value,
            "idleTimeout": .value,
            "parkAfter": .value,
            "parkFor": .value,
        ])
    }

    static let defaults = ConfigKeys.map([
        "vm": vm,
        "preRun": .value,
        "postRun": .value,
        "healthCheck": healthCheck,
        "extraLabels": .value,
        "idleTimeout": .value,
        "parkAfter": .value,
        "parkFor": .value,
    ])

    static let runnerType = ConfigKeys.map([
        "name": .value,
        "runnerName": .value,
        "vm": vm,
        "preRun": .value,
        "postRun": .value,
        "healthCheck": healthCheck,
        "extraLabels": .value,
        "maxRunners": .value,
        "idleTimeout": .value,
        "stopAfter": .value,
        "parkAfter": .value,
        "parkFor": .value,
    ])

    static let scriptEntry = ConfigKeys.map([
        "name": .value,
        "runnerType": .value,
        "run": .value,
        "warm": .value,
        "secrets": .dictionary(.map(["path": .value, "command": .value])),
        "drain": .value,
    ])

    // overrides lines are checked on their own, so their messages can name the line and its type.
    static let githubServer = ConfigKeys.map([
        "name": .value,
        "serverUrl": .value,
        "appId": .value,
        "clientId": .value,
        "privateKeyPath": .value,
        "privateKeyCommand": .value,
        "organizations": .value,
        "repositories": .value,
        "runnerGroup": .value,
        "extraLabels": .value,
        "maxRunners": .value,
        "pollInterval": .value,
        "registration": .value,
        "offers": .value,
        "overrides": .value,
    ])

    static let override = ConfigKeys.map([
        "runnerType": .value,
        "organizations": .value,
        "repositories": .value,
        "runnerGroup": .value,
        "extraLabels": .value,
        "warm": .value,
        "maxRunners": .value,
        "idleTimeout": .value,
        "registration": .value,
    ])

    static func issues(yaml: String) -> [ConfigValidationIssue] {
        guard let root = try? Yams.compose(yaml: yaml, Resolver.basic.appending(.merge)), let top = pairs(root) else {
            return []
        }
        var issues: [ConfigValidationIssue] = []
        for (key, value) in top {
            if key.hasPrefix("x-") {
                continue
            }
            guard topLevel.contains(key) else {
                issues.append(unknown(key, known: topLevel, label: nil, severity: .warning))
                continue
            }
            switch key {
            case "runners":
                for (index, node) in items(value).enumerated() {
                    let label = scalar(node, "name").map { "runner \($0)" } ?? "runners[\(index)]"
                    let provisionerType = pairs(node)?.first { $0.key == "provisioner" }.flatMap { scalar($0.value, "type") }
                    issues += check(node, runnerEntry(provisionerType: provisionerType), label: label, severity: .warning)
                }
            case "defaults":
                issues += check(value, defaults, label: "defaults", severity: .error)
            case "host":
                issues += check(value, host, label: nil, severity: .error, path: "host")
            case "runnerTypes":
                for (index, node) in items(value).enumerated() {
                    let label = scalar(node, "name").map { "runnerType \($0)" } ?? "runnerTypes[\(index)]"
                    issues += check(node, runnerType, label: label, severity: .error)
                }
            case "github":
                for (index, node) in items(value).enumerated() {
                    let name = scalar(node, "name") ?? Config.githubHostName(serverUrl: scalar(node, "serverUrl"))
                    let label = name.map { "github \($0)" } ?? "github[\(index)]"
                    issues += check(node, githubServer, label: label, severity: .error)
                    let lines = pairs(node)?.first { $0.key == "overrides" }.map { items($0.value) } ?? []
                    for (lineIndex, line) in lines.enumerated() {
                        let type = scalar(line, "runnerType").map { " (\($0))" } ?? ""
                        issues += check(line, override, label: "\(label): overrides[\(lineIndex)]\(type)", severity: .error)
                    }
                }
            case "script":
                for (index, node) in items(value).enumerated() {
                    let label = scalar(node, "name").map { "script \($0)" } ?? "script[\(index)]"
                    issues += check(node, scriptEntry, label: label, severity: .error)
                }
            case "toolCaches":
                if value.sequence != nil {
                    issues.append(.init(severity: .error, message: "toolCaches is now a map keyed by the cache's name: write <name>: { ... }"))
                } else {
                    issues += check(value, .dictionary(toolCache), label: nil, severity: .error, path: "toolCaches")
                }
            default:
                break
            }
        }
        return issues
    }

    private static func check(_ node: Node, _ schema: ConfigKeys, label: String?, severity: ConfigValidationIssue.Severity, path: String = "") -> [ConfigValidationIssue] {
        switch schema {
        case .value:
            return []
        case let .retired(text):
            let message = text.replacingOccurrences(of: "{path}", with: path)
            return [.init(severity: .error, message: label.map { "\($0): \(message)" } ?? message)]
        case let .list(element):
            return items(node).enumerated().flatMap { index, item in
                check(item, element, label: label, severity: severity, path: "\(path)[\(index)]")
            }
        case let .dictionary(element):
            let prefix = path.isEmpty ? "" : "\(path)."
            return (pairs(node) ?? []).flatMap { key, value in
                check(value, element, label: label, severity: severity, path: prefix + key)
            }
        case let .map(known):
            guard let entries = pairs(node) else {
                return []
            }
            let prefix = path.isEmpty ? "" : "\(path)."
            return entries.flatMap { key, value -> [ConfigValidationIssue] in
                guard let child = known[key] else {
                    return [unknown(key, known: Array(known.keys), label: label, severity: severity, prefix: prefix)]
                }
                return check(value, child, label: label, severity: severity, path: prefix + key)
            }
        }
    }

    // A reload finds the unknown keys in the `validate` output of the program it restarts with by this text, at the
    // start of a message or after its label, and that program can be an older or newer sand, so the text and where
    // it sits must stay the same across versions.
    static let unknownKeyText = "unknown key '"

    static func namesAnUnknownKey(_ message: some StringProtocol) -> Bool {
        message.hasPrefix(unknownKeyText) || message.contains(": \(unknownKeyText)")
    }

    private static func unknown(_ key: String, known: [String], label: String?, severity: ConfigValidationIssue.Severity, prefix: String = "") -> ConfigValidationIssue {
        var message = "\(unknownKeyText)\(prefix)\(key)'"
        if let suggestion = closest(to: key, in: known) {
            message += "; did you mean '\(prefix)\(suggestion)'?"
        } else {
            message += "."
        }
        return .init(severity: severity, message: label.map { "\($0): \(message)" } ?? message)
    }

    static func closest(to key: String, in known: [String]) -> String? {
        let lowered = key.lowercased()
        let ranked = known.map { ($0, distance(lowered, $0.lowercased())) }.sorted { ($0.1, $0.0) < ($1.1, $1.0) }
        guard let (best, cost) = ranked.first, cost == 0 || (cost <= 2 && cost * 2 < best.count) else {
            return nil
        }
        return best
    }

    // Edit distance where swapping two neighbouring letters is one edit, the most common typo.
    private static func distance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count {
            table[i][0] = i
        }
        for j in 0...b.count {
            table[0][j] = j
        }
        for i in stride(from: 1, through: a.count, by: 1) {
            for j in stride(from: 1, through: b.count, by: 1) {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                table[i][j] = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    table[i][j] = min(table[i][j], table[i - 2][j - 2] + 1)
                }
            }
        }
        return table[a.count][b.count]
    }

    // Keys pulled in with `<<: *anchor` count as written in the mapping itself, unless the mapping or an
    // earlier merged map sets the same key. That is the one Yams decodes, so only it is checked.
    private static func pairs(_ node: Node) -> [(key: String, value: Node)]? {
        guard let mapping = node.mapping else {
            return nil
        }
        var merged: [(key: String, value: Node)] = []
        var written: [(key: String, value: Node)] = []
        for (key, value) in mapping {
            if key.tag.rawValue == Tag.Name.merge.rawValue {
                let sources = value.sequence.map { Array($0.reversed()) } ?? [value]
                merged += sources.flatMap { pairs($0) ?? [] }
            } else {
                written.append((key.string ?? "", value))
            }
        }
        var seen = Set<String>()
        return Array((merged + written).reversed().filter { seen.insert($0.key).inserted }.reversed())
    }

    private static func items(_ node: Node) -> [Node] {
        node.sequence.map(Array.init) ?? []
    }

    private static func scalar(_ node: Node, _ key: String) -> String? {
        pairs(node)?.first { $0.key == key }?.value.string
    }
}
