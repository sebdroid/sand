import Foundation

extension Config {
    static let defaultPollInterval = "30s"
    static let defaultIdleTimeout = "5m"

    struct Defaults: Decodable, Sendable {
        let vm: PartialVM?
        let preRun: String?
        let postRun: String?
        let healthCheck: HealthCheck?
        let extraLabels: [String]?
        let idleTimeout: String?
        let parkAfter: String?
        let parkFor: String?
    }

    struct RunnerType: Decodable, Sendable {
        let name: String
        let runnerName: String?
        let vm: PartialVM?
        let preRun: String?
        let postRun: String?
        let healthCheck: HealthCheck?
        let extraLabels: [String]?
        let maxRunners: Int?
        let warm: Int?
        let runnerGroup: String?
        let idleTimeout: String?
        let stopAfter: Int?
        // Kept as written, so parkAfter takes a number or the word never.
        let parkAfter: String?
        let parkFor: String?

        init(
            name: String,
            runnerName: String? = nil,
            vm: PartialVM?,
            preRun: String? = nil,
            postRun: String? = nil,
            healthCheck: HealthCheck? = nil,
            extraLabels: [String]? = nil,
            maxRunners: Int? = nil,
            warm: Int? = nil,
            runnerGroup: String? = nil,
            idleTimeout: String? = nil,
            stopAfter: Int? = nil,
            parkAfter: String? = nil,
            parkFor: String? = nil
        ) {
            self.name = name
            self.runnerName = runnerName
            self.vm = vm
            self.preRun = preRun
            self.postRun = postRun
            self.healthCheck = healthCheck
            self.extraLabels = extraLabels
            self.maxRunners = maxRunners
            self.warm = warm
            self.runnerGroup = runnerGroup
            self.idleTimeout = idleTimeout
            self.stopAfter = stopAfter
            self.parkAfter = parkAfter
            self.parkFor = parkFor
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
                runnerName: try container.decodeIfPresent(String.self, forKey: .runnerName),
                vm: try container.decodeIfPresent(PartialVM.self, forKey: .vm),
                preRun: try container.decodeIfPresent(String.self, forKey: .preRun),
                postRun: try container.decodeIfPresent(String.self, forKey: .postRun),
                healthCheck: try container.decodeIfPresent(HealthCheck.self, forKey: .healthCheck),
                extraLabels: try container.decodeIfPresent([String].self, forKey: .extraLabels),
                maxRunners: try container.decodeIfPresent(Int.self, forKey: .maxRunners),
                warm: try container.decodeIfPresent(Int.self, forKey: .warm),
                runnerGroup: try container.decodeIfPresent(String.self, forKey: .runnerGroup),
                idleTimeout: try container.decodeIfPresent(String.self, forKey: .idleTimeout),
                stopAfter: try container.decodeIfPresent(Int.self, forKey: .stopAfter),
                parkAfter: try container.decodeIfPresent(String.self, forKey: .parkAfter),
                parkFor: try container.decodeIfPresent(String.self, forKey: .parkFor)
            )
        }

        private enum CodingKeys: String, CodingKey {
            case name, runnerName, vm, preRun, postRun, healthCheck, extraLabels, maxRunners, warm, runnerGroup, idleTimeout, stopAfter, parkAfter, parkFor
        }
    }

    struct GitHubServer: Decodable, Equatable, Sendable {
        struct Override: Decodable, Equatable, Sendable {
            let runnerType: String
            let organizations: [String]?
            let repositories: [String]?
            let runnerGroup: String?
            let extraLabels: [String]?
            let warm: Int?
            let maxRunners: Int?
            let idleTimeout: String?
            let registration: GitHubProvisionerConfig.Registration?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                runnerType = try container.decodeIfPresent(String.self, forKey: .runnerType) ?? ""
                organizations = try container.decodeIfPresent([String].self, forKey: .organizations)
                repositories = try container.decodeIfPresent([String].self, forKey: .repositories)
                runnerGroup = try container.decodeIfPresent(String.self, forKey: .runnerGroup)
                extraLabels = try container.decodeIfPresent([String].self, forKey: .extraLabels)
                warm = try container.decodeIfPresent(Int.self, forKey: .warm)
                maxRunners = try container.decodeIfPresent(Int.self, forKey: .maxRunners)
                idleTimeout = try container.decodeIfPresent(String.self, forKey: .idleTimeout)
                registration = try container.decodeIfPresent(GitHubProvisionerConfig.Registration.self, forKey: .registration)
            }

            private enum CodingKeys: String, CodingKey {
                case runnerType, organizations, repositories, runnerGroup, extraLabels, warm, maxRunners, idleTimeout, registration
            }

            var keepsEveryVMWarm: Bool {
                let warm = warm ?? 0
                return warm > 0 && (maxRunners ?? warm) <= warm
            }

            // Setting either target list narrows the line to what it names; leaving both out covers the server's.
            func targets(serverOrganizations: [String], serverRepositories: [String]) -> (organizations: [String], repositories: [String]) {
                if organizations == nil, repositories == nil {
                    return (serverOrganizations, serverRepositories)
                }
                return (organizations ?? [], repositories ?? [])
            }
        }

        let name: String?
        let serverUrl: String?
        let appId: Int?
        let clientId: String?
        var privateKeyPath: String?
        var privateKeyCommand: [String]?
        let organizations: [String]
        let repositories: [String]
        let runnerGroup: String?
        let extraLabels: [String]?
        let maxRunners: Int?
        let pollInterval: String?
        let registration: GitHubProvisionerConfig.Registration?
        let offers: [String]?
        let overrides: [Override]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decodeIfPresent(String.self, forKey: .name)
            serverUrl = try container.decodeIfPresent(String.self, forKey: .serverUrl)
            appId = try container.decodeIfPresent(Int.self, forKey: .appId)
            clientId = try container.decodeIfPresent(String.self, forKey: .clientId)
            privateKeyPath = try container.decodeIfPresent(String.self, forKey: .privateKeyPath)
            privateKeyCommand = try GitHubAppKeySource.decodeCommand(container, forKey: .privateKeyCommand)
            organizations = try container.decodeIfPresent([String].self, forKey: .organizations) ?? []
            repositories = try container.decodeIfPresent([String].self, forKey: .repositories) ?? []
            runnerGroup = try container.decodeIfPresent(String.self, forKey: .runnerGroup)
            extraLabels = try container.decodeIfPresent([String].self, forKey: .extraLabels)
            maxRunners = try container.decodeIfPresent(Int.self, forKey: .maxRunners)
            pollInterval = try container.decodeIfPresent(String.self, forKey: .pollInterval)
            registration = try container.decodeIfPresent(GitHubProvisionerConfig.Registration.self, forKey: .registration)
            offers = try container.decodeIfPresent([String].self, forKey: .offers)
            overrides = try container.decodeIfPresent([Override].self, forKey: .overrides) ?? []
        }

        private enum CodingKeys: String, CodingKey {
            case name, serverUrl, appId, clientId, privateKeyPath, privateKeyCommand, organizations, repositories, runnerGroup
            case extraLabels, maxRunners, pollInterval, registration, offers, overrides
        }

        var resolvedName: String? {
            name ?? Config.githubHostName(serverUrl: serverUrl)
        }

        var resolvedRegistration: GitHubProvisionerConfig.Registration {
            registration ?? .jit
        }

        var app: GitHubApp? {
            GitHubApp(appId: appId, clientId: clientId)
        }

        var privateKeySource: GitHubAppKeySource? {
            GitHubAppKeySource(path: privateKeyPath, command: privateKeyCommand)
        }
    }

    struct ResolvedRunnerType: Equatable, Sendable {
        let name: String
        let runnerName: String
        let vm: VM?
        let preRun: String?
        let postRun: String?
        let healthCheck: HealthCheck?
        let extraLabels: [String]
        let maxRunners: Int?
        let warm: Int?
        let runnerGroup: String?
        let idleTimeout: String
        let stopAfter: Int?
        let parkAfter: String?
        let parkFor: String?

        var park: ParkRule? {
            ParkRule(after: parkAfter, for: parkFor)
        }
    }

    var resolvedRunnerTypes: [ResolvedRunnerType] {
        runnerTypes.map { type in
            ResolvedRunnerType(
                name: type.name,
                runnerName: type.runnerName ?? type.name,
                vm: (type.vm ?? PartialVM()).overlaid(on: defaults?.vm).resolved,
                preRun: type.preRun ?? defaults?.preRun,
                postRun: type.postRun ?? defaults?.postRun,
                healthCheck: type.healthCheck ?? defaults?.healthCheck,
                extraLabels: (defaults?.extraLabels ?? []) + (type.extraLabels ?? []),
                maxRunners: type.maxRunners,
                warm: type.warm,
                runnerGroup: type.runnerGroup,
                idleTimeout: type.idleTimeout ?? defaults?.idleTimeout ?? Self.defaultIdleTimeout,
                stopAfter: type.stopAfter,
                parkAfter: type.parkAfter ?? defaults?.parkAfter,
                parkFor: type.parkFor ?? defaults?.parkFor
            )
        }
    }

    struct TypeReach: Equatable {
        struct Target: Equatable {
            let entry: Int
            let kind: SharedTarget.Kind
            let name: String
        }

        let entries: [Int]
        let targets: [Target]

        // A type's warm keeps VMs for one target, so it has to have exactly one.
        var takesWarm: Bool {
            targets.count == 1
        }

        // A group belongs to the organizations of one server.
        var takesRunnerGroup: Bool {
            entries.count == 1 && targets.contains { $0.kind == .organization }
        }
    }

    static func serves(_ name: String, only: [String]) -> Bool {
        only.isEmpty || only.contains { $0.lowercased() == name.lowercased() }
    }

    func githubLabel(_ index: Int) -> String {
        guard let name = github[index].resolvedName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "github[\(index)]"
        }
        return "github \(name)"
    }

    func pollInterval(for server: GitHubServer) -> String {
        server.pollInterval ?? pollInterval ?? Self.defaultPollInterval
    }

    // offers and overrides refer to types by name ignoring case, as labels do.
    func runnerTypeIndex(named name: String) -> Int? {
        runnerTypes.firstIndex { $0.name.lowercased() == name.lowercased() }
    }

    // Without offers a server offers every type but those script entries use, so that a job never lands on a VM made
    // for another CI system's agent.
    func offeredTypeIndices(_ server: GitHubServer) -> [Int] {
        guard let offers = server.offers else {
            let kept = scriptTypeIndices
            return runnerTypes.indices.filter { !kept.contains($0) }
        }
        let offered = Set(offers.compactMap(runnerTypeIndex(named:)))
        return runnerTypes.indices.filter(offered.contains)
    }

    // Every github entry that offers the type, and each target they list, in github order and then list order. A
    // target two entries list counts twice, as does one spelled twice in one list.
    func reach(ofType typeIndex: Int) -> TypeReach {
        var entries: [Int] = []
        var targets: [TypeReach.Target] = []
        for (index, server) in github.enumerated() where offeredTypeIndices(server).contains(typeIndex) {
            entries.append(index)
            targets += server.organizations.map { TypeReach.Target(entry: index, kind: .organization, name: $0) }
            targets += server.repositories.map { TypeReach.Target(entry: index, kind: .repository, name: $0) }
        }
        return TypeReach(entries: entries, targets: targets)
    }

    var scriptTypeIndices: Set<Int> {
        Set(script.compactMap(scriptRunnerType))
    }

    // A type that only script entries use installs no Actions runner, so the runner cache keys mean nothing for it.
    var runnerTypeIndicesInstallingRunner: Set<Int> {
        Set(github.flatMap(offeredTypeIndices))
    }

    func vmsInstallingRunner(types: [ResolvedRunnerType]) -> [VM] {
        let installing = runnerTypeIndicesInstallingRunner
        return types.enumerated().filter { installing.contains($0.offset) }.compactMap(\.element.vm)
    }

    var typesKeptForScripts: [(type: String, entries: [String])] {
        guard github.contains(where: { $0.offers == nil }) else {
            return []
        }
        return scriptTypeIndices.sorted().map { index in
            (runnerTypes[index].name, script.filter { scriptRunnerType($0) == index }.map(\.name))
        }
    }
}
