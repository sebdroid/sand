import Foundation
import Yams

// What differs between two configs at the level an operator reads in a log line. Nodes are compared, so a comment or
// a change of quoting or layout is no change.
struct ConfigChange: Equatable, Sendable {
    struct Group: Equatable, Sendable {
        var added: [String] = []
        var removed: [String] = []
        var changed: [String] = []

        var isEmpty: Bool {
            added.isEmpty && removed.isEmpty && changed.isEmpty
        }

        func describe(_ title: String) -> String? {
            guard !isEmpty else {
                return nil
            }
            let parts = [("added", added), ("removed", removed), ("changed", changed)].compactMap { label, names in
                names.isEmpty ? nil : "\(label) \(names.joined(separator: ", "))"
            }
            return "\(title) \(parts.joined(separator: "; "))"
        }
    }

    var runnerTypes = Group()
    var runners = Group()
    var servers = Group()
    var script = Group()
    var defaults = false
    var pollInterval = false
    var unreadable = false

    var isEmpty: Bool {
        runnerTypes.isEmpty && runners.isEmpty && servers.isEmpty && script.isEmpty && !defaults && !pollInterval && !unreadable
    }

    var summary: String {
        if unreadable {
            return "the content changed"
        }
        let parts = [
            runnerTypes.describe("runner types"),
            runners.describe("runners entries"),
            servers.describe("servers"),
            script.describe("script entries"),
            defaults ? "defaults changed" : nil,
            pollInterval ? "pollInterval changed" : nil
        ].compactMap { $0 }
        guard !parts.isEmpty else {
            return "no change to runner types, runners entries, servers or defaults"
        }
        return parts.joined(separator: ". ") + "."
    }

    static func between(old: Data, new: Data) -> ConfigChange {
        guard let oldNode = compose(old), let newNode = compose(new) else {
            return ConfigChange(unreadable: true)
        }
        var change = ConfigChange()
        change.runnerTypes = compare(oldNode["runnerTypes"], newNode["runnerTypes"]) { node, _ in node["name"]?.string ?? "" }
        change.runners = compare(oldNode["runners"], newNode["runners"]) { node, index in
            let name = node["name"]?.string ?? ""
            return name.isEmpty ? "runner\(index + 1)" : name
        }
        change.servers = compare(oldNode["github"], newNode["github"]) { node, _ in
            node["name"]?.string ?? node["serverUrl"]?.string ?? "github.com"
        }
        change.script = compare(oldNode["script"], newNode["script"]) { node, index in
            let name = node["name"]?.string ?? ""
            return name.isEmpty ? "script[\(index)]" : name
        }
        change.defaults = oldNode["defaults"] != newNode["defaults"]
        change.pollInterval = oldNode["pollInterval"] != newNode["pollInterval"]
        return change
    }

    // An empty file composes to no node at all, which reads as an empty mapping.
    private static func compose(_ data: Data) -> Node? {
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        do {
            return try Yams.compose(yaml: text) ?? .mapping(Node.Mapping([]))
        } catch {
            return nil
        }
    }

    // Entries keep the order of the new config; one whose key repeats is told apart by its position.
    private static func compare(_ old: Node?, _ new: Node?, key: (Node, Int) -> String) -> Group {
        func entries(_ node: Node?) -> [(String, Node)] {
            var seen: [String: Int] = [:]
            return (node?.sequence.map(Array.init) ?? []).enumerated().map { index, entry in
                let name = key(entry, index)
                seen[name, default: 0] += 1
                return (seen[name]! > 1 ? "\(name) (\(seen[name]!))" : name, entry)
            }
        }
        let before = entries(old)
        let after = entries(new)
        let beforeByName = Dictionary(before, uniquingKeysWith: { first, _ in first })
        let afterNames = Set(after.map(\.0))
        var group = Group()
        for (name, node) in after {
            if let previous = beforeByName[name] {
                if previous != node {
                    group.changed.append(name)
                }
            } else {
                group.added.append(name)
            }
        }
        group.removed = before.map(\.0).filter { !afterNames.contains($0) }
        return group
    }
}
