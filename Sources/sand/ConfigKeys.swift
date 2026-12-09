import Foundation
import Yams

// Decoding ignores keys it does not know, so a mistyped key would silently fall back to its default.
// This walks the raw YAML instead: unknown keys are errors in the sections that resolve runner types and in host,
// where a typo would turn a limit off, and warnings at the top level.
indirect enum ConfigKeys: Sendable {
    case map([String: ConfigKeys])
    // A map whose keys are the operator's own names, such as environment variables, each value checked against one schema.
    case dictionary(ConfigKeys)
    case list(ConfigKeys)
    case value
    // A key sand no longer reads: an error wherever it is written, with what replaced it. {path} in the message
    // becomes the key's path, for keys under a map of the operator's own names.
    case retired(String)
    // A key that belongs in another place: an error here that says where it goes.
    case elsewhere(String)

    static let topLevel = ["defaults", "runnerTypes", "github", "script", "pollInterval", "host", "toolCaches"]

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

    static let labels = ConfigKeys.map(["add": .value, "remove": .value, "name": .value, "version": .value])

    private static let sameOnEveryServer = ["vm", "preRun", "postRun", "healthCheck", "parkAfter", "parkFor", "stopAfter", "runnerName"]

    private static func misplaced(_ keys: [String], _ text: (String) -> String) -> [String: ConfigKeys] {
        Dictionary(uniqueKeysWithValues: keys.map { ($0, ConfigKeys.elsewhere(text($0))) })
    }

    private static func settings(_ known: [String: ConfigKeys], misplaced: [String: ConfigKeys]...) -> ConfigKeys {
        .map(misplaced.reduce(known) { $0.merging($1) { known, _ in known } })
    }

    private static let misplacedRegistration: [String: ConfigKeys] = [
        "registration": .elsewhere("registration is set per github entry; write it on the entry, or under its overrides.<type> for one type there."),
    ]

    private static let misplacedSameOnEveryServer = misplaced(sameOnEveryServer) {
        "\($0) belongs to the runner type, which is the same VM on every server; write it on the type, or give this server a runner type of its own if it needs another."
    }

    private static let misplacedServerOnly = misplaced(["offers", "pollInterval"]) {
        "\($0) is about the whole server; write it on the github entry itself."
    }

    static let defaults = settings([
        "vm": vm,
        "preRun": .value,
        "postRun": .value,
        "healthCheck": healthCheck,
        "extraLabels": .value,
        "labels": labels,
        "idleTimeout": .value,
        "parkAfter": .value,
        "parkFor": .value,
        "warm": .elsewhere("warm is set per runner type; write it on each type that keeps VMs warm."),
        "runnerGroup": .elsewhere("runnerGroup belongs to one server's organizations; write it on a github entry, a runner type or under overrides.<type>."),
        "maxRunners": .elsewhere("maxRunners caps one runner type, one github entry or one overrides entry; write it there."),
        "stopAfter": .elsewhere("stopAfter counts the runs of one runner type; write it on the type."),
    ], misplaced: misplacedRegistration)

    static let runnerType = settings([
        "name": .value,
        "runnerName": .value,
        "vm": vm,
        "preRun": .value,
        "postRun": .value,
        "healthCheck": healthCheck,
        "extraLabels": .value,
        "labels": labels,
        "maxRunners": .value,
        "warm": .value,
        "runnerGroup": .value,
        "idleTimeout": .value,
        "stopAfter": .value,
        "parkAfter": .value,
        "parkFor": .value,
    ], misplaced: misplacedRegistration, misplaced(["organizations", "repositories", "offers"]) {
        "\($0) is set on a github entry, which says where its types are offered; write it there."
    })

    static let scriptEntry = ConfigKeys.map([
        "name": .value,
        "runnerType": .value,
        "run": .value,
        "warm": .value,
        "secrets": .dictionary(.map(["path": .value, "command": .value])),
        "drain": .value,
    ])

    // overrides is checked on its own, so its messages can name each entry as the validator does.
    static let githubServer = settings([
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
        "labels": labels,
        "maxRunners": .value,
        "pollInterval": .value,
        "registration": .value,
        "offers": .value,
        "overrides": .value,
        "warm": .elsewhere("warm is set per runner type; write it on the type, or under overrides.<type> for this entry."),
        "idleTimeout": .elsewhere("idleTimeout is how long a runner type's VMs wait idle; write it on the type, in defaults, or under overrides.<type> for this entry."),
    ], misplaced: misplacedSameOnEveryServer)

    // An entry under its type's name in the overrides map.
    static let overrideEntry = settings([
        "runnerType": .elsewhere("runnerType is the key this entry sits under; leave it out"),
        "organizations": .value,
        "repositories": .value,
        "runnerGroup": .value,
        "extraLabels": .value,
        "labels": labels,
        "warm": .value,
        "maxRunners": .value,
        "idleTimeout": .value,
        "registration": .value,
    ], misplaced: misplacedSameOnEveryServer, misplacedServerOnly)

    // A line of the older overrides list, which names its type.
    static let override = settings([
        "runnerType": .value,
        "organizations": .value,
        "repositories": .value,
        "runnerGroup": .value,
        "extraLabels": .value,
        "labels": labels,
        "warm": .value,
        "maxRunners": .value,
        "idleTimeout": .value,
        "registration": .value,
    ], misplaced: misplacedSameOnEveryServer, misplacedServerOnly)

    // The keys an overrides entry takes, in the order a message writes them.
    static let overrideSettings = ["organizations", "repositories", "runnerGroup", "labels", "extraLabels", "warm", "maxRunners", "idleTimeout", "registration"]

    // Any top-level runners key, whatever it holds. Config.load refuses such a file before decoding it.
    static func writesRunners(yaml: String) -> Bool {
        topLevelPairs(yaml)?.contains { $0.key == "runners" } ?? false
    }

    static func issues(yaml: String) -> [ConfigValidationIssue] {
        guard let top = topLevelPairs(yaml) else {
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
                let types = top.first { $0.key == "runnerTypes" }.map { items($0.value).compactMap { scalar($0, "name") } } ?? []
                for (index, node) in items(value).enumerated() {
                    let name = scalar(node, "name") ?? Config.githubHostName(serverUrl: scalar(node, "serverUrl"))
                    let label = name.map { "github \($0)" } ?? "github[\(index)]"
                    issues += check(node, githubServer, label: label, severity: .error)
                    if let overrides = pairs(node)?.first(where: { $0.key == "overrides" })?.value {
                        issues += overrideIssues(overrides, label: label, types: types)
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

    // The older list names each line by its index and type, the map each entry by its key. A key whose value is no
    // map, list of maps or nothing decodes to no entry, so the message here is the only one it gets.
    private static func overrideIssues(_ node: Node, label: String, types: [String]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if node.sequence != nil {
            for (index, line) in items(node).enumerated() {
                let type = scalar(line, "runnerType").map { " (\($0))" } ?? ""
                issues += check(line, override, label: "\(label): overrides[\(index)]\(type)", severity: .error)
            }
            return issues
        }
        // A line of the list written without its dash names its type with runnerType.
        let named = types.contains { $0.lowercased() == "runnertype" } ? nil
            : scalar(node, "runnerType").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        var settings: [(key: String, value: Node)] = []
        for (key, value) in pairs(node) ?? [] {
            let place = "\(label): overrides.\(key)"
            let type = types.first { $0.lowercased() == key.lowercased() }
            if key == "runnerType", named != nil {
                continue
            } else if value.null != nil {
                continue
            } else if type == nil, overrideSettings.contains(key) {
                settings.append((key, value))
            } else if value.mapping != nil {
                issues += check(value, overrideEntry, label: place, severity: .error)
            } else if let entries = value.sequence, entries.allSatisfy({ $0.mapping != nil }) {
                for (position, entry) in entries.enumerated() {
                    issues += check(entry, overrideEntry, label: "\(place)[\(position)]", severity: .error)
                }
            } else {
                issues.append(.init(severity: .error, message: "\(place): \(notAMap(key: key, value: value, type: type, types: types))"))
            }
        }
        if !settings.isEmpty || named != nil {
            let names = settings.map(\.key)
            let type = named.map { name in FlowYAML.scalar(types.first { $0.lowercased() == name.lowercased() } ?? name) }
                ?? (types.count == 1 ? FlowYAML.scalar(types[0]) : "<type>")
            let written = FlowYAML.map(writtenSettings(settings))
            let what = names.isEmpty ? "" : "\(ConfigValidator.prose(names)) \(names.count == 1 ? "is a setting" : "are settings"), but "
            let rule = named == nil ? "each key under overrides is a runner type's name" : "each key under overrides is a runner type's name, which takes the place of runnerType"
            issues.append(.init(severity: .error, message: "\(label): overrides: \(what)\(rule); write overrides: { \(type): \(written) }."))
        }
        return issues
    }

    // extraLabels goes in as the labels it is read as, merged with any labels, as the notice for overrides as a list
    // writes it, so following one message does not lead to the extraLabels notice or to the one for both being set.
    private static func writtenSettings(_ settings: [(key: String, value: Node)]) -> [(String, String)] {
        let raw = settings.map { ($0.key, FlowYAML.node($0.value)) }
        guard let items = settings.first(where: { $0.key == "extraLabels" })?.value.sequence else {
            return raw
        }
        let words = items.compactMap(\.string)
        let labelsNode = settings.first { $0.key == "labels" }?.value
        let labels = labelsNode.flatMap { try? YAMLDecoder().decode(LabelChange.self, from: $0) }
        guard words.count == items.count, labelsNode == nil || labels != nil, let merged = LabelChange.level(extraLabels: words, labels: labels) else {
            return raw
        }
        return settings.compactMap { key, value -> (String, String)? in
            switch key {
            case "extraLabels": ("labels", merged.flowYAML)
            case "labels": nil
            default: (key, FlowYAML.node(value))
            }
        }
    }

    private static func notAMap(key: String, value: Node, type: String?, types: [String]) -> String {
        let rule = "each key under overrides is a runner type's name, with a map of its settings under it"
        guard let type else {
            let hint = closest(to: key, in: types).map { "did you mean \($0)?" } ?? "known: \(ConfigValidator.list(types))."
            return "\(rule), and \(key) is none; \(hint)"
        }
        let name = FlowYAML.scalar(key)
        guard overrideSettings.contains(key), value.scalar != nil else {
            return "\(rule), such as overrides: { \(name): { warm: 1 } }."
        }
        return "\(rule), so \(key) here is the runner type \(type); write overrides: { \(name): { \(key): \(FlowYAML.node(value)) } }."
    }

    private var isElsewhere: Bool {
        if case .elsewhere = self {
            return true
        }
        return false
    }

    private static func check(_ node: Node, _ schema: ConfigKeys, label: String?, severity: ConfigValidationIssue.Severity, path: String = "") -> [ConfigValidationIssue] {
        switch schema {
        case .value:
            return []
        case let .retired(text), let .elsewhere(text):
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
                // A key that belongs in another place is never suggested, since writing it here is an error too.
                guard let child = known[key] else {
                    return [unknown(key, known: known.filter { !$0.value.isElsewhere }.map(\.key), label: label, severity: severity, prefix: prefix)]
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

    private static func topLevelPairs(_ yaml: String) -> [(key: String, value: Node)]? {
        (try? Yams.compose(yaml: yaml, Resolver.basic.appending(.merge))).flatMap(pairs)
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
