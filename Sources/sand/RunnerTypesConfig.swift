import Foundation

// A key that is a name the file chooses, such as a runner type's under overrides.
fileprivate struct NameKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

extension Config {
    static let defaultPollInterval = "30s"
    static let defaultIdleTimeout = "5m"

    struct Defaults: Decodable, Sendable {
        let vm: PartialVM?
        let preRun: String?
        let postRun: String?
        let healthCheck: HealthCheck?
        let extraLabels: [String]?
        let labels: LabelChange?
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
        let labels: LabelChange?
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
            labels: LabelChange? = nil,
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
            self.labels = labels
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
                labels: try container.decodeIfPresent(LabelChange.self, forKey: .labels),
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
            case name, runnerName, vm, preRun, postRun, healthCheck, extraLabels, labels, maxRunners, warm, runnerGroup, idleTimeout, stopAfter, parkAfter, parkFor
        }
    }

    struct GitHubServer: Decodable, Equatable, Sendable {
        // One set of settings for one type, from the map keyed by the type's name or from a line of the older list.
        // Both forms decode to this one list, so routes, their identity and warm VM names do not depend on the form.
        struct Override: Equatable, Sendable {
            enum Place: Equatable, Sendable {
                case list(Int)
                // position is nil for a map written straight under the key, and the index for a list under it.
                case map(key: String, position: Int?)
            }

            let runnerType: String
            let organizations: [String]?
            let repositories: [String]?
            let runnerGroup: String?
            var extraLabels: [String]?
            var labels: LabelChange?
            let warm: Int?
            let maxRunners: Int?
            let idleTimeout: String?
            let registration: GitHubProvisionerConfig.Registration?
            // Part of equality, so moving an entry between the forms is a change to its github entry, which renames
            // its route.
            let place: Place

            fileprivate init(runnerType: String, settings: Settings, place: Place) {
                self.runnerType = runnerType
                organizations = settings.organizations
                repositories = settings.repositories
                runnerGroup = settings.runnerGroup
                extraLabels = settings.extraLabels
                labels = settings.labels
                warm = settings.warm
                maxRunners = settings.maxRunners
                idleTimeout = settings.idleTimeout
                registration = settings.registration
                self.place = place
            }

            fileprivate struct Settings: Decodable {
                let runnerType: String?
                let organizations: [String]?
                let repositories: [String]?
                let runnerGroup: String?
                let extraLabels: [String]?
                let labels: LabelChange?
                let warm: Int?
                let maxRunners: Int?
                let idleTimeout: String?
                let registration: GitHubProvisionerConfig.Registration?
            }

            // What a key of the map holds. Anything else, such as a setting written straight under overrides, is left
            // to ConfigKeys, which knows the types' names and says what to write.
            fileprivate enum Value: Decodable {
                case one(Settings)
                case several([Settings])
                case nothing
                case misplaced

                init(from decoder: Decoder) throws {
                    if (try? decoder.container(keyedBy: NameKey.self)) != nil {
                        self = .one(try Settings(from: decoder))
                        return
                    }
                    if var items = try? decoder.unkeyedContainer() {
                        var entries: [Settings] = []
                        while !items.isAtEnd {
                            let item = try items.superDecoder()
                            guard (try? item.container(keyedBy: NameKey.self)) != nil else {
                                self = .misplaced
                                return
                            }
                            entries.append(try Settings(from: item))
                        }
                        self = entries.isEmpty ? .nothing : .several(entries)
                        return
                    }
                    self = try decoder.singleValueContainer().decodeNil() ? .nothing : .misplaced
                }
            }

            var isListForm: Bool {
                if case .list = place {
                    return true
                }
                return false
            }

            // How messages name the entry: overrides[1] (macos-xcode) in the list, overrides.macos-xcode or
            // overrides.macos-xcode[1] in the map.
            var label: String {
                label(type: runnerType.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            func label(type: String) -> String {
                switch place {
                case .list(let index):
                    type.isEmpty ? "overrides[\(index)]" : "overrides[\(index)] (\(type))"
                case .map(let key, nil):
                    "overrides.\(key)"
                case .map(let key, let position?):
                    "overrides.\(key)[\(position)]"
                }
            }

            var keepsEveryVMWarm: Bool {
                let warm = warm ?? 0
                return warm > 0 && (maxRunners ?? warm) <= warm
            }

            // Setting either target list narrows the entry to what it names; leaving both out covers the server's.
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
        var extraLabels: [String]?
        var labels: LabelChange?
        let maxRunners: Int?
        let pollInterval: String?
        let registration: GitHubProvisionerConfig.Registration?
        let offers: [String]?
        var overrides: [Override]
        // Keys of the map whose value is empty, which add no entry but still have to name a type.
        let emptyOverrideKeys: [String]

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
            labels = try container.decodeIfPresent(LabelChange.self, forKey: .labels)
            maxRunners = try container.decodeIfPresent(Int.self, forKey: .maxRunners)
            pollInterval = try container.decodeIfPresent(String.self, forKey: .pollInterval)
            registration = try container.decodeIfPresent(GitHubProvisionerConfig.Registration.self, forKey: .registration)
            offers = try container.decodeIfPresent([String].self, forKey: .offers)
            let decoded = try Self.decodeOverrides(container)
            overrides = decoded.overrides
            emptyOverrideKeys = decoded.emptyKeys
        }

        private enum CodingKeys: String, CodingKey {
            case name, serverUrl, appId, clientId, privateKeyPath, privateKeyCommand, organizations, repositories, runnerGroup
            case extraLabels, labels, maxRunners, pollInterval, registration, offers, overrides
        }

        // The map is flattened by key, ignoring case, and each key's entries in list order. Routes read only the order
        // within a type, so moving a key in the file is no change to what sand serves.
        private static func decodeOverrides(_ container: KeyedDecodingContainer<CodingKeys>) throws -> (overrides: [Override], emptyKeys: [String]) {
            guard container.contains(.overrides), try !container.decodeNil(forKey: .overrides) else {
                return ([], [])
            }
            if (try? container.nestedUnkeyedContainer(forKey: .overrides)) != nil {
                let lines = try container.decode([Override.Settings].self, forKey: .overrides)
                return (lines.enumerated().map { Override(runnerType: $1.runnerType ?? "", settings: $1, place: .list($0)) }, [])
            }
            let byType = try container.nestedContainer(keyedBy: NameKey.self, forKey: .overrides)
            var overrides: [Override] = []
            var emptyKeys: [String] = []
            let keys = byType.allKeys.enumerated()
                .sorted { ($0.element.stringValue.lowercased(), $0.offset) < ($1.element.stringValue.lowercased(), $1.offset) }
                .map(\.element)
            for key in keys {
                switch try byType.decode(Override.Value.self, forKey: key) {
                case .one(let settings):
                    overrides.append(Override(runnerType: key.stringValue, settings: settings, place: .map(key: key.stringValue, position: nil)))
                case .several(let entries):
                    overrides += entries.enumerated().map {
                        Override(runnerType: key.stringValue, settings: $1, place: .map(key: key.stringValue, position: $0))
                    }
                case .nothing:
                    emptyKeys.append(key.stringValue)
                case .misplaced:
                    break
                }
            }
            return (overrides, emptyKeys)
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
        // defaults' change and the type's own, which a route puts around its github entry's.
        let defaultsLabels: LabelChange?
        let labels: LabelChange?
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
                defaultsLabels: LabelChange.level(extraLabels: defaults?.extraLabels, labels: defaults?.labels),
                labels: LabelChange.level(extraLabels: type.extraLabels, labels: type.labels),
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

    // Every github entry that offers the type, in github order.
    func offeringEntries(ofType typeIndex: Int) -> [Int] {
        github.indices.filter { offeredTypeIndices(github[$0]).contains(typeIndex) }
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
