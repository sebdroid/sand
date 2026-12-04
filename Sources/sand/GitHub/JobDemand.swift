import Foundation

struct GitHubJob: Decodable, Sendable {
    let id: Int
    let runId: Int
    let runAttempt: Int?
    let status: String
    let conclusion: String?
    let completedAt: Date?
    let name: String
    let workflowName: String?
    let labels: [String]
    let runnerGroupId: Int?
    let runnerGroupName: String?
    let createdAt: Date
    let runnerName: String?
    let htmlUrl: String?
}

struct GitHubRun: Decodable, Sendable {
    let id: Int
    let status: String?
    let createdAt: Date
    let updatedAt: Date
    let runAttempt: Int?
}

struct QueuedJob: Sendable, Equatable, Hashable {
    let id: Int
    let runId: Int
    let runAttempt: Int?
    let repository: String
    let name: String
    let workflowName: String?
    let labels: [String]
    let runnerGroupId: Int?
    let runnerGroupName: String?
    let createdAt: Date
    let htmlUrl: String?

    // waiting, pending, requested and any status GitHub adds later are not demand.
    static func demand(from job: GitHubJob, repository: String) -> QueuedJob? {
        guard job.status == "queued", job.conclusion == nil, job.completedAt == nil else {
            return nil
        }
        return QueuedJob(
            id: job.id,
            runId: job.runId,
            runAttempt: job.runAttempt,
            repository: repository,
            name: job.name,
            workflowName: job.workflowName,
            labels: job.labels,
            runnerGroupId: job.runnerGroupId,
            runnerGroupName: job.runnerGroupName,
            createdAt: job.createdAt,
            htmlUrl: job.htmlUrl
        )
    }
}

struct DemandRoute: Sendable, Equatable {
    let index: Int
    let typeIndex: Int
    let entry: Int
    let title: String
    let labels: [String]
    let organizations: Set<String>
    let repositories: Set<String>
    let runnerGroup: String?

    // runners entries name a host instead of a github entry, so only runner type routes are taken here.
    static func routes(config: Config, entries: [Int], guest: (Config.VM) -> GuestOS?) -> [DemandRoute] {
        config.routes(guest: guest).enumerated().compactMap { index, route in
            guard case let .runnerType(type, server, _) = route.source, entries.contains(server) else {
                return nil
            }
            return DemandRoute(
                index: index,
                typeIndex: type,
                entry: server,
                title: route.title,
                labels: route.labels,
                organizations: Set(route.organizations.map { $0.lowercased() }),
                repositories: Set(route.repositories.map { $0.lowercased() }),
                runnerGroup: route.runnerGroup
            )
        }
    }
}

enum RunnerScope: Sendable, Hashable {
    case organization(String)
    case repository(String)
}

struct RepositoryInfo: Sendable, Equatable {
    let id: Int
    let name: String
    let fullName: String
    let owner: String
    let isPrivate: Bool
    let archived: Bool
}

struct RunnerGroupInfo: Sendable, Equatable {
    let id: Int
    let name: String
    let visibility: String
    let isDefault: Bool
    let inherited: Bool
    let allowsPublicRepositories: Bool
    let restrictedToWorkflows: Bool
    let selectedWorkflows: [String]
}

struct OrganizationGroups: Sendable, Equatable {
    let groups: [RunnerGroupInfo]
    let selectedRepositories: [Int: Set<Int>]
    let unreadable: [Int: String]
    let visibleGroups: [Int: Set<Int>]
}

struct DemandContext: Sendable {
    let routes: [DemandRoute]
    let listedRepositories: Set<String>
    let repositories: [String: RepositoryInfo]
    let groups: [String: OrganizationGroups]
    var visibilityFailures: [String: String] = [:]
}

enum UnmatchedReason: Sendable, Equatable {
    case noLabels
    case notATarget
    case noRouteWithLabels([String])
    case groupDenies(group: String, reason: String)
    case groupUnknown(group: String, reason: String)
}

enum RouteMatch: Sendable, Equatable {
    case matched(routeIndex: Int, scope: RunnerScope)
    case unmatched(UnmatchedReason)
}
