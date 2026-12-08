import Foundation

extension ConfigValidator {
    // GitHub takes 1 to 100 labels for a runner.
    static let maxLabels = 100

    // Every label some runner of the config could carry: the built-in ones, the types' names and every level's adds.
    static func knownLabels(_ config: Config) -> [String] {
        var levels: [LabelChange?] = [LabelChange.level(extraLabels: config.defaults?.extraLabels, labels: config.defaults?.labels)]
        levels += config.runnerTypes.map { LabelChange.level(extraLabels: $0.extraLabels, labels: $0.labels) }
        for server in config.github {
            levels.append(LabelChange.level(extraLabels: server.extraLabels, labels: server.labels))
            levels += server.overrides.map { LabelChange.level(extraLabels: $0.extraLabels, labels: $0.labels) }
        }
        return RunnerLabels.builtInNames + config.runnerTypes.map(\.name) + levels.flatMap { $0?.add ?? [] }
    }

    // The issues of one level's extraLabels and labels, for the caller to prefix with the level's place.
    static func labelIssues(extraLabels: [String]?, labels: LabelChange?, known: [String]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if extraLabels != nil, labels != nil, let both = LabelChange.level(extraLabels: extraLabels, labels: labels) {
            issues.append(.init(severity: .error, message: "extraLabels and labels are both set; keep one: write labels: \(both.flowYAML) in place of both."))
        }
        if let labels {
            issues += addIssues(labels.add ?? [], key: "labels.add")
            issues += removeIssues(labels.remove ?? [], known: known)
            let removed = Set((labels.remove ?? []).map { $0.lowercased() })
            for label in unique(labels.add ?? []) where !label.isEmpty && removed.contains(label.lowercased()) {
                issues.append(.init(severity: .warning, message: "labels lists \(label) in both add and remove; it stays, since a level removes before it adds."))
            }
        }
        // An entry labels.add refuses is only a warning here, so that a config that loads today keeps loading.
        if let added = LabelChange.level(extraLabels: extraLabels, labels: nil)?.add {
            issues += addIssues(added, key: "extraLabels").filter { $0.severity == .error }.map {
                ConfigValidationIssue(severity: .warning, message: "\($0.message.dropLast()), which labels.add refuses.")
            }
        }
        return issues
    }

    private static func addIssues(_ labels: [String], key: String) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var seen = Set<String>()
        for label in labels {
            if label.isEmpty {
                issues.append(.init(severity: .error, message: "\(key): a label must not be empty."))
            } else if label != label.trimmingCharacters(in: .whitespacesAndNewlines) {
                issues.append(.init(severity: .error, message: "\(key): '\(label)' starts or ends with a space."))
            } else if label.contains(",") {
                issues.append(.init(severity: .error, message: "\(key): '\(label)' holds a comma, which config.sh reads as two labels; list each label on its own."))
            } else if !seen.insert(label.lowercased()).inserted {
                issues.append(.init(severity: .warning, message: "\(key) lists \(label) twice, ignoring case."))
            }
        }
        return issues
    }

    // An entry that misses only some routes is fine, as a defaults remove or an OS label is, so only one that no runner
    // of the config could carry is warned. A version label is carried once sand knows the system an image runs.
    private static func removeIssues(_ entries: [String], known: [String]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var seen = Set<String>()
        let carried = Set(known.map { $0.lowercased() })
        for entry in entries {
            if entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .error, message: "labels.remove: an entry must not be empty."))
            } else if entry.contains("*") {
                issues.append(.init(
                    severity: .error,
                    message: "labels.remove: '\(entry)' holds *, but remove takes whole labels; list each one, write name: false to leave out the type's name, or version: false to leave out the version label whatever the version is."
                ))
            } else if !seen.insert(entry.lowercased()).inserted {
                issues.append(.init(severity: .warning, message: "labels.remove lists \(entry) twice, ignoring case."))
            } else if !carried.contains(entry.lowercased()), !VersionLabel.couldBe(entry, guest: nil) {
                let hint = ConfigKeys.closest(to: entry, in: known).map { "; did you mean \($0)?" } ?? "."
                issues.append(.init(severity: .warning, message: "labels.remove: '\(entry)' is not a label that sand or this config gives any runner, so it removes nothing\(hint)"))
            }
        }
        return issues
    }

    // A guest sand cannot read, other than an image that waits for its pull, counts as macOS for its routes' OS label as
    // for the macOS slots, so a Linux one would be given macOS jobs.
    static func unreadGuestIssues(_ config: Config, only: [String], detector: GuestOSDetector) -> [ConfigValidationIssue] {
        let types = config.resolvedRunnerTypes
        var seen = Set<Int>()
        return config.routes(guest: detector.guest(for:), notPulled: detector.notPulled)
            .filter { Config.serves($0.name, only: only) && $0.guest == nil && !$0.waitsForPull && seen.insert($0.source.type).inserted }
            .compactMap { route in
                types[route.source.type].vm.map { vm in
                    ConfigValidationIssue(
                        severity: .warning,
                        message: "runnerType \(route.name): sand cannot read the guest of \(vm.source.resolvedSource) from Tart's configuration, so it counts as macOS; set vm.guest to be sure."
                    )
                }
            }
    }

    // Known only once a VM of the image has said which system it runs: a type's name or an added label that looks like
    // another version label than the image's own makes its runners carry both, so a job that asks for the one gets the
    // other.
    static func versionLookalikeIssues(_ config: Config, only: [String], detector: GuestOSDetector, facts: ImageFactsStore?) -> [ConfigValidationIssue] {
        guard let facts else {
            return []
        }
        var issues: [ConfigValidationIssue] = []
        var seen = Set<String>()
        let routes = config.routes(guest: detector.guest(for:), notPulled: detector.notPulled, version: ImageFactsStore.versionReader(facts, detector: detector))
        for route in routes where Config.serves(route.name, only: only) && !route.waitsForPull && route.labels.keepsVersion {
            guard case .known(let known?) = route.version else {
                continue
            }
            let labels = route.resolvedLabels
            let version = known.lowercased()
            guard labels.contains(where: { $0.lowercased() == version }) else {
                continue
            }
            let system = Self.system(of: known)
            for label in labels where label.lowercased() != version && VersionLabel.couldBe(label, guest: route.guest ?? .macos) {
                guard seen.insert("\(route.name.lowercased()) \(label.lowercased())").inserted else {
                    continue
                }
                let message = route.labels.keepsName && label.lowercased() == route.name.lowercased()
                    ? "runnerType \(route.name): its name looks like a version label, but its image runs \(system), so its runners carry both \(label) and \(known); rename the type, or switch one off with labels: { name: false } or labels: { version: false }."
                    : "runnerType \(route.name): its labels add \(label), which looks like a version label, but its image runs \(system), so its runners carry both \(label) and \(known); take \(label) out of labels.add, or switch the version label off with labels: { version: false }."
                issues.append(.init(severity: .warning, message: message))
            }
        }
        return issues
    }

    private static func system(of label: String) -> String {
        if label.hasPrefix("macos-") {
            return "macOS \(label.dropFirst("macos-".count))"
        }
        guard let dash = label.lastIndex(of: "-") else {
            return label
        }
        return "\(label[..<dash]) \(label[label.index(after: dash)...])"
    }

    // A route sand cannot tell the guest of counts as macOS, but its VM may register as Linux, so both are checked. A
    // system may give no version label, so the version never counts as the one label GitHub needs, and a route that
    // has no room for it leaves it out.
    func validateRouteLabels(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        for route in routes {
            let counts = (route.guest.map { [$0] } ?? GuestOS.allCases).map { route.labels.resolved(.route(guest: $0)).count }
            if counts.contains(0) {
                issues.append(.init(severity: .error, message: "\(route.label): every label is removed, but GitHub needs at least one; keep one, or add one with labels.add."))
            } else if let most = counts.max(), most > Self.maxLabels {
                issues.append(.init(severity: .error, message: "\(route.label): \(most) labels, but GitHub takes at most \(Self.maxLabels); remove some."))
            } else if let most = counts.max(), route.labels.versionOn, !route.labels.keepsVersion {
                issues.append(.init(severity: .warning, message: "\(route.label): \(most) labels, so its runners leave out the version label; write labels: { version: false } to say so."))
            }
        }
        for server in config.github.indices {
            let served = routes.filter { $0.source.server == server }
            // A job cannot ask for the later type alone. GitHub still gives such a job to an idle runner of either; only
            // sand's choice of what to boot prefers the earlier one.
            var pairs: [(taken: RunnerRoute, left: RunnerRoute, targets: [String])] = []
            for (position, first) in served.enumerated() {
                let labels = Set(first.resolvedLabels.map { $0.lowercased() })
                for second in served.dropFirst(position + 1) where second.name.lowercased() != first.name.lowercased() {
                    let shared = Self.commonTargets(first, second)
                    guard !shared.isEmpty, !labels.isEmpty, Set(second.resolvedLabels.map { $0.lowercased() }) == labels else {
                        continue
                    }
                    let (taken, left) = first.source.type < second.source.type ? (first, second) : (second, first)
                    if let index = pairs.firstIndex(where: { $0.taken.source.type == taken.source.type && $0.left.source.type == left.source.type }) {
                        pairs[index].targets += shared
                    } else {
                        pairs.append((taken: taken, left: left, targets: shared))
                    }
                }
            }
            for (taken, left, targets) in pairs {
                issues.append(.init(
                    severity: .warning,
                    message: "\(taken.name) and \(left.name) carry the same labels for \(Self.prose(Self.unique(targets))), so a job cannot ask for \(left.name) alone, and sand counts such jobs as \(taken.name)'s when it decides what to boot; keep a type's name, or add a label to one of them."
                ).labelled(config.githubLabel(server)))
            }
        }
        return issues
    }

    private static func commonTargets(_ lhs: RunnerRoute, _ rhs: RunnerRoute) -> [String] {
        let organizations = Set(rhs.organizations.map { $0.lowercased() })
        let repositories = Set(rhs.repositories.map { $0.lowercased() })
        return lhs.organizations.filter { organizations.contains($0.lowercased()) } + lhs.repositories.filter { repositories.contains($0.lowercased()) }
    }
}
