import Foundation

// What sand knows of a runner's VM that its built-in labels name.
struct RunnerFacts: Equatable, Sendable {
    private static let systems: [String: GuestOS] = ["osx": .macos, "linux": .linux]
    private static let architectures = ["x64": "X64", "arm64": "ARM64", "arm": "ARM"]

    let os: GuestOS?
    let architecture: String?

    init(os: GuestOS?, architecture: String?) {
        self.os = os
        self.architecture = architecture
    }

    // A runner platform such as osx-arm64, the way the actions runner names its releases.
    init(platform: String) {
        let parts = platform.split(separator: "-", maxSplits: 1).map(String.init)
        self.init(os: parts.first.flatMap { Self.systems[$0] }, architecture: parts.last.flatMap { Self.architectures[$0] })
    }

    static func route(guest: GuestOS?) -> RunnerFacts {
        RunnerFacts(platform: RunnerRoute.platform(guest))
    }

    // A route whose image is not pulled yet: every label but the OS label.
    static let withoutOS = RunnerFacts(os: nil, architecture: RunnerFacts.route(guest: nil).architecture)

    // What config.sh adds itself without --no-default-labels.
    var defaultLabels: [String] {
        ["self-hosted"] + [osLabel, architecture].compactMap { $0 }
    }

    var osLabel: String? {
        switch os {
        case .macos:
            return "macOS"
        case .linux:
            return "Linux"
        case nil:
            return nil
        }
    }
}

// What one level of the config does to a runner's labels: defaults, a github entry, a runner type or an overrides
// entry.
struct LabelChange: Decodable, Equatable, Sendable {
    let add: [String]?
    let remove: [String]?
    let name: Bool?

    init(add: [String]? = nil, remove: [String]? = nil, name: Bool? = nil) {
        self.add = add
        self.remove = remove
        self.name = name
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "takes a map of add, remove and name, such as labels: { add: [fast] }"
            )
        }
        add = try container.decodeIfPresent([String].self, forKey: .add)
        remove = try container.decodeIfPresent([String].self, forKey: .remove)
        name = try container.decodeIfPresent(Bool.self, forKey: .name)
    }

    private enum CodingKeys: String, CodingKey {
        case add, remove, name
    }

    // A level's change from its extraLabels, read as an add as config.sh read them: split on commas, untrimmed,
    // without empty parts, and before the level's own labels.add.
    static func level(extraLabels: [String]?, labels: LabelChange?) -> LabelChange? {
        guard let extraLabels else {
            return labels
        }
        let split = extraLabels.flatMap { $0.split(separator: ",").map(String.init) }
        return LabelChange(add: split + (labels?.add ?? []), remove: labels?.remove, name: labels?.name)
    }

    // The labels map to write, on one line.
    var flowYAML: String {
        let words = { (items: [String]) in FlowYAML.list(items.map(FlowYAML.scalar)) }
        let pairs: [(String, String?)] = [
            ("add", add.map(words)),
            ("remove", remove.map(words)),
            ("name", name.map { $0 ? "true" : "false" }),
        ]
        return FlowYAML.map(pairs.compactMap { key, value in value.map { (key, $0) } })
    }
}

// A runner's labels: the built-in ones its facts give, sand and the type's name, then each level's change in the
// order defaults, github entry, runner type, overrides entry. Each level takes away what its remove names, then adds.
struct RunnerLabels: Equatable, Sendable {
    // Every label sand gives a route itself, whichever guest it runs.
    static let builtInNames = RunnerLabels.deduplicated(GuestOS.allCases.flatMap { RunnerLabels().resolved(.route(guest: $0)) })

    let typeName: String?
    let changes: [LabelChange]
    // The type's name, an added label or a removed one that names the route's OS or architecture stands for the VM's
    // own at registration, so a VM that runs another system than the route expected never carries the route's, and
    // removing the route's OS label removes the VM's.
    let routeFacts: RunnerFacts?

    init(typeName: String? = nil, changes: [LabelChange] = [], routeFacts: RunnerFacts? = nil) {
        self.typeName = typeName
        self.changes = changes
        self.routeFacts = routeFacts
    }

    // The most specific level that sets name decides.
    var keepsName: Bool {
        changes.last { $0.name != nil }?.name ?? true
    }

    // The same levels for a route of this guest, as Config.routes builds it once the guest is known.
    func forRoute(guest: GuestOS?) -> RunnerLabels {
        RunnerLabels(typeName: typeName, changes: changes, routeFacts: .route(guest: guest))
    }

    // The labels the config decides, never the OS label, so that learning a guest never changes which route a job
    // gets. It is one less than the route's labels unless a level removes the OS label.
    var configuredCount: Int {
        resolved(.withoutOS).count
    }

    func resolved(_ facts: RunnerFacts) -> [String] {
        var labels = facts.defaultLabels + ["sand"] + (keepsName ? [typeName].compactMap { $0.flatMap { forVM($0, facts) } } : [])
        for change in changes {
            let removed = Set((change.remove ?? []).flatMap { [$0, forVM($0, facts)].compactMap { $0?.lowercased() } })
            labels.removeAll { removed.contains($0.lowercased()) }
            labels += (change.add ?? []).compactMap { forVM($0, facts) }
        }
        return Self.deduplicated(labels)
    }

    private func forVM(_ label: String, _ facts: RunnerFacts) -> String? {
        guard let routeFacts else {
            return label
        }
        if routeFacts.osLabel?.lowercased() == label.lowercased() {
            return facts.osLabel
        }
        if routeFacts.architecture?.lowercased() == label.lowercased() {
            return facts.architecture
        }
        return label
    }

    // GitHub compares labels ignoring case; the first spelling stays.
    private static func deduplicated(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        return labels.filter { seen.insert($0.lowercased()).inserted }
    }
}
