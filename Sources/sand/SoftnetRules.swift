import Foundation

// One entry of a Softnet allow or block list, read with the grammar of Softnet 0.26.0 (lib/proxy/rule.pest): either a
// bare target, or a direction followed by an optional protocol, target and port range, separated by spaces.
struct SoftnetRule {
    enum Direction: String {
        case inbound = "in"
        case outbound = "out"
    }

    enum TransportProtocol: String {
        case tcp, udp, icmp
    }

    let direction: Direction?
    let transportProtocol: TransportProtocol?
    let target: String?
    let ports: (lower: Int, upper: Int)?

    init?(_ text: String) {
        if Self.isTarget(text) {
            direction = nil
            transportProtocol = nil
            target = text
            ports = nil
            return
        }
        guard !text.hasPrefix(" "), !text.hasSuffix(" ") else {
            return nil
        }
        var tokens = text.split(separator: " ").map(String.init)[...]
        guard let direction = tokens.popFirst().flatMap(Direction.init(rawValue:)) else {
            return nil
        }
        var transportProtocol: TransportProtocol?
        if tokens.first == "proto" {
            tokens.removeFirst()
            guard let name = tokens.popFirst().flatMap(TransportProtocol.init(rawValue:)) else {
                return nil
            }
            transportProtocol = name
        }
        var target: String?
        if let next = tokens.first, Self.isTarget(next) {
            target = next
            tokens.removeFirst()
        }
        var ports: (Int, Int)?
        if tokens.first == "port" {
            tokens.removeFirst()
            guard let range = tokens.popFirst().flatMap(Self.portRange) else {
                return nil
            }
            ports = range
        }
        guard tokens.isEmpty else {
            return nil
        }
        self.direction = direction
        self.transportProtocol = transportProtocol
        self.target = target
        self.ports = ports
    }

    var isBare: Bool {
        direction == nil
    }

    private static func isTarget(_ text: String) -> Bool {
        text == "@host" || text == "@peers" || (!text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "." || $0 == "/") })
    }

    private static func portRange(_ text: String) -> (Int, Int)? {
        let bounds = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(bounds.count), bounds.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let lower = Int(bounds[0]), let upper = Int(bounds[bounds.count - 1]) else {
            return nil
        }
        return (lower, upper)
    }
}

// The rules behind vm.run.softnetBlockHost, exactly as they ran on an EC2 Mac with Softnet 0.26.0. The port-range
// blocks outrank any broader allow with a port, and the DNS allows outrank them because their range is narrower.
enum SoftnetHostBlock {
    static let block = [
        "out @host",
        "out proto tcp @host port 1:65535",
        "out proto udp @host port 1:65535",
        "out 224.0.0.0/4",
    ]
    static let allow = [
        "out proto udp @host port 53",
        "out proto tcp @host port 53",
    ]

    struct Lists: Equatable {
        let allow: [String]
        let block: [String]
    }

    // One directional rule switches Softnet to stateful mode, in which a bare rule also filters traffic toward the
    // guest. When the user's entries are all bare, they ran in the legacy mode, where a bare rule is outbound only, so
    // each becomes the same rule with `out` in front. Next to a directional entry, bare entries already applied both
    // ways and stay as written.
    static func lists(for run: Config.RunOptions) -> Lists {
        guard run.softnet, run.blocksHost else {
            return Lists(allow: run.softnetAllow, block: run.softnetBlock)
        }
        let own = run.softnetAllow + run.softnetBlock
        let rewrite = !own.contains { SoftnetRule($0).map { !$0.isBare } ?? false }
        func merged(_ builtIn: [String], _ entries: [String]) -> [String] {
            let entries = entries.map { rewrite && SoftnetRule($0)?.isBare == true ? "out \($0)" : $0 }
            return builtIn + entries.filter { !builtIn.contains($0) }
        }
        return Lists(allow: merged(allow, run.softnetAllow), block: merged(block, run.softnetBlock))
    }

    // A TCP or UDP allow toward the Mac without a port, or with every port, ranks below the built-in port blocks or
    // ties with them, and a block wins a tie, so it opens nothing. An ICMP allow does open ping: the port blocks do
    // not apply to it, and its protocol outranks the plain `out @host` block.
    static func ineffectiveAllows(_ run: Config.RunOptions) -> [String] {
        guard run.softnet, run.blocksHost else {
            return []
        }
        return run.softnetAllow.filter { entry in
            guard let rule = SoftnetRule(entry), rule.direction != .inbound, rule.target == "@host" else {
                return false
            }
            guard let ports = rule.ports else {
                return rule.transportProtocol != .icmp
            }
            return ports.lower <= 1 && ports.upper >= 65_535
        }
    }
}
