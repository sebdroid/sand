import Foundation

// What differs in what sand serves between two configs: the one comparison that both names a change in the log and
// decides whether a changed file needs a reload. Decoded configs are compared, so comments, layout, quoting and `x-`
// keys are no change, and `defaults` counts only through the runner types it resolves into. Every entry is compared
// as a whole, so a key added to one later counts without a change here. Entries that `--only` leaves out count too,
// script entries among them: the scheduler matches each job against every route of the file, and the record cleanup
// uses every App in it.
struct ConfigChange: Equatable, Sendable {
    struct Group: Equatable, Sendable {
        var added: [String] = []
        var removed: [String] = []
        var changed: [String] = []
        // Route order numbers the warm VMs and orders the slots, so a move alone is a change.
        var reordered = false

        var isEmpty: Bool {
            added.isEmpty && removed.isEmpty && changed.isEmpty && !reordered
        }

        func describe(_ title: String) -> String? {
            guard !isEmpty else {
                return nil
            }
            var parts = [("added", added), ("removed", removed), ("changed", changed)].compactMap { label, names in
                names.isEmpty ? nil : "\(label) \(names.joined(separator: ", "))"
            }
            if reordered {
                parts.append("order changed")
            }
            return "\(title) \(parts.joined(separator: "; "))"
        }
    }

    var runnerTypes = Group()
    var servers = Group()
    var script = Group()
    var toolCaches = Group()
    var pollInterval = false
    var host = false
    var unreadable = false

    var isEmpty: Bool {
        runnerTypes.isEmpty && servers.isEmpty && script.isEmpty && toolCaches.isEmpty && !pollInterval && !host && !unreadable
    }

    var summary: String {
        if unreadable {
            return "the content changed"
        }
        let parts = [
            runnerTypes.describe("runner types"),
            servers.describe("servers"),
            script.describe("script entries"),
            toolCaches.describe("tool caches"),
            pollInterval ? "pollInterval changed" : nil,
            host ? "host changed" : nil
        ].compactMap { $0 }
        guard !parts.isEmpty else {
            return "no change to what sand serves"
        }
        return parts.joined(separator: ". ") + "."
    }

    static func between(old: Data, new: Data) -> ConfigChange {
        guard let old = try? Config.load(data: old), let new = try? Config.load(data: new) else {
            return ConfigChange(unreadable: true)
        }
        return between(old: old, new: new)
    }

    // keyIssues is left out: a reload refuses a config with an unknown key before it compares.
    static func between(old: Config, new: Config) -> ConfigChange {
        var change = ConfigChange()
        change.runnerTypes = compare(old.resolvedRunnerTypes, new.resolvedRunnerTypes) { type, _ in type.name }
        change.servers = compare(old.github.map(\.asServed), new.github.map(\.asServed)) { server, _ in
            server.name ?? server.serverUrl ?? "github.com"
        }
        change.script = compare(old.script, new.script) { entry, index in
            entry.name.isEmpty ? "script[\(index)]" : entry.name
        }
        change.toolCaches = compare(served(old.toolCaches), served(new.toolCaches)) { cache, _ in cache.name }
        change.pollInterval = old.pollInterval != new.pollInterval
        change.host = (old.host ?? HostConfig()) != (new.host ?? HostConfig())
        return change
    }

    // A map has no order, so the caches are compared sorted by name.
    private struct ToolCacheChange: Equatable {
        let name: String
        let entry: Config.ToolCacheEntry
    }

    // Every config has the built-in cache, as it is when the map leaves it out, so an entry for it changes its
    // definition, and only false takes it away.
    private static func served(_ map: ToolCacheMap) -> [ToolCacheChange] {
        var entries = map.entries
        let builtIn = Config.ToolCacheCatalog.builtIn
        switch entries[builtIn] {
        case .off?:
            entries[builtIn] = nil
        case nil:
            entries[builtIn] = .empty
        default:
            break
        }
        return entries.sorted { $0.key < $1.key }.map { ToolCacheChange(name: $0.key, entry: $0.value) }
    }

    // Entries keep the order of the new config; one whose key repeats is told apart by its position.
    private static func compare<Entry: Equatable>(_ old: [Entry], _ new: [Entry], key: (Entry, Int) -> String) -> Group {
        func entries(_ list: [Entry]) -> [(String, Entry)] {
            var seen: [String: Int] = [:]
            return list.enumerated().map { index, entry in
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
        for (name, entry) in after {
            if let previous = beforeByName[name] {
                if previous != entry {
                    group.changed.append(name)
                }
            } else {
                group.added.append(name)
            }
        }
        group.removed = before.map(\.0).filter { !afterNames.contains($0) }
        let kept = Set(beforeByName.keys).intersection(afterNames)
        group.reordered = before.map(\.0).filter(kept.contains) != after.map(\.0).filter(kept.contains)
        return group
    }
}

private extension Config.GitHubServer {
    // extraLabels counts as the labels.add it is read as, as it does on a runner type, so following the notice is no
    // change. A key of overrides with nothing under it serves nothing, so adding or removing one is no change either.
    var asServed: Config.GitHubServer {
        var server = self
        server.emptyOverrideKeys = []
        server.labels = LabelChange.level(extraLabels: extraLabels, labels: labels)
        server.extraLabels = nil
        server.overrides = overrides.map { line in
            var folded = line
            folded.labels = LabelChange.level(extraLabels: line.extraLabels, labels: line.labels)
            folded.extraLabels = nil
            return folded
        }
        return server
    }
}
