import Foundation
import Testing
@testable import sand

// The README's All config keys tables give each key in their first column and the places it can go in their second,
// so a key ConfigKeys reads without a row, or a row for a key it does not read, fails here.
struct ReadmeConfigKeysTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // Each place the tables name, as ConfigKeys.issues checks it. The vm map has a table of its own, so the places that
    // hold it count it as one key there. "" is the top level.
    private static let places: [String: ConfigKeys] = [
        "": .map(Dictionary(uniqueKeysWithValues: ConfigKeys.topLevel.map { ($0, ConfigKeys.value) })),
        "defaults": withoutVM(ConfigKeys.defaults),
        "runnerTypes[]": withoutVM(ConfigKeys.runnerType),
        "vm": ConfigKeys.vm,
        "github[]": ConfigKeys.githubServer,
        "github[].overrides.<>": ConfigKeys.overrideEntry,
        "github[].overrides[]": ConfigKeys.override,
        "script[]": ConfigKeys.scriptEntry,
        "host": ConfigKeys.host,
        "toolCaches.<>": ConfigKeys.toolCache,
    ]

    private static func withoutVM(_ schema: ConfigKeys) -> ConfigKeys {
        guard case .map(var keys) = schema else {
            return schema
        }
        keys["vm"] = .value
        return .map(keys)
    }

    // Every key path under a schema, as the tables write it, and whether it takes a value rather than more keys.
    private static func keys(_ schema: ConfigKeys, under prefix: String = "") -> [(path: String, isValue: Bool)] {
        func joined(_ key: String) -> String {
            prefix.isEmpty ? key : "\(prefix).\(key)"
        }
        switch schema {
        case .value, .retired, .elsewhere:
            return []
        case .list(let element):
            return keys(element, under: prefix + "[]")
        case .dictionary(let element):
            return [(joined("<>"), false)] + keys(element, under: joined("<>"))
        case .map(let map):
            return map.flatMap { key, child -> [(path: String, isValue: Bool)] in
                switch child {
                case .retired, .elsewhere:
                    return []
                case .value:
                    return [(joined(key), true)]
                default:
                    return [(joined(key), false)] + keys(child, under: joined(key))
                }
            }
        }
    }

    // A name of the operator's own, such as <name> or <NAME>, is one placeholder.
    private static func normalized(_ text: String) -> String {
        text.replacing(/<[^>]+>/, with: "<>")
    }

    private static func codes(_ cell: String) -> [String] {
        cell.matches(of: /`([^`]+)`/).map { String($0.1) }
    }

    // Each row of every table in the section as a (place, key) pair. A row whose second column holds no code is at
    // the top level.
    private static func rows() throws -> [(place: String, key: String)] {
        let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
        let section = try #require(readme.components(separatedBy: "\n### All config keys\n").dropFirst().first?
            .components(separatedBy: "\n## ").first?.components(separatedBy: "\n### ").first)
        var rows: [(place: String, key: String)] = []
        var inTable = false
        for line in section.components(separatedBy: "\n") {
            guard line.hasPrefix("|") else {
                inTable = false
                continue
            }
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().map { String($0) }
            let isHeader = !inTable
            let isSeparator = cells.allSatisfy { $0.trimmingCharacters(in: .whitespaces).allSatisfy { "-:".contains($0) } }
            inTable = true
            guard !isHeader, !isSeparator else {
                continue
            }
            let key = Self.codes(cells[0])
            #expect(key.count == 1, "\(line)")
            let places = Self.codes(cells.count > 1 ? cells[1] : "")
            for place in places.isEmpty ? [""] : places {
                rows.append((Self.normalized(place), Self.normalized(key.first ?? "")))
            }
        }
        return rows
    }

    @Test func theREADMEListsEveryConfigKeyWhereItCanGo() throws {
        let rows = try Self.rows()
        let written = Set(rows.map { "\($0.place) \($0.key)" })

        #expect(written.count == rows.count, "a key is listed twice for one place")
        for row in rows {
            guard let schema = Self.places[row.place] else {
                Issue.record("\(row.key) is listed in \(row.place), which is not a place a key can go")
                continue
            }
            #expect(Self.keys(schema).contains { $0.path == row.key }, "\(row.place.isEmpty ? "top level" : row.place): \(row.key) is not a key sand reads there")
        }
        for (place, schema) in Self.places {
            for key in Self.keys(schema) where key.isValue && !written.contains("\(place) \(key.path)") {
                Issue.record("\(place.isEmpty ? "top level" : place): \(key.path) has no row in the README's All config keys tables")
            }
        }
    }
}
