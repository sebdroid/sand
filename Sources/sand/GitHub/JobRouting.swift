import Foundation

enum JobRouting {
    static func scope(repository: String, context: DemandContext) -> RunnerScope {
        let name = repository.lowercased()
        if context.listedRepositories.contains(name) {
            return .repository(name)
        }
        return .organization(owner(of: name))
    }

    // The job object does not show the group a job asks for, so labels alone pick the route.
    static func match(_ job: QueuedJob, context: DemandContext) -> RouteMatch {
        guard !job.labels.isEmpty else {
            return .unmatched(.noLabels)
        }
        let scope = scope(repository: job.repository, context: context)
        let covering = routes(covering: scope, in: context.routes)
        guard !covering.isEmpty else {
            return .unmatched(.notATarget)
        }
        // A route that takes the job by the labels the config gives it comes before one that takes it only by its
        // version label, so a job that asks for a type named like a version stays with that type.
        let candidates = covering.filter { hasEveryLabel(of: job, route: $0) }.sorted { lhs, rhs in
            let (left, right) = (hasEveryLabel(of: job, in: lhs.configLabels ?? lhs.labels), hasEveryLabel(of: job, in: rhs.configLabels ?? rhs.labels))
            return left == right ? isPreferred(lhs, rhs) : left
        }
        let access = groupAccess(job, scope: scope, context: context)
        let groups = organization(of: scope).flatMap { context.groups[$0] }
        var taker: DemandRoute?
        var refusal: UnmatchedReason?
        for route in candidates where taker == nil {
            switch access(route) {
            case .allowed:
                taker = route
            case .denied(let reason):
                refusal = refusal ?? .groupDenies(group: groupName(route: route, groups: groups), reason: reason)
            case .unknown(let reason):
                refusal = refusal ?? .groupUnknown(group: groupName(route: route, groups: groups), reason: reason)
            }
        }
        if let waiting = waitingForImage(job, covering: covering, held: candidates.isEmpty ? nil : scope, taker: taker, access: access) {
            return .unmatched(waiting)
        }
        if let taker {
            return .matched(routeIndex: taker.index, scope: scope)
        }
        return .unmatched(candidates.isEmpty ? .noRouteWithLabels(job.labels) : refusal ?? .notATarget)
    }

    // Every route that could take the job, not only the best one, so a runner of another route counts as supply.
    static func servingRoutes(_ job: QueuedJob, context: DemandContext) -> Set<Int> {
        guard !job.labels.isEmpty else {
            return []
        }
        let scope = scope(repository: job.repository, context: context)
        let access = groupAccess(job, scope: scope, context: context)
        return Set(routes(covering: scope, in: context.routes).filter { hasEveryLabel(of: job, route: $0) && access($0) == .allowed }.map(\.index))
    }

    // Repository runners always register in the default group, so only organization runners are checked.
    private static func groupAccess(_ job: QueuedJob, scope: RunnerScope, context: DemandContext) -> (DemandRoute) -> GroupAccess {
        guard let organization = organization(of: scope) else {
            return { _ in .allowed }
        }
        let repository = context.repositories[job.repository.lowercased()]
        let groups = context.groups[organization]
        let visibilityFailure = context.visibilityFailures[job.repository.lowercased()]
        return { RunnerGroupAccess.access(route: $0, organization: organization, repository: repository, groups: groups, visibilityFailure: visibilityFailure) }
    }

    private static func organization(of scope: RunnerScope) -> String? {
        guard case let .organization(organization) = scope else {
            return nil
        }
        return organization
    }

    static func owner(of repository: String) -> String {
        repository.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? repository
    }

    static func routes(covering scope: RunnerScope, in routes: [DemandRoute]) -> [DemandRoute] {
        switch scope {
        case .organization(let organization):
            return routes.filter { $0.organizations.contains(organization) }
        case .repository(let repository):
            return routes.filter { $0.repositories.contains(repository) }
        }
    }

    static func hasEveryLabel(of job: QueuedJob, route: DemandRoute) -> Bool {
        hasEveryLabel(of: job, in: route.labels)
    }

    private static func hasEveryLabel(of job: QueuedJob, in labels: [String]) -> Bool {
        let offered = Set(labels.map { $0.lowercased() })
        return job.labels.allSatisfy { offered.contains($0.lowercased()) }
    }

    // A route whose OS label waits for its image's pull may take the job once the pull tells its guest, and one whose
    // version label waits for a VM of its image once that VM says its system. When no route takes the job now, the job
    // waits for any such route its runner group does not refuse. Otherwise it waits only for a route whose OS label
    // waits, that comes before the one that takes it now, that its group takes, and that took it before sand waited for
    // pulls, when a guest it could not tell counted as macOS: so a pull never moves a job to another route. A version
    // never holds back a job that a route takes now.
    private static func waitingForImage(
        _ job: QueuedJob, covering: [DemandRoute], held: RunnerScope?, taker: DemandRoute?, access: (DemandRoute) -> GroupAccess
    ) -> UnmatchedReason? {
        let waiting = covering.compactMap { route -> (route: DemandRoute, kind: ImageWaitRoute.Kind)? in
            guard !hasEveryLabel(of: job, route: route) else {
                return nil
            }
            guard let taker else {
                if case .denied = access(route) {
                    return nil
                }
                return route.wait(for: job.labels).map { (route: route, kind: $0) }
            }
            let tookBefore = isPreferred(route, taker) && access(route) == .allowed && hasEveryLabel(of: job, in: route.oncePulled[.macos] ?? [])
            return tookBefore ? (route: route, kind: .guest) : nil
        }
        // As for the routes that take a job now, one that waits only for the guest comes before one that also needs the
        // version label.
        let waited = waiting.sorted { lhs, rhs in
            let (left, right) = (lhs.kind == .guest, rhs.kind == .guest)
            return left == right ? isPreferred(lhs.route, rhs.route) : left
        }.compactMap { wait in
            wait.route.image.map {
                ImageWaitRoute(
                    index: wait.route.index, title: wait.route.title, typeName: wait.route.template.typeName ?? wait.route.title, image: $0, kind: wait.kind,
                    onDemand: wait.route.onDemand
                )
            }
        }
        return waited.isEmpty ? nil : .waitingForImage(labels: job.labels, routes: waited, held: held)
    }

    // The labels the config decides count, never the OS or the version label. A type that two entries list on one
    // target ties on labels and type. The route that boots on demand wins, since the other entry's idle runners still
    // serve the job, and its busy ones would leave the job waiting.
    private static func isPreferred(_ lhs: DemandRoute, _ rhs: DemandRoute) -> Bool {
        (lhs.preference, lhs.typeIndex, lhs.onDemand ? 0 : 1, lhs.index) < (rhs.preference, rhs.typeIndex, rhs.onDemand ? 0 : 1, rhs.index)
    }

    private static func groupName(route: DemandRoute, groups: OrganizationGroups?) -> String {
        route.runnerGroup ?? RunnerGroupAccess.group(named: nil, in: groups?.groups ?? [])?.name ?? "default"
    }
}

enum GroupAccess: Sendable, Equatable {
    case allowed
    case denied(String)
    case unknown(String)
}

enum RunnerGroupAccess {
    // No name means the organization's own default group, never one inherited from the enterprise.
    static func group(named name: String?, in groups: [RunnerGroupInfo]) -> RunnerGroupInfo? {
        guard let name else {
            return groups.first { $0.isDefault && !$0.inherited }
        }
        let lowercased = name.lowercased()
        return groups.first { $0.name.lowercased() == lowercased }
    }

    // Inherited groups are judged by GitHub's visible_to_repository filter instead, since the
    // documentation does not say what their visibility means in an organization's listing.
    static func groupsToRead(routes: [DemandRoute], organization: String, groups: [RunnerGroupInfo]) -> [RunnerGroupInfo] {
        var seen = Set<Int>()
        return routes
            .filter { $0.organizations.contains(organization.lowercased()) }
            .compactMap { group(named: $0.runnerGroup, in: groups) }
            .filter { !$0.inherited && $0.visibility == "selected" && seen.insert($0.id).inserted }
    }

    static func needsVisibility(_ job: QueuedJob, context: DemandContext) -> Bool {
        guard !job.labels.isEmpty,
              case let .organization(organization) = JobRouting.scope(repository: job.repository, context: context),
              let groups = context.groups[organization]?.groups else {
            return false
        }
        return JobRouting.routes(covering: .organization(organization), in: context.routes)
            .filter { $0.runnerGroup != nil && JobRouting.hasEveryLabel(of: job, route: $0) }
            .contains { group(named: $0.runnerGroup, in: groups)?.inherited == true }
    }

    static func access(route: DemandRoute, organization: String, repository: RepositoryInfo?, groups: OrganizationGroups?, visibilityFailure: String? = nil) -> GroupAccess {
        guard let groups else {
            return .unknown("the runner groups of \(organization) have not been read")
        }
        guard let group = group(named: route.runnerGroup, in: groups.groups) else {
            return .unknown(route.runnerGroup.map { "no runner group named \($0) in \(organization)" } ?? "no default runner group in \(organization)")
        }
        // GitHub gives such a group only jobs defined in its selected workflows, and a job's run path
        // and ref are not compared with selectedWorkflows.
        if group.restrictedToWorkflows {
            return .unknown("runner group \(group.name) is restricted to selected workflows")
        }
        guard let repository else {
            return .unknown("the repository is not in the installation's repository list")
        }
        if group.inherited {
            guard let visible = groups.visibleGroups[repository.id] else {
                if let visibilityFailure {
                    return .unknown("runner group \(group.name) could not be checked for \(repository.fullName): \(visibilityFailure)")
                }
                return .unknown("runner group \(group.name) has not been checked for \(repository.fullName)")
            }
            return visible.contains(group.id) ? .allowed : .denied("runner group \(group.name) is not available to \(repository.fullName)")
        }
        if !repository.isPrivate && !group.allowsPublicRepositories {
            return .denied("runner group \(group.name) does not allow public repositories")
        }
        switch group.visibility {
        case "all":
            return .allowed
        case "private":
            return repository.isPrivate ? .allowed : .denied("runner group \(group.name) allows private repositories only")
        case "selected":
            if let selected = groups.selectedRepositories[group.id] {
                return selected.contains(repository.id) ? .allowed : .denied("runner group \(group.name) does not include \(repository.fullName)")
            }
            return .unknown(groups.unreadable[group.id] ?? "the repositories of runner group \(group.name) have not been read")
        default:
            return .unknown("runner group \(group.name) has visibility \(group.visibility), which sand does not know")
        }
    }
}
