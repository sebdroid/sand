import Foundation

// One type on one GitHub server for some of its targets, with its own labels, group and caps.
struct RunnerRoute: Sendable, Equatable {
    struct Source: Sendable, Equatable {
        let type: Int
        let server: Int
        let override: Int?
    }

    let source: Source
    let label: String
    let name: String
    let server: String
    let organizations: [String]
    let repositories: [String]
    let runnerGroup: String?
    let labels: RunnerLabels
    let guest: GuestOS?
    // An OCI image with no vm.guest that is not pulled yet: the route leaves out the OS label until the pull tells it.
    let waitsForPull: Bool
    let version: RouteVersion
    // Every warm VM of the route: warmEach for each of warmTargets.
    let warm: Int
    let warmEach: Int
    // warm is the type's, so the route's cap comes from the type's maxRunners (Config.routes).
    let warmFromType: Bool
    fileprivate(set) var maxRunners: Int?
    let typeMaxRunners: Int?
    let serverMaxRunners: Int?
    let idleTimeout: String

    var targets: [String] {
        organizations + repositories
    }

    var title: String {
        "\(name) on \(server) (\(targets.joined(separator: ", ")))"
    }

    // Each target that keeps its own warm VMs. A name that repeats an earlier one of its kind, ignoring case, is
    // one target.
    var warmTargets: [(kind: SharedTarget.Kind, name: String)] {
        Self.distinctTargets(organizations: organizations, repositories: repositories)
    }

    static func distinctTargets(organizations: [String], repositories: [String]) -> [(kind: SharedTarget.Kind, name: String)] {
        let organizations = ConfigValidator.unique(organizations).map { (kind: SharedTarget.Kind.organization, name: $0) }
        return organizations + ConfigValidator.unique(repositories).map { (kind: SharedTarget.Kind.repository, name: $0) }
    }

    var keepsWarmForSeveralTargets: Bool {
        warmEach > 0 && warmTargets.count > 1
    }

    // The title for messages that count warm VMs, with what each target keeps.
    var warmTitle: String {
        guard keepsWarmForSeveralTargets else {
            return title
        }
        return "\(name) on \(server) (\(warmEach) each for \(warmTargets.map { $0.name }.joined(separator: ", ")))"
    }

    // The label names the overrides entry, so it changes when entries are added, moved or removed, when an entry moves
    // between the list and the map, or when warm moves between an entry and the type. A config has one route per
    // server, type and targets, so this stays while they do.
    var identity: String {
        let targets = organizations.map { "organization \($0)" } + repositories.map { "repository \($0)" }
        return ([server, name] + targets.map { $0.lowercased() }.sorted()).joined(separator: ", ").lowercased()
    }

    // The labels as sand knows them now: any guest sand cannot tell counts as macOS, except an image that waits for its
    // pull, which carries no OS label until then. The version label is there once sand knows it.
    var resolvedLabels: [String] {
        labels.resolved(waitsForPull ? .withoutOS : RunnerFacts.route(guest: guest).with(version: version.label))
    }

    // The version label is left out only until sand reads it, and never when the config switches it off.
    var waitsForVersion: Bool {
        labels.keepsVersion && version == .unknown
    }

    var isOnDemand: Bool {
        maxRunners.map { $0 > warm } ?? true
    }

    // Apple silicon hosts only run arm64 guests. A guest sand cannot tell counts as macOS, for the macOS slots and the
    // runner it shares; only the route's OS label waits for a pull instead.
    static func platform(_ guest: GuestOS?) -> String {
        guest == .linux ? "linux-arm64" : "osx-arm64"
    }
}

// One runner type as one server offers it. Its route is built in a function of its own that is never inlined: as a
// local function of the loop in routes(guest:notPulled:version:), Swift 6.3.3's optimizer aborts on it in a release build
// ("Invalid SIL provided to OSSACompleteLifetime", in SILCombine).
private struct TypeOffer {
    let type: Config.ResolvedRunnerType
    let typeIndex: Int
    let guest: GuestOS?
    let waitsForPull: Bool
    let version: RouteVersion
    let server: Config.GitHubServer
    let serverIndex: Int
    let serverName: String
    let serverLabel: String

    @inline(never)
    func route(organizations: [String], repositories: [String], override: Int?) -> RunnerRoute {
        let line = override.map { server.overrides[$0] }
        let each = line?.warm ?? type.warm ?? 0
        let warm = each * RunnerRoute.distinctTargets(organizations: organizations, repositories: repositories).count
        return RunnerRoute(
            source: .init(type: typeIndex, server: serverIndex, override: override),
            label: line.map { "\(serverLabel): \($0.label(type: type.name))" } ?? "\(serverLabel): \(type.name)",
            name: type.name,
            server: serverName,
            organizations: organizations,
            repositories: repositories,
            runnerGroup: organizations.isEmpty ? nil : line?.runnerGroup ?? type.runnerGroup ?? server.runnerGroup,
            labels: RunnerLabels(
                typeName: type.name,
                changes: [
                    type.defaultsLabels,
                    LabelChange.level(extraLabels: server.extraLabels, labels: server.labels),
                    type.labels,
                    line.flatMap { LabelChange.level(extraLabels: $0.extraLabels, labels: $0.labels) },
                ].compactMap { $0 },
                routeFacts: .route(guest: guest)
            ),
            guest: guest,
            waitsForPull: waitsForPull,
            version: version,
            warm: warm,
            warmEach: each,
            warmFromType: line?.warm == nil && each > 0,
            maxRunners: line?.maxRunners ?? (each > 0 ? warm : nil),
            typeMaxRunners: type.maxRunners,
            serverMaxRunners: server.maxRunners,
            idleTimeout: line?.idleTimeout ?? type.idleTimeout
        )
    }
}

extension Config {
    // notPulled tells an OCI image that is not on this Mac yet; without it every guest sand cannot tell counts as macOS,
    // the OS label included. version reads what sand knows of the system an image runs; without it no route carries or
    // waits for a version label.
    func routes(
        guest: (VM) -> GuestOS? = { $0.guestOverride }, notPulled: (VM) -> Bool = { _ in false }, version: (VM, GuestOS?) -> RouteVersion = { _, _ in .known(nil) }
    ) -> [RunnerRoute] {
        let types = resolvedRunnerTypes
        var routes: [RunnerRoute] = []
        for (serverIndex, server) in github.enumerated() {
            let serverName = server.resolvedName ?? "github[\(serverIndex)]"
            let serverLabel = githubLabel(serverIndex)
            for typeIndex in offeredTypeIndices(server) {
                let type = types[typeIndex]
                let detected = type.vm.flatMap(guest)
                let waitsForPull = detected == nil && type.vm.map(notPulled) == true
                let offer = TypeOffer(
                    type: type, typeIndex: typeIndex, guest: detected, waitsForPull: waitsForPull,
                    version: type.vm.map { version($0, detected) } ?? .known(nil),
                    server: server, serverIndex: serverIndex, serverName: serverName, serverLabel: serverLabel
                )
                let lines = server.overrides.indices.filter { runnerTypeIndex(named: server.overrides[$0].runnerType) == typeIndex }
                let covered = lines.map {
                    server.overrides[$0].targets(serverOrganizations: server.organizations, serverRepositories: server.repositories)
                }
                let coveredOrganizations = Set(covered.flatMap(\.organizations).map { $0.lowercased() })
                let coveredRepositories = Set(covered.flatMap(\.repositories).map { $0.lowercased() })
                let organizations = server.organizations.filter { !coveredOrganizations.contains($0.lowercased()) }
                let repositories = server.repositories.filter { !coveredRepositories.contains($0.lowercased()) }
                if !organizations.isEmpty || !repositories.isEmpty {
                    routes.append(offer.route(organizations: organizations, repositories: repositories, override: nil))
                }
                for (line, targets) in zip(lines, covered) {
                    routes.append(offer.route(organizations: targets.organizations, repositories: targets.repositories, override: line))
                }
            }
        }
        // The type's maxRunners is one cap over all its routes, so a route whose warm is the type's boots on demand
        // only into what the type has left once every route's warm VMs are counted.
        var warmByType: [Int: Int] = [:]
        for route in routes {
            warmByType[route.source.type, default: 0] += route.warm
        }
        for index in routes.indices {
            let route = routes[index]
            let lineCap = route.source.override.flatMap { github[route.source.server].overrides[$0].maxRunners }
            if route.warmFromType, lineCap == nil, let cap = route.typeMaxRunners {
                routes[index].maxRunners = route.warm + max(0, cap - warmByType[route.source.type, default: 0])
            }
        }
        return routes
    }
}

struct SharedTarget: Sendable, Equatable {
    enum Kind: String, Sendable {
        case organization, repository
    }

    let kind: Kind
    let target: String
    let webURL: String
    let entries: [Int]
    // Entries whose App lists no entry with the repository, so that App's queue gives its jobs to the organization.
    let throughOrganization: [Int]
    let onDemand: [Int]
}

extension Config {
    func sharedTargets(routes: [RunnerRoute]) -> [SharedTarget] {
        let hosts = github.map { try? GitHubHost(serverUrl: $0.serverUrl).webURL }
        var found: [(kind: SharedTarget.Kind, target: String, webURL: String, entries: [Int])] = []
        for (index, server) in github.enumerated() {
            guard let webURL = hosts[index] else {
                continue
            }
            for (kind, targets) in [(SharedTarget.Kind.organization, server.organizations), (.repository, server.repositories)] {
                for target in targets {
                    if let position = found.firstIndex(where: { $0.kind == kind && $0.webURL == webURL && $0.target.lowercased() == target.lowercased() }) {
                        if !found[position].entries.contains(index) {
                            found[position].entries.append(index)
                        }
                    } else {
                        found.append((kind, target, webURL, [index]))
                    }
                }
            }
        }
        return found.compactMap { shared in
            let lowered = shared.target.lowercased()
            var through: [Int] = []
            if shared.kind == .repository {
                let owner = JobRouting.owner(of: lowered)
                let listingApps = shared.entries.map { github[$0].app }
                through = github.indices.filter { index in
                    hosts[index] == shared.webURL && !listingApps.contains(github[index].app)
                        && github[index].organizations.contains { $0.lowercased() == owner }
                }
            }
            let entries = (shared.entries + through).sorted()
            guard entries.count > 1 else {
                return nil
            }
            let onDemand = entries.filter { entry in
                let viaOrganization = shared.kind == .organization || through.contains(entry)
                let name = viaOrganization ? JobRouting.owner(of: lowered) : lowered
                return routes.contains { route in
                    guard route.source.server == entry, route.isOnDemand else {
                        return false
                    }
                    return (viaOrganization ? route.organizations : route.repositories).contains { $0.lowercased() == name }
                }
            }
            return SharedTarget(kind: shared.kind, target: shared.target, webURL: shared.webURL, entries: entries, throughOrganization: through, onDemand: onDemand)
        }
    }
}

// A warm VM of a runner-type route. Its VM is <type>-warm<n>, numbered from 1 per type over the whole file in route
// order and then target order, so --only never renumbers it. Each VM registers in its own target.
struct WarmRouteRunner: Sendable {
    let routeIndex: Int
    let route: RunnerRoute
    let config: Config.RunnerConfig

    var vmName: String {
        config.name
    }
}

extension Config {
    func warmRouteRunners(guest: (VM) -> GuestOS? = { $0.guestOverride }) -> [WarmRouteRunner] {
        let types = resolvedRunnerTypes
        var numbers: [Int: Int] = [:]
        var runners: [WarmRouteRunner] = []
        for (index, route) in routes(guest: guest).enumerated() {
            let (typeIndex, serverIndex, override) = (route.source.type, route.source.server, route.source.override)
            guard route.warm > 0 else {
                continue
            }
            var number = numbers[typeIndex, default: 0]
            numbers[typeIndex] = number + route.warm
            let type = types[typeIndex]
            let server = github[serverIndex]
            guard let vm = type.vm else {
                continue
            }
            for target in route.warmTargets {
                let repository = target.kind == .repository ? target.name.split(separator: "/", maxSplits: 1).last.map(String.init) : nil
                let github = GitHubProvisionerConfig(
                    appId: server.appId,
                    clientId: server.clientId,
                    organization: repository == nil ? target.name : JobRouting.owner(of: target.name),
                    repository: repository,
                    privateKeyPath: server.privateKeyPath,
                    privateKeyCommand: server.privateKeyCommand,
                    runnerName: type.runnerName,
                    labels: route.labels,
                    runnerGroup: repository == nil ? route.runnerGroup : nil,
                    serverUrl: server.serverUrl,
                    registration: override.flatMap { server.overrides[$0].registration } ?? server.registration
                )
                for _ in 0..<route.warmEach {
                    number += 1
                    runners.append(WarmRouteRunner(
                        routeIndex: index,
                        route: route,
                        config: RunnerConfig(
                            name: "\(type.name)-warm\(number)",
                            vm: vm,
                            provisioner: Provisioner(type: .github, script: nil, github: github),
                            preRun: type.preRun,
                            postRun: type.postRun,
                            stopAfter: type.stopAfter,
                            healthCheck: type.healthCheck,
                            parkAfter: type.parkAfter,
                            parkFor: type.parkFor
                        )
                    ))
                }
            }
        }
        return runners
    }
}
