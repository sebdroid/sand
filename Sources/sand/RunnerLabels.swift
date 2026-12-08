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

    // config.sh adds these itself.
    var defaultLabels: [String] {
        ["self-hosted"] + [os.map(Self.label), architecture].compactMap { $0 }
    }

    private static func label(_ os: GuestOS) -> String {
        switch os {
        case .macos:
            return "macOS"
        case .linux:
            return "Linux"
        }
    }
}

// A runner's labels: the built-in ones its facts give, sand, then the type's name and every level's extraLabels.
struct RunnerLabels: Equatable, Sendable {
    // Every label sand gives a route itself, whichever guest it runs.
    static let builtInNames = RunnerLabels.deduplicated(GuestOS.allCases.flatMap { RunnerLabels().resolved(.route(guest: $0)) })

    let typeName: String?
    let extraLabels: [String]
    // An added label that names one of these is left out at registration too, even when the VM runs another system.
    let routeFacts: RunnerFacts?

    init(typeName: String? = nil, extraLabels: [String] = [], routeFacts: RunnerFacts? = nil) {
        self.typeName = typeName
        self.extraLabels = extraLabels
        self.routeFacts = routeFacts
    }

    // config.sh split --labels on commas and dropped empty labels, so an extraLabels entry may hold several.
    var added: [String] {
        let routeDefaults = Set((routeFacts?.defaultLabels ?? []).map { $0.lowercased() })
        return ([typeName].compactMap { $0 } + extraLabels)
            .flatMap { $0.split(separator: ",").map(String.init) }
            .filter { !routeDefaults.contains($0.lowercased()) }
    }

    func resolved(_ facts: RunnerFacts) -> [String] {
        Self.deduplicated(facts.defaultLabels + ["sand"] + added)
    }

    // What config.sh is given in --labels; it adds self-hosted, the OS and the architecture itself.
    var configShLabels: [String] {
        Self.deduplicated(["sand"] + added)
    }

    // GitHub compares labels ignoring case; the first spelling stays.
    private static func deduplicated(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        return labels.filter { seen.insert($0.lowercased()).inserted }
    }
}
