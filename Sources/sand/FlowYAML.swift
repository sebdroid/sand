import Foundation
import Yams

// YAML on one line, as a message prints a part of the config to write: { key: value, ... } and [a, b].
enum FlowYAML {
    // Plain only when every YAML reader takes it back as the same text: yes, no, on and off are booleans to YAML 1.1
    // readers, and 1, 1e3 or 0x1F are numbers.
    static func scalar(_ text: String) -> String {
        let startsPlain = text.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        let plain = startsPlain && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._/-".contains($0)) }
            && !["yes", "no", "on", "off", "y", "n"].contains(text.lowercased())
            && Resolver.default.resolveTag(of: Node(text)) == .str
        return plain ? text : quoted(text)
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func list(_ items: [String]) -> String {
        "[" + items.joined(separator: ", ") + "]"
    }

    static func map(_ pairs: [(String, String)]) -> String {
        pairs.isEmpty ? "{}" : "{ " + pairs.map { "\($0): \($1)" }.joined(separator: ", ") + " }"
    }

    // A value as the file wrote it, so a plain scalar keeps its spelling.
    static func node(_ node: Node) -> String {
        switch node {
        case .scalar(let scalar):
            scalar.style == .plain ? scalar.string : quoted(scalar.string)
        case .sequence(let items):
            list(items.map(Self.node))
        case .mapping(let pairs):
            map(pairs.map { (Self.node($0.key), Self.node($0.value)) })
        case .alias:
            "..."
        }
    }
}
