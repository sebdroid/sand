import Foundation

// One route of the config as the scheduler sees it: what the picker needs, and how to boot and register a VM for it.
struct ScheduledRoute: Sendable {
    let index: Int
    let label: String
    let title: String
    let typeName: String
    let serverName: String?
    let type: TypeKey
    let server: Int?
    let apiURL: String
    let app: GitHubApp
    let served: Bool
    let onDemand: Bool
    let warm: Int
    let maxRunners: Int?
    let typeMaxRunners: Int?
    let serverMaxRunners: Int?
    let idleTimeout: Duration
    let runnerConfig: Config.RunnerConfig
    let runnerGroup: String?
    let nameBase: String
    let extraLabels: [String]
    // The count its VMs feed, and the one a VM whose run.sh never listened feeds instead.
    let parkUnit: ParkUnit
    let listenUnit: ParkUnit

    var source: Config.VMSource {
        runnerConfig.vm.source
    }

    // Every route of the file, in Config.routes order, so indexes match the demand clients' routes.
    static func routes(config: Config, only: [String] = [], guest: (Config.VM) -> GuestOS? = { $0.guestOverride }) throws -> [ScheduledRoute] {
        let types = config.resolvedRunnerTypes
        return try config.routes(guest: guest).enumerated().compactMap { index, route in
            let served = Config.serves(route.name, only: only)
            let idleTimeout = Duration.seconds(ConfigDuration(route.idleTimeout)?.seconds ?? ConfigDuration(Config.defaultIdleTimeout)?.seconds ?? 300)
            switch route.source {
            case let .runnerType(typeIndex, serverIndex, override):
                let type = types[typeIndex]
                let server = config.github[serverIndex]
                guard let vm = type.vm else {
                    return nil
                }
                // GitHubProvisioner.labels puts self-hosted, the OS, the architecture and sand first.
                let extraLabels = Array(route.labels.dropFirst(4))
                let github = GitHubProvisionerConfig(
                    appId: server.appId,
                    clientId: server.clientId,
                    organization: route.organizations.first ?? route.repositories.first.map(JobRouting.owner(of:)) ?? "",
                    repository: nil,
                    privateKeyPath: server.privateKeyPath,
                    privateKeyCommand: server.privateKeyCommand,
                    runnerName: type.runnerName,
                    extraLabels: extraLabels,
                    runnerGroup: route.runnerGroup,
                    serverUrl: server.serverUrl,
                    registration: override.flatMap { server.overrides[$0].registration } ?? server.registration
                )
                return ScheduledRoute(
                    index: index,
                    label: route.label,
                    title: route.title,
                    typeName: type.name,
                    serverName: route.server,
                    type: .runnerType(typeIndex),
                    server: serverIndex,
                    apiURL: try GitHubHost(serverUrl: server.serverUrl).apiURL,
                    app: server.app ?? .appId(0),
                    served: served,
                    onDemand: route.isOnDemand,
                    warm: served ? route.warm : 0,
                    maxRunners: route.maxRunners,
                    typeMaxRunners: route.typeMaxRunners,
                    serverMaxRunners: route.serverMaxRunners,
                    idleTimeout: idleTimeout,
                    runnerConfig: Config.RunnerConfig(
                        name: type.name,
                        vm: vm,
                        provisioner: .init(type: .github, script: nil, github: github),
                        preRun: type.preRun,
                        postRun: type.postRun,
                        stopAfter: nil,
                        healthCheck: type.healthCheck,
                        parkAfter: type.parkAfter,
                        parkFor: type.parkFor
                    ),
                    runnerGroup: route.runnerGroup,
                    nameBase: type.runnerName,
                    extraLabels: extraLabels,
                    parkUnit: .runnerType(named: type.name),
                    listenUnit: .route(typeNamed: type.name, server: route.server)
                )
            case let .runner(runnerIndex):
                let runner = config.runners[runnerIndex]
                guard let github = runner.provisioner.github else {
                    return nil
                }
                return ScheduledRoute(
                    index: index,
                    label: route.label,
                    title: route.title,
                    typeName: runner.name,
                    serverName: nil,
                    type: .runner(runnerIndex),
                    server: nil,
                    apiURL: try GitHubHost(serverUrl: github.serverUrl).apiURL,
                    app: github.app ?? .appId(0),
                    served: served,
                    onDemand: route.isOnDemand,
                    warm: served ? route.warm : 0,
                    maxRunners: route.maxRunners,
                    typeMaxRunners: nil,
                    serverMaxRunners: nil,
                    idleTimeout: idleTimeout,
                    runnerConfig: runner,
                    runnerGroup: github.runnerGroup,
                    nameBase: github.runnerName,
                    extraLabels: github.extraLabels ?? [],
                    parkUnit: .runner(runner.name),
                    listenUnit: .runner(runner.name)
                )
            }
        }
    }
}
