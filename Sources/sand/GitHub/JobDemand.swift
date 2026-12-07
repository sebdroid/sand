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
    let onDemand: Bool
    let entry: Int?
    let runner: Int?
    let title: String
    let labels: [String]
    let organizations: Set<String>
    let repositories: Set<String>
    let runnerGroup: String?

    // A runners entry's typeIndex follows every runner type, so a type wins a tie and runners keep their order.
    static func routes(config: Config, entries: [Int], runners: [Int] = [], guest: (Config.VM) -> GuestOS?) -> [DemandRoute] {
        config.routes(guest: guest).enumerated().compactMap { index, route in
            let typeIndex: Int
            let entry: Int?
            let runner: Int?
            switch route.source {
            case let .runnerType(type, server, _) where entries.contains(server):
                (typeIndex, entry, runner) = (type, server, nil)
            case let .runner(position) where runners.contains(position):
                (typeIndex, entry, runner) = (config.runnerTypes.count + position, nil, position)
            default:
                return nil
            }
            return DemandRoute(
                index: index,
                typeIndex: typeIndex,
                onDemand: route.isOnDemand,
                entry: entry,
                runner: runner,
                title: route.title,
                labels: route.labels,
                organizations: Set(route.organizations.map { $0.lowercased() }),
                repositories: Set(route.repositories.map { $0.lowercased() }),
                runnerGroup: route.runnerGroup
            )
        }
    }
}

enum RunnerScope: Sendable, Hashable, Codable {
    case organization(String)
    case repository(String)

    private enum CodingKeys: String, CodingKey {
        case organization
        case repository
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let organization = try container.decodeIfPresent(String.self, forKey: .organization) {
            self = .organization(organization)
        } else {
            self = .repository(try container.decode(String.self, forKey: .repository))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .organization(let organization):
            try container.encode(organization, forKey: .organization)
        case .repository(let repository):
            try container.encode(repository, forKey: .repository)
        }
    }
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
