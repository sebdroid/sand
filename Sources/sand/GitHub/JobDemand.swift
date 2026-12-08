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
    let entry: Int
    let title: String
    // As sand knows them when the queue is read.
    var labels: [String]
    let organizations: Set<String>
    let repositories: Set<String>
    let runnerGroup: String?
    // The labels the config decides, set once, so that learning a guest never changes which route a job gets.
    let preference: Int
    // While its OS label waits for the pull of its image: the labels it carries once the pull tells each guest.
    var oncePulled: [GuestOS: [String]] = [:]
    var image: String? = nil
    var template = RunnerLabels()
    var vm: Config.VM? = nil

    static func routes(
        config: Config, entries: [Int], guest: (Config.VM) -> GuestOS?, notPulled: (Config.VM) -> Bool = { _ in false }
    ) -> [DemandRoute] {
        let types = config.resolvedRunnerTypes
        return config.routes(guest: guest, notPulled: notPulled).enumerated().compactMap { index, route in
            guard entries.contains(route.source.server) else {
                return nil
            }
            let vm = types[route.source.type].vm
            return DemandRoute(
                index: index,
                typeIndex: route.source.type,
                onDemand: route.isOnDemand,
                entry: route.source.server,
                title: route.title,
                labels: route.resolvedLabels,
                organizations: Set(route.organizations.map { $0.lowercased() }),
                repositories: Set(route.repositories.map { $0.lowercased() }),
                runnerGroup: route.runnerGroup,
                preference: route.labels.configuredCount,
                oncePulled: route.waitsForPull ? Self.oncePulled(route.labels) : [:],
                image: vm?.source.resolvedSource,
                template: route.labels,
                vm: vm
            )
        }
    }

    // The labels worked out again from what sand knows of the guest now.
    func refreshed(guest: (Config.VM) -> GuestOS?, notPulled: (Config.VM) -> Bool) -> DemandRoute {
        guard let vm else {
            return self
        }
        let detected = guest(vm)
        let waits = detected == nil && notPulled(vm)
        let labels = template.forRoute(guest: detected)
        var route = self
        route.labels = labels.resolved(waits ? .withoutOS : .route(guest: detected))
        route.oncePulled = waits ? Self.oncePulled(labels) : [:]
        return route
    }

    private static func oncePulled(_ labels: RunnerLabels) -> [GuestOS: [String]] {
        Dictionary(uniqueKeysWithValues: GuestOS.allCases.map { guest in (guest, labels.forRoute(guest: guest).resolved(.route(guest: guest))) })
    }
}

// A route a queued job waits for: its OS label is known once its image is pulled.
struct ImageWaitRoute: Sendable, Equatable {
    let index: Int
    let title: String
    let typeName: String
    let image: String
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
    // Most preferred route first. held is the job's scope when another route has every label it asks for, but a waited
    // route comes before it: runners of that other route still serve the job.
    case waitingForImage(labels: [String], routes: [ImageWaitRoute], held: RunnerScope? = nil)
    case groupDenies(group: String, reason: String)
    case groupUnknown(group: String, reason: String)
}

enum RouteMatch: Sendable, Equatable {
    case matched(routeIndex: Int, scope: RunnerScope)
    case unmatched(UnmatchedReason)
}
