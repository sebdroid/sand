import Foundation

// What sand knows of a runner's VM that its built-in labels name.
struct RunnerFacts: Equatable, Sendable {
    private static let systems: [String: GuestOS] = ["osx": .macos, "linux": .linux]
    private static let architectures = ["x64": "X64", "arm64": "ARM64", "arm": "ARM"]

    let os: GuestOS?
    let architecture: String?
    // The version label, nil when sand does not know it or the system gives none.
    let version: String?

    init(os: GuestOS?, architecture: String?, version: String? = nil) {
        self.os = os
        self.architecture = architecture
        self.version = version
    }

    // A runner platform such as osx-arm64, the way the actions runner names its releases, and what the VM said of its
    // system: a macOS product version, or the ID and VERSION_ID of a Linux guest's /etc/os-release.
    init(platform: String, system: String? = nil) {
        let parts = platform.split(separator: "-", maxSplits: 1).map(String.init)
        let os = parts.first.flatMap { Self.systems[$0] }
        self.init(
            os: os,
            architecture: parts.last.flatMap { Self.architectures[$0] },
            version: os.flatMap { os in system.flatMap { VersionLabel.label(os: os, system: $0) } }
        )
    }

    static func route(guest: GuestOS?) -> RunnerFacts {
        RunnerFacts(platform: RunnerRoute.platform(guest))
    }

    // A route whose image is not pulled yet: every label but the OS label.
    static let withoutOS = RunnerFacts(os: nil, architecture: RunnerFacts.route(guest: nil).architecture)

    func with(version: String?) -> RunnerFacts {
        RunnerFacts(os: os, architecture: architecture, version: version)
    }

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

// The label that names the system a guest runs: macos-<major> for macOS, <ID>-<VERSION_ID> of /etc/os-release for
// Linux, lowercased. GitHub's own hosted runners use labels of this form.
enum VersionLabel {
    // The /etc/os-release IDs a job label may name before sand knows a Linux route's system. Any other ID still gets
    // its label once a VM tells it.
    static let linuxIDs = [
        "almalinux", "alpine", "amzn", "centos", "debian", "fedora", "ol", "opensuse-leap", "opensuse-tumbleweed", "rhel", "rocky", "sles", "ubuntu",
    ]
    private static let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")

    // nil when the system gives no label: a Linux system without an ID or a VERSION_ID, or one that holds a character a
    // label cannot hold.
    static func label(os: GuestOS, system: String) -> String? {
        let label: String
        switch os {
        case .macos:
            guard let major = system.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false).first,
                  !major.isEmpty, major.allSatisfy(\.isASCII), major.allSatisfy(\.isNumber) else {
                return nil
            }
            label = "macos-\(major)"
        case .linux:
            let parts = system.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else {
                return nil
            }
            label = "\(parts[0])-\(parts[1])".lowercased()
        }
        return label.allSatisfy(allowed.contains) ? label : nil
    }

    // Whether a job's label may be the version label of a route of this guest once sand knows it. Kept narrow, so that
    // labels such as node-20, xcode-26 or macos-xcode never make a job wait. nil is a guest sand does not know yet.
    static func couldBe(_ label: String, guest: GuestOS?) -> Bool {
        let label = label.lowercased()
        if guest != .linux, label.hasPrefix("macos-"), isNumber(label.dropFirst("macos-".count)) {
            return true
        }
        guard guest != .macos else {
            return false
        }
        return linuxIDs.contains { id in
            label.hasPrefix("\(id)-") && isNumber(label.dropFirst(id.count + 1), dotted: true)
        }
    }

    private static func isNumber(_ text: Substring, dotted: Bool = false) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard dotted || parts.count == 1 else {
            return false
        }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}

// What sand knows of the system a route's image runs, for the route's version label.
enum RouteVersion: Sendable, Equatable {
    // Neither a VM of the image nor of an earlier copy from the same source has said it yet.
    case unknown
    // The image's own; nil when its system gives no version label.
    case known(String?)
    // What the copy before the image's last pull ran, until a VM of the new copy says its own.
    case lastKnown(String)

    var label: String? {
        switch self {
        case .unknown:
            return nil
        case .known(let label):
            return label
        case .lastKnown(let label):
            return label
        }
    }

    // Whether a VM of the image as it is now said its system.
    var isRead: Bool {
        if case .known = self {
            return true
        }
        return false
    }
}

// Reads what sand knows now of the system a VM's image runs, for a route of that guest (nil: one sand cannot tell).
typealias RouteVersionReader = @Sendable (Config.VM, GuestOS?) -> RouteVersion

// What one level of the config does to a runner's labels: defaults, a github entry, a runner type or an overrides
// entry.
struct LabelChange: Decodable, Equatable, Sendable {
    let add: [String]?
    let remove: [String]?
    let name: Bool?
    let version: Bool?

    init(add: [String]? = nil, remove: [String]? = nil, name: Bool? = nil, version: Bool? = nil) {
        self.add = add
        self.remove = remove
        self.name = name
        self.version = version
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            throw DecodingError.dataCorruptedError(
                in: try decoder.singleValueContainer(),
                debugDescription: "takes a map of add, remove, name and version, such as labels: { add: [fast] }"
            )
        }
        add = try container.decodeIfPresent([String].self, forKey: .add)
        remove = try container.decodeIfPresent([String].self, forKey: .remove)
        name = try container.decodeIfPresent(Bool.self, forKey: .name)
        version = try container.decodeIfPresent(Bool.self, forKey: .version)
    }

    private enum CodingKeys: String, CodingKey {
        case add, remove, name, version
    }

    // A level's change from its extraLabels, read as an add as config.sh read them: split on commas, untrimmed,
    // without empty parts, and before the level's own labels.add.
    static func level(extraLabels: [String]?, labels: LabelChange?) -> LabelChange? {
        guard let extraLabels else {
            return labels
        }
        let split = extraLabels.flatMap { $0.split(separator: ",").map(String.init) }
        return LabelChange(add: split + (labels?.add ?? []), remove: labels?.remove, name: labels?.name, version: labels?.version)
    }

    // The labels map to write, on one line.
    var flowYAML: String {
        let words = { (items: [String]) in FlowYAML.list(items.map(FlowYAML.scalar)) }
        let pairs: [(String, String?)] = [
            ("add", add.map(words)),
            ("remove", remove.map(words)),
            ("name", name.map { $0 ? "true" : "false" }),
            ("version", version.map { $0 ? "true" : "false" }),
        ]
        return FlowYAML.map(pairs.compactMap { key, value in value.map { (key, $0) } })
    }
}

// A runner's labels: the built-in ones its facts give, sand, the type's name and the version label, then each level's
// change in the order defaults, github entry, runner type, overrides entry. Each level takes away what its remove
// names, then adds, and its name and version switches put that label back in its place or take it off, so a level's
// switch outweighs a less specific level's remove.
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

    var keepsName: Bool {
        switchedOn(typeName, by: \.name, removedText)
    }

    // Whatever the version is, so only the switches count.
    var versionOn: Bool {
        switchedOn(nil, by: \.version, removedText)
    }

    // GitHub takes at most 100 labels, so a route that has as many without the version label leaves it out rather than
    // fail to register.
    var keepsVersion: Bool {
        versionOn && GuestOS.allCases.allSatisfy { labels(.route(guest: $0), version: false).count < ConfigValidator.maxLabels }
    }

    // An add of the label is left out, since a route that adds a label already carries it.
    func keeps(version label: String) -> Bool {
        switchedOn(label, by: \.version, removedText)
    }

    // The same levels for a route of this guest, as Config.routes builds it once the guest is known.
    func forRoute(guest: GuestOS?) -> RunnerLabels {
        RunnerLabels(typeName: typeName, changes: changes, routeFacts: .route(guest: guest))
    }

    // The labels the config decides, never the OS or the version label, so that learning a guest or a version never
    // changes which route a job gets.
    var configuredCount: Int {
        resolved(.withoutOS).count
    }

    func resolved(_ facts: RunnerFacts) -> [String] {
        labels(facts, version: keepsVersion)
    }

    // Removing only ever drops labels and adding appends them, so the built-in ones, the switched ones and the added ones
    // stay in that order, and each part can be worked out on its own.
    private func labels(_ facts: RunnerFacts, version: Bool) -> [String] {
        let removed = changes.map { change in Set((change.remove ?? []).flatMap { [$0, forVM($0, facts)].compactMap { $0?.lowercased() } }) }
        var builtIn = facts.defaultLabels + ["sand"]
        var added: [String] = []
        for (change, gone) in zip(changes, removed) {
            builtIn.removeAll { gone.contains($0.lowercased()) }
            added.removeAll { gone.contains($0.lowercased()) }
            added += (change.add ?? []).compactMap { forVM($0, facts) }
        }
        let name = typeName.flatMap { forVM($0, facts) }.flatMap { switchedOn($0, by: \.name, removed) ? $0 : nil }
        let versionLabel = version ? facts.version.flatMap { switchedOn($0, by: \.version, removed) ? $0 : nil } : nil
        return Self.deduplicated(builtIn + [name, versionLabel].compactMap { $0 } + added)
    }

    private var removedText: [Set<String>] {
        changes.map { Set(($0.remove ?? []).map { $0.lowercased() }) }
    }

    // A label a switch gives starts on. At each level a remove of its text takes it off and then the level's switch, if
    // set, decides, so the last level that does either wins.
    private func switchedOn(_ label: String?, by key: KeyPath<LabelChange, Bool?>, _ removed: [Set<String>]) -> Bool {
        var on = true
        for (change, gone) in zip(changes, removed) {
            if let label, gone.contains(label.lowercased()) {
                on = false
            }
            if let value = change[keyPath: key] {
                on = value
            }
        }
        return on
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
