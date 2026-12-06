import Foundation

// One type on one GitHub server for some of its targets, with its own labels, group and caps.
struct RunnerRoute: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        case runnerType(type: Int, server: Int, override: Int?)
        case runner(Int)
    }

    let source: Source
    let label: String
    let name: String
    let server: String
    let organizations: [String]
    let repositories: [String]
    let runnerGroup: String?
    let labels: [String]
    let guest: GuestOS?
    let warm: Int
    let maxRunners: Int?
    let typeMaxRunners: Int?
    let serverMaxRunners: Int?
    let idleTimeout: String

    var targets: [String] {
        organizations + repositories
    }

    var title: String {
        "\(name) on \(server) (\(targets.joined(separator: ", ")))"
    }

    var isOnDemand: Bool {
        maxRunners.map { $0 > warm } ?? true
    }

    // Apple silicon hosts only run arm64 guests. A guest sand cannot tell counts as macOS.
    static func platform(_ guest: GuestOS?) -> String {
        guest == .linux ? "linux-arm64" : "osx-arm64"
    }
}

// One runner type as one server offers it. Its route is built in a function of its own that is never inlined: as a
// local function of the loop in routes(guest:), Swift 6.3.3's optimizer aborts on it in a release build ("Invalid SIL
// provided to OSSACompleteLifetime", in SILCombine).
private struct TypeOffer {
    let type: Config.ResolvedRunnerType
    let typeIndex: Int
    let guest: GuestOS?
    let server: Config.GitHubServer
    let serverIndex: Int
    let serverName: String
    let serverLabel: String

    @inline(never)
    func route(organizations: [String], repositories: [String], override: Int?) -> RunnerRoute {
        let line = override.map { server.overrides[$0] }
        let warm = line?.warm ?? 0
        let extras = [type.name] + type.extraLabels + (server.extraLabels ?? []) + (line?.extraLabels ?? [])
        return RunnerRoute(
            source: .runnerType(type: typeIndex, server: serverIndex, override: override),
            label: override.map { "\(serverLabel): overrides[\($0)] (\(type.name))" } ?? "\(serverLabel): \(type.name)",
            name: type.name,
            server: serverName,
            organizations: organizations,
            repositories: repositories,
            runnerGroup: organizations.isEmpty ? nil : line?.runnerGroup ?? server.runnerGroup,
            labels: GitHubProvisioner.labels(platform: RunnerRoute.platform(guest), extraLabels: extras),
            guest: guest,
            warm: warm,
            maxRunners: line?.maxRunners ?? (warm > 0 ? warm : nil),
            typeMaxRunners: type.maxRunners,
            serverMaxRunners: server.maxRunners,
            idleTimeout: line?.idleTimeout ?? type.idleTimeout
        )
    }
}

extension Config {
    func routes(guest: (VM) -> GuestOS? = { $0.guestOverride }) -> [RunnerRoute] {
        let types = resolvedRunnerTypes
        var routes: [RunnerRoute] = []
        for (serverIndex, server) in github.enumerated() {
            let serverName = server.resolvedName ?? "github[\(serverIndex)]"
            let serverLabel = githubLabel(serverIndex)
            for typeIndex in offeredTypeIndices(server) {
                let type = types[typeIndex]
                let offer = TypeOffer(
                    type: type, typeIndex: typeIndex, guest: type.vm.flatMap(guest),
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
        for (index, runner) in runners.enumerated() {
            guard runner.provisioner.type == .github, let github = runner.provisioner.github else {
                continue
            }
            let runnerGuest = guest(runner.vm)
            let repository = github.repository.map { "\(github.organization)/\($0)" }
            routes.append(RunnerRoute(
                source: .runner(index),
                label: "runner \(runner.name)",
                name: runner.name,
                server: Config.githubHostName(serverUrl: github.serverUrl) ?? github.serverUrl ?? "github.com",
                organizations: repository == nil ? [github.organization] : [],
                repositories: repository.map { [$0] } ?? [],
                runnerGroup: github.runnerGroup,
                labels: GitHubProvisioner.labels(platform: RunnerRoute.platform(runnerGuest), extraLabels: github.extraLabels),
                guest: runnerGuest,
                warm: runner.resolvedWarm,
                maxRunners: runner.resolvedMaxRunners,
                typeMaxRunners: nil,
                serverMaxRunners: nil,
                idleTimeout: runner.idleTimeout ?? Config.defaultIdleTimeout
            ))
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
                    guard case let .runnerType(_, server, _) = route.source, server == entry, route.isOnDemand else {
                        return false
                    }
                    return (viaOrganization ? route.organizations : route.repositories).contains { $0.lowercased() == name }
                }
            }
            return SharedTarget(kind: shared.kind, target: shared.target, webURL: shared.webURL, entries: entries, throughOrganization: through, onDemand: onDemand)
        }
    }
}

// A warm VM of a runner-type route, run by the loop a runners entry uses. Its VM is <type>-warm<n>, numbered
// from 1 per type over the whole file, so --only never renumbers it.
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
            guard case let .runnerType(typeIndex, serverIndex, override) = route.source, route.warm > 0 else {
                continue
            }
            let first = numbers[typeIndex, default: 0] + 1
            numbers[typeIndex] = first + route.warm - 1
            let type = types[typeIndex]
            let server = github[serverIndex]
            guard let vm = type.vm, let target = route.organizations.first ?? route.repositories.first else {
                continue
            }
            let repository = route.organizations.isEmpty ? target.split(separator: "/", maxSplits: 1).last.map(String.init) : nil
            // GitHubProvisioner.labels puts self-hosted, the OS, the architecture and sand first, so the rest
            // rebuilds the route's labels exactly.
            let github = GitHubProvisionerConfig(
                appId: server.appId,
                clientId: server.clientId,
                organization: repository == nil ? target : JobRouting.owner(of: target),
                repository: repository,
                privateKeyPath: server.privateKeyPath,
                privateKeyCommand: server.privateKeyCommand,
                runnerName: type.runnerName,
                extraLabels: Array(route.labels.dropFirst(4)),
                runnerGroup: route.runnerGroup,
                serverUrl: server.serverUrl,
                registration: override.flatMap { server.overrides[$0].registration } ?? server.registration
            )
            for number in first..<(first + route.warm) {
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
        return runners
    }
}
