import Foundation

struct RequestCount: Sendable, Equatable {
    var sent = 0
    var ok = 0
    var notModified = 0
    var other = 0
}

struct InstallationStatus: Sendable, Equatable {
    enum State: Sendable, Equatable {
        case ok
        case held(Hold)
        case notInstalled(String)
        case moved(String)
        case failed(String)
    }

    let id: Int?
    let targets: [String]
    let scopes: [RunnerScope]
    let state: State
    let watchedRepositories: Int
    let notReached: Int
    let skippedRepositories: [String: String]
    let unreadRepositories: [String: String]
    let cappedListings: [String]
    let lapPolls: Int
    let requests: RequestCount
    let rateLimit: RateLimit?
}

struct InstallationDetails: Sendable, Equatable {
    let permissions: [String: String]
    let suspendedAt: String?
}

struct InstallationLists: Sendable, Equatable {
    let archivedLeftOut: Int
    let groups: [String: OrganizationGroups]
}

struct DemandJob: Sendable, Equatable {
    let job: QueuedJob
    let match: RouteMatch
    let servingRoutes: Set<Int>
    let observedAt: ContinuousClock.Instant
}

struct DemandSnapshot: Sendable, Equatable {
    let server: String
    let takenAt: Date
    let jobs: [DemandJob]
    let busyRunnerNames: Set<String>
    let installations: [InstallationStatus]
    let lastSuccessfulPoll: ContinuousClock.Instant?
}

enum JobRecheck: Sendable, Equatable {
    case queued(QueuedJob)
    case notQueued(status: String, conclusion: String?)
    case gone
    case held(Hold)
    case failed(String)
}

protocol JobDemandSource: Sendable {
    var server: String { get }
    var host: GitHubHost { get }
    var app: GitHubApp { get }
    var pollInterval: Duration { get }
    var routes: [DemandRoute] { get }
    func poll() async -> DemandSnapshot
    func recheck(_ job: QueuedJob) async -> JobRecheck
}

extension GitHubDemandClient: JobDemandSource {}

// The github entries that share an API URL and App.
struct DemandClientKey: Sendable, Equatable {
    let apiURL: String
    let app: GitHubApp?
    var githubEntries: [Int] = []
}

extension GitHubDemandClient {
    // In config order, so entries that share an API URL and App share one client.
    static func clientKeys(config: Config) throws -> [DemandClientKey] {
        var keys: [DemandClientKey] = []
        for (index, server) in config.github.enumerated() {
            let apiURL = try GitHubHost(serverUrl: server.serverUrl).apiURL
            if let found = keys.firstIndex(where: { $0.apiURL == apiURL && $0.app == server.app }) {
                keys[found].githubEntries.append(index)
            } else {
                keys.append(DemandClientKey(apiURL: apiURL, app: server.app, githubEntries: [index]))
            }
        }
        return keys
    }

    static let defaultPollSeconds = ConfigDuration(Config.defaultPollInterval)?.seconds ?? 30

    static func pollSeconds(_ server: Config.GitHubServer, config: Config) -> Int {
        ConfigDuration(config.pollInterval(for: server))?.seconds ?? defaultPollSeconds
    }

    // The entry whose pollInterval this one is polled at, as init works it out for their shared client: the shortest,
    // this entry's own when it is as short. nil when a server URL cannot be read.
    static func pollingEntry(of index: Int, config: Config) -> Int? {
        guard let key = try? clientKeys(config: config).first(where: { $0.githubEntries.contains(index) }) else {
            return nil
        }
        let seconds = { (entry: Int) in pollSeconds(config.github[entry], config: config) }
        let shortest = key.githubEntries.map(seconds).min() ?? seconds(index)
        return seconds(index) == shortest ? index : key.githubEntries.first { seconds($0) == shortest }
    }

    // The first github entry of a key gives its credential.
    static func credential(for key: DemandClientKey, config: Config) -> Config.GitHubServer {
        config.github[key.githubEntries[0]]
    }

    static func clients(
        config: Config,
        session: URLSessionProtocol,
        auth: (Config.GitHubServer) throws -> GitHubAuthenticating,
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        notPulled: @escaping @Sendable (Config.VM) -> Bool = { _ in false },
        version: @escaping RouteVersionReader = { _, _ in .known(nil) },
        credentials: GitHubCredentialCache,
        holds: GitHubHolds,
        clock: DemandClock
    ) throws -> [GitHubDemandClient] {
        try clientKeys(config: config).map { key in
            try GitHubDemandClient(
                config: config,
                entries: key.githubEntries,
                session: session,
                auth: auth(credential(for: key, config: config)),
                guest: guest,
                notPulled: notPulled,
                version: version,
                credentials: credentials,
                holds: holds,
                clock: clock
            )
        }
    }
}

// One client per API URL and App, so an installation is polled once and a repository is watched once
// however many github entries name it.
actor GitHubDemandClient {
    static let refreshInterval: Duration = .seconds(600)
    static let visibilityInterval: Duration = .seconds(600)
    static let jobsETagLifetime: Duration = .seconds(300)
    static let jobsConfirmationAge: Duration = .seconds(300)
    static let maxListingPages = 10
    static let maxRememberedRuns = 2_000

    nonisolated let server: String
    nonisolated let host: GitHubHost
    nonisolated let app: GitHubApp
    nonisolated let pollInterval: Duration
    // With the labels known when the client was made; the matcher takes currentRoutes, which each poll works out again.
    nonisolated let routes: [DemandRoute]
    nonisolated let listedRepositories: Set<String>
    nonisolated let organizationTargets: [String]
    nonisolated let repositoryTargets: [String]

    private let auth: GitHubAuthenticating
    private let transport: GitHubTransport
    private let credentials: GitHubCredentialCache
    private let holds: GitHubHolds
    private let clock: DemandClock
    private let log: (@Sendable (LogLevel, String) -> Void)?
    private let guest: @Sendable (Config.VM) -> GuestOS?
    private let notPulled: @Sendable (Config.VM) -> Bool
    private let version: RouteVersionReader
    private var currentRoutes: [DemandRoute]

    private var memories: [Int: InstallationMemory] = [:]
    private var details: [Int: InstallationDetails] = [:]
    private var movedDrops: [String: Int] = [:]
    private var lastSuccessfulPoll: ContinuousClock.Instant?
    private var runningPoll: Task<DemandSnapshot, Never>?
    private var rechecked: [Int: RecheckMark] = [:]
    private var lookupStart = 0
    private var answers = 0
    private var gateBusy = false
    private var urgentWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waitingRequests: Int {
        urgentWaiters.count + waiters.count
    }

    var rememberedRunIDs: Set<Int> {
        Set(memories.values.flatMap { $0.repositoryMemories.values.flatMap(\.runs.keys) })
    }

    init(
        config: Config,
        entries: [Int],
        session: URLSessionProtocol,
        auth: GitHubAuthenticating,
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        notPulled: @escaping @Sendable (Config.VM) -> Bool = { _ in false },
        version: @escaping RouteVersionReader = { _, _ in .known(nil) },
        credentials: GitHubCredentialCache,
        holds: GitHubHolds,
        clock: DemandClock,
        log: (@Sendable (LogLevel, String) -> Void)? = nil
    ) throws {
        let servers = entries.map { config.github[$0] }
        precondition(!servers.isEmpty, "a demand client needs a github entry")
        host = try GitHubHost(serverUrl: servers[0].serverUrl)
        app = auth.app
        server = zip(entries, servers).map { $1.resolvedName ?? "github[\($0)]" }.joined(separator: ", ")
        let topLevel = config.pollInterval.flatMap { ConfigDuration($0)?.seconds } ?? Self.defaultPollSeconds
        let shortest = servers.map { Self.pollSeconds($0, config: config) }.min() ?? topLevel
        pollInterval = .seconds(shortest)
        let routes = DemandRoute.routes(config: config, entries: entries, guest: guest, notPulled: notPulled, version: version)
        self.routes = routes
        currentRoutes = routes
        self.guest = guest
        self.notPulled = notPulled
        self.version = version
        listedRepositories = Set(servers.flatMap { $0.repositories.map { $0.lowercased() } })
        organizationTargets = Self.unique(servers.flatMap { $0.organizations.map { $0.lowercased() } })
        repositoryTargets = Self.unique(servers.flatMap { $0.repositories.map { $0.lowercased() } })
        self.auth = auth
        transport = GitHubTransport.demand(host: host, session: session)
        self.credentials = credentials
        self.holds = holds
        self.clock = clock
        self.log = log
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func installationDetails(_ id: Int) -> InstallationDetails? {
        details[id]
    }

    func installationLists(_ id: Int) -> InstallationLists? {
        guard let memory = memories[id], let repositories = memory.repositories else {
            return nil
        }
        let ownedBy = Set(memory.organizations)
        let listed = Set(memory.repositoryTargets)
        let archived = repositories.values.filter { $0.archived && (ownedBy.contains($0.owner.lowercased()) || listed.contains($0.fullName.lowercased())) }
        return InstallationLists(archivedLeftOut: archived.count, groups: memory.groups)
    }

    func poll() async -> DemandSnapshot {
        await poll(pollsLeft: nil)
    }

    // A call while a poll runs joins it, so two polls never advance the cursor or write memory at once.
    func poll(pollsLeft: Int?) async -> DemandSnapshot {
        if let running = runningPoll {
            return await running.value
        }
        let task = Task {
            let snapshot = await runPoll(pollsLeft: pollsLeft)
            runningPoll = nil
            return snapshot
        }
        runningPoll = task
        return await task.value
    }

    // Asked by ID right before a boot, ahead of the poll's next request and outside its cap. Only `queued`
    // lets the caller boot.
    func recheck(_ job: QueuedJob) async -> JobRecheck {
        let name = job.repository.lowercased()
        guard let id = memories.keys.sorted().first(where: { memories[$0]?.repositories?[name] != nil }) else {
            return .failed("\(job.repository) is not in the repository list of any installation this client reads")
        }
        if let hold = await holds.hold(for: pollingKey(id)) {
            return .held(hold)
        }
        let installation = GitHubCredentialCache.Installation(apiURL: host.apiURL, app: app, id: id)
        let token: String
        do {
            token = try await credentials.accessToken(for: installation) { [self] in
                try await mint(id, urgent: true)
            }
        } catch {
            let failure = DemandFailure(error)
            if failure.dropsInstallation {
                await credentials.dropInstallation(installation)
            }
            switch failure.state {
            case .held(let hold):
                return .held(hold)
            case .notInstalled(let message), .moved(let message), .failed(let message):
                return .failed(message)
            case .ok:
                return .failed("could not get a token for installation \(id)")
            }
        }
        guard let url = try? host.endpoint("/repos/\(job.repository)/actions/jobs/\(job.id)") else {
            return .failed("job \(job.id) of \(job.repository) does not make a valid URL")
        }
        let exchange = await send(GitHubRequest(method: "GET", url: url, token: token), key: pollingKey(id), urgent: true)
        switch exchange.responseClass {
        case .success:
            guard let body = exchange.body, let answered = try? Self.decoder().decode(GitHubJob.self, from: body) else {
                return .failed("the recheck of job \(job.id) answered a body sand could not read")
            }
            if let queued = QueuedJob.demand(from: answered, repository: job.repository) {
                return .queued(queued)
            }
            if let answer = exchange.answer {
                rechecked[job.id] = RecheckMark(run: answered.runId, answer: answer)
            }
            return .notQueued(status: answered.status, conclusion: answered.conclusion)
        case .notFound:
            return .gone
        case .hold(let hold):
            return .held(hold)
        default:
            guard case .failed(let message) = exchange.failureState(doing: "the recheck of job \(job.id) of \(job.repository)") else {
                return .failed("the recheck of job \(job.id) of \(job.repository) failed")
            }
            return .failed(message)
        }
    }

    private func runPoll(pollsLeft: Int?) async -> DemandSnapshot {
        let started = clock.instant()
        currentRoutes = Self.refreshed(routes, guest: guest, notPulled: notPulled, version: version)
        let targets = self.targets
        var resolved: [Int: Result<Int, DemandFailure>] = [:]
        var silent = false
        // A host that has stopped answering costs one timeout per poll, not one per target, and the next
        // poll starts after the target that got no answer so every target is reached in turn.
        for index in Array(lookupStart..<targets.count) + Array(0..<min(lookupStart, targets.count)) {
            let result = await resolve(targets[index], sendLookup: !silent)
            if case .failure(let failure) = result, failure.noAnswer, !silent {
                silent = true
                lookupStart = (index + 1) % targets.count
            }
            resolved[index] = result
        }
        var statuses: [InstallationStatus] = []
        var installations: [Int: [Target]] = [:]
        for (index, target) in targets.enumerated() {
            switch resolved[index] {
            case nil:
                continue
            case .success(let id):
                installations[id, default: []].append(target)
            case .failure(let failure):
                statuses.append(InstallationStatus(
                    id: nil,
                    targets: [target.description],
                    scopes: [target.scope],
                    state: failure.state,
                    watchedRepositories: 0,
                    notReached: 0,
                    skippedRepositories: [:],
                    unreadRepositories: [:],
                    cappedListings: [],
                    lapPolls: 0,
                    requests: RequestCount(),
                    rateLimit: nil
                ))
            }
        }
        var busy = Set<String>()
        for id in installations.keys.sorted() {
            var progress = PollProgress()
            statuses.append(await pollInstallation(id, targets: installations[id] ?? [], pollsLeft: pollsLeft, progress: &progress))
            busy.formUnion(progress.busy)
        }
        boundRememberedRuns()
        pruneRechecked()
        let healthy = statuses.allSatisfy { status in
            switch status.state {
            case .held, .failed:
                return false
            case .ok, .notInstalled, .moved:
                return status.unreadRepositories.isEmpty
            }
        }
        if healthy {
            lastSuccessfulPoll = started
        }
        return DemandSnapshot(
            server: server,
            takenAt: clock.date(),
            jobs: rememberedJobs(),
            busyRunnerNames: busy,
            installations: statuses,
            lastSuccessfulPoll: lastSuccessfulPoll
        )
    }

    private var targets: [Target] {
        organizationTargets.map { Target.organization($0) } + repositoryTargets.map { name in
            let owner = JobRouting.owner(of: name)
            return Target.repository(owner: owner, name: String(name.dropFirst(owner.count + 1)))
        }
    }

    // A target whose installation is cached resolves without a request even when sendLookup is false.
    private func resolve(_ target: Target, sendLookup: Bool) async -> Result<Int, DemandFailure> {
        let scope = GitHubCredentialCache.Scope(apiURL: host.apiURL, app: app, organization: target.owner, repository: target.repository)
        let server = server
        do {
            let id = try await credentials.installationID(for: scope) { [self] in
                guard sendLookup else {
                    throw DemandFailure(.failed("not tried: \(server) did not answer"))
                }
                return try await lookUp(target)
            }
            return .success(id)
        } catch {
            return .failure(DemandFailure(error))
        }
    }

    private func lookUp(_ target: Target) async throws -> Int {
        let path: String
        switch target {
        case .organization(let organization):
            path = "/orgs/\(organization)/installation"
        case .repository(let owner, let name):
            path = "/repos/\(owner)/\(name)/installation"
        }
        let exchange = try await sendWithJWT(method: "GET", path: path)
        switch exchange.responseClass {
        case .success:
            guard let body = exchange.body, let installation = try? Self.decoder().decode(InstallationPayload.self, from: body) else {
                throw DemandFailure(.failed("the installation lookup for \(target) answered a body sand could not read"))
            }
            details[installation.id] = InstallationDetails(permissions: installation.permissions ?? [:], suspendedAt: installation.suspendedAt)
            return installation.id
        case .redirected(let status) where target.repository != nil:
            throw DemandFailure(.moved("the installation lookup for \(target) answered \(status); the repository was renamed or transferred"))
        case .notFound:
            throw DemandFailure(.notInstalled("the App is not installed on \(target) (404 \(exchange.message))"))
        default:
            var failure = DemandFailure(exchange.failureState(doing: "the installation lookup for \(target)"))
            if case .noResponse = exchange {
                failure.noAnswer = true
            }
            throw failure
        }
    }

    private func mint(_ id: Int, urgent: Bool = false) async throws -> GitHubCredentialCache.AccessToken {
        let exchange = try await sendWithJWT(method: "POST", path: "/app/installations/\(id)/access_tokens", urgent: urgent)
        switch exchange.responseClass {
        case .success:
            guard let body = exchange.body, let payload = try? Self.decoder().decode(AccessTokenPayload.self, from: body) else {
                throw DemandFailure(.failed("the token mint for installation \(id) answered a body sand could not read"))
            }
            let expiresAt = payload.expiresAt.flatMap { try? Date($0, strategy: .iso8601) }
            return GitHubCredentialCache.AccessToken(value: payload.token, expiresAt: expiresAt)
        case .notFound:
            throw DemandFailure(.notInstalled("installation \(id) answered 404 to the token mint"), dropsInstallation: true)
        default:
            throw DemandFailure(exchange.failureState(doing: "the token mint for installation \(id)"))
        }
    }

    // A 401 can mean the key was deleted on GitHub, so the key is loaded again once, as GitHubService does.
    private func sendWithJWT(method: String, path: String, urgent: Bool = false) async throws -> Exchange {
        let generation = auth.keyGeneration
        let exchange = try await sendSignedOnce(method: method, path: path, urgent: urgent)
        guard exchange.response?.status == 401 else {
            return exchange
        }
        let reload = await auth.reloadKey(rejectedGeneration: generation)
        if let line = reload?.logLine {
            log?(line.level, line.message)
        }
        guard reload?.outcome == .replaced else {
            return exchange
        }
        return try await sendSignedOnce(method: method, path: path, urgent: urgent)
    }

    private func sendSignedOnce(method: String, path: String, urgent: Bool) async throws -> Exchange {
        let jwt: String
        do {
            jwt = try auth.token(now: clock.date())
        } catch {
            throw DemandFailure(.failed("could not sign the App's JWT: \(error)"))
        }
        let url: URL
        do {
            url = try host.endpoint(path)
        } catch {
            throw DemandFailure(.failed("\(path) is not a valid URL"))
        }
        return await send(GitHubRequest(method: method, url: url, token: jwt), key: appKey, urgent: urgent)
    }

    private func pollInstallation(_ id: Int, targets: [Target], pollsLeft: Int?, progress: inout PollProgress) async -> InstallationStatus {
        let started = clock.instant()
        memories[id]?.unread = [:]
        memories[id]?.visibilityFailures = [:]
        if let deadlines = memories[id]?.notBefore {
            memories[id]?.notBefore = deadlines.filter { $0.value > started }
        }
        let installation = GitHubCredentialCache.Installation(apiURL: host.apiURL, app: app, id: id)
        let token: String
        do {
            token = try await credentials.accessToken(for: installation) { [self] in
                try await mint(id)
            }
        } catch {
            let failure = DemandFailure(error)
            if failure.dropsInstallation {
                await credentials.dropInstallation(installation)
                memories[id] = nil
            }
            return await status(id, targets: targets, state: failure.state, progress: progress)
        }
        memories[id, default: InstallationMemory()].organizations = targets.compactMap(\.organization)
        memories[id, default: InstallationMemory()].repositoryTargets = targets.compactMap(\.fullName)

        if let hold = await holds.hold(for: pollingKey(id)) {
            return await status(id, targets: targets, state: .held(hold), progress: progress)
        }
        let cap = RequestBudget.cap(rateLimit: await holds.rateLimit(for: pollingKey(id)), now: clock.instant(), pollInterval: pollInterval, pollsLeft: pollsLeft)
        var state = InstallationStatus.State.ok
        if isRefreshDue(id) {
            switch await refresh(id, token: token, progress: &progress) {
            case .refreshed:
                await checkListedRepositories(id)
            case .held(let hold):
                return await status(id, targets: targets, state: .held(hold), progress: progress)
            case .failed(let message):
                guard memories[id]?.repositories != nil else {
                    return await status(id, targets: targets, state: .failed(message), progress: progress)
                }
                state = .failed("\(message); the lists read before are used until a refresh succeeds")
            }
        }
        let (stopped, notReached) = await readWatchList(id, token: token, cap: cap, progress: &progress)
        return await status(id, targets: targets, state: stopped ?? state, progress: progress, notReached: notReached)
    }

    private func status(_ id: Int, targets: [Target], state: InstallationStatus.State, progress: PollProgress, notReached: Int? = nil) async -> InstallationStatus {
        let memory = memories[id]
        let watched = memory?.watchList.count ?? 0
        let rateLimit = await holds.rateLimit(for: pollingKey(id))
        let normalCap = RequestBudget.cap(rateLimit: rateLimit, now: clock.instant(), pollInterval: pollInterval)
        return InstallationStatus(
            id: id,
            targets: targets.map(\.description),
            scopes: targets.map(\.scope),
            state: state,
            watchedRepositories: watched,
            notReached: notReached ?? watched,
            skippedRepositories: (memory?.missingTargets ?? [:]).merging(memory?.skipped ?? [:]) { first, _ in first },
            unreadRepositories: memory?.unread ?? [:],
            cappedListings: progress.cappedListings,
            lapPolls: watched == 0 ? 0 : Int((Double(2 * watched) / Double(max(normalCap, 1))).rounded(.up)),
            requests: progress.requests,
            rateLimit: rateLimit
        )
    }

    private func isRefreshDue(_ id: Int) -> Bool {
        guard let memory = memories[id], let lastRefresh = memory.lastRefresh, !memory.refreshDue else {
            return true
        }
        return clock.instant() - lastRefresh >= Self.refreshInterval
    }

    private func refresh(_ id: Int, token: String, progress: inout PollProgress) async -> RefreshOutcome {
        let started = clock.instant()
        let repositoriesRead = await readPages(RepositoriesPage.self, id: id, path: "/installation/repositories?per_page=100", owner: .refresh, token: token, progress: &progress)
        if case .notFound(let message) = repositoriesRead.stop {
            await credentials.dropInstallation(GitHubCredentialCache.Installation(apiURL: host.apiURL, app: app, id: id))
            memories[id] = nil
            return .failed("the repository list of installation \(id) answered 404 \(message), so its targets are looked up again at the next poll")
        }
        if let outcome = await refreshFailure(repositoriesRead, id: id, list: "the repository list of installation \(id)") {
            return outcome
        }
        let repositories = repositoriesRead.pages.flatMap(\.repositories).map(\.info)
        let organizations = memories[id]?.organizations ?? []
        var groups: [String: OrganizationGroups] = [:]
        for organization in organizations where routes.contains(where: { $0.organizations.contains(organization) }) {
            let groupsRead = await readPages(RunnerGroupsPage.self, id: id, path: "/orgs/\(organization)/actions/runner-groups?per_page=100", owner: .refresh, token: token, progress: &progress)
            if let outcome = await refreshFailure(groupsRead, id: id, list: "the runner group list of \(organization)") {
                return outcome
            }
            let found = groupsRead.pages.flatMap(\.runnerGroups).map(\.info)
            var selected: [Int: Set<Int>] = [:]
            var unreadable: [Int: String] = [:]
            for group in RunnerGroupAccess.groupsToRead(routes: routes, organization: organization, groups: found) {
                let path = "/orgs/\(organization)/actions/runner-groups/\(group.id)/repositories?per_page=100"
                let read = await readPages(GroupRepositoriesPage.self, id: id, path: path, owner: .refresh, token: token, progress: &progress)
                if case .held(let hold) = read.stop {
                    return .held(hold)
                }
                if read.complete {
                    selected[group.id] = Set(read.pages.flatMap(\.repositories).map(\.id))
                } else {
                    unreadable[group.id] = read.stop?.message ?? "the repository list of runner group \(group.name) did not reach its last page"
                }
            }
            groups[organization] = OrganizationGroups(groups: found, selectedRepositories: selected, unreadable: unreadable, visibleGroups: [:])
        }

        var memory = memories[id] ?? InstallationMemory()
        memory.repositories = Dictionary(repositories.map { ($0.fullName.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        memory.groups = groups
        memory.lastRefresh = started
        memory.refreshDue = false
        memory.skipped = [:]
        memory.forbidden = []
        memory.answeredSinceRefresh = false
        let ownedBy = Set(memory.organizations)
        let listed = Set(memory.repositoryTargets)
        memory.watchList = repositories
            .filter { !$0.archived && (ownedBy.contains($0.owner.lowercased()) || listed.contains($0.fullName.lowercased())) }
            .map { $0.fullName.lowercased() }
            .sorted()
        memories[id] = memory
        for name in Set(memory.repositoryMemories.keys).subtracting(memory.watchList) {
            dropRepository(id, name)
        }
        return .refreshed
    }

    private func refreshFailure<Page>(_ read: PageRead<Page>, id: Int, list: String) async -> RefreshOutcome? {
        switch read.stop {
        case nil:
            return read.complete ? nil : .failed("\(list) did not reach its last page")
        case .held(let hold):
            return .held(hold)
        case .missingPermission(let message):
            let hold = permissionHold("\(list) answered 403 \(message)")
            await holds.place(hold, for: pollingKey(id))
            return .held(hold)
        case .failed(422, _):
            let hold = Hold(
                until: clock.instant() + GitHubResponseClassifier.minimumHold,
                untilDate: clock.date().addingTimeInterval(GitHubResponseClassifier.minimumHold.seconds),
                reason: .rateLimited
            )
            await holds.place(hold, for: pollingKey(id))
            return .held(hold)
        case .some(let stop):
            return .failed("\(list): \(stop.message)")
        }
    }

    // A listed repository that its installation no longer returns was transferred, or the App's repository
    // selection changed; no 404 shows this, because the old installation still exists.
    private func checkListedRepositories(_ id: Int) async {
        guard let memory = memories[id], let repositories = memory.repositories else {
            return
        }
        var missing: [String: String] = [:]
        var dropped = false
        for target in memory.repositoryTargets {
            guard repositories[target] == nil else {
                movedDrops[target] = nil
                continue
            }
            missing[target] = "not returned by the repository list of installation \(id)"
            if movedDrops[target] != id {
                movedDrops[target] = id
                if !dropped {
                    dropped = true
                    await credentials.dropInstallation(GitHubCredentialCache.Installation(apiURL: host.apiURL, app: app, id: id))
                }
            }
        }
        memories[id]?.missingTargets = missing
    }

    private func readWatchList(_ id: Int, token: String, cap: Int, progress: inout PollProgress) async -> (stopped: InstallationStatus.State?, notReached: Int) {
        let cursor = memories[id]?.cursor
        let order = RequestBudget.order(memories[id]?.watchList ?? [], startingAt: cursor?.repository)
        for (position, name) in order.enumerated() {
            guard memories[id]?.skipped[name] == nil, let repository = memories[id]?.repositories?[name] else {
                continue
            }
            let resume = position == 0 && cursor?.repository == name ? cursor?.resume : nil
            guard cap - progress.requests.sent >= (resume == nil ? 2 : 1) else {
                memories[id]?.cursor = Cursor(repository: name, resume: resume)
                return (nil, order.count - position)
            }
            let sentBefore = progress.requests.sent
            switch await readRepository(id, repository, resume: resume, token: token, cap: cap, progress: &progress) {
            case .done:
                continue
            case .cut(let resume):
                memories[id]?.cursor = Cursor(repository: name, resume: resume)
                return (nil, order.count - position)
            // The next poll starts with this repository and its whole cap. Listings that did not fit even
            // in a whole cap are passed over, or they would hold the cursor for good.
            case .listingCut where sentBefore > 0:
                memories[id]?.cursor = Cursor(repository: name, resume: nil)
                return (nil, order.count - position)
            case .listingCut:
                memories[id]?.cursor = position + 1 < order.count ? Cursor(repository: order[position + 1], resume: nil) : nil
                return (nil, order.count - position - 1)
            case .stopped(let state):
                memories[id]?.cursor = Cursor(repository: name, resume: nil)
                return (state, order.count - position)
            }
        }
        memories[id]?.cursor = nil
        return (nil, 0)
    }

    private func readRepository(_ id: Int, _ repository: RepositoryInfo, resume: Resume?, token: String, cap: Int, progress: inout PollProgress) async -> RepositoryOutcome {
        let name = repository.fullName.lowercased()
        let pending: [Int]
        var page = resume?.page
        var gathered = resume?.gathered ?? []
        var gatheredFrom = resume?.gatheredFrom
        if let resume {
            pending = resume.runs
        } else {
            var listed = Set<Int>()
            var complete = true
            for status in ["queued", "in_progress"] {
                let path = "/repos/\(repository.fullName)/actions/runs?status=\(status)&per_page=100&exclude_pull_requests=true"
                let read = await readPages(RunsPage.self, id: id, path: path, owner: .repository(name), token: token, maxPages: Self.maxListingPages, cap: cap, progress: &progress)
                if let stop = read.stop, let outcome = await repositoryStop(stop, id: id, name: name, run: nil) {
                    return outcome
                }
                let now = clock.instant()
                for run in read.pages.flatMap(\.workflowRuns) {
                    listed.insert(run.id)
                    remember(run, listedAs: status, in: repository, id: id, at: now)
                }
                if read.capped, let first = read.first {
                    progress.cappedListings.append(first.absoluteString)
                }
                if read.cutAt != nil {
                    return .listingCut
                }
                complete = complete && read.complete
            }
            if complete, let runs = memories[id]?.repositoryMemories[name]?.runs.keys {
                for run in Set(runs).subtracting(listed) {
                    dropRun(id, name, run)
                }
            }
            pending = runsNeedingJobs(id, name)
        }

        for (index, runId) in pending.enumerated() {
            guard let run = memories[id]?.repositoryMemories[name]?.runs[runId] else {
                page = nil
                gathered = []
                gatheredFrom = nil
                continue
            }
            if progress.requests.sent >= cap {
                return .cut(Resume(runs: Array(pending[index...]), page: page, gathered: gathered, gatheredFrom: gatheredFrom))
            }
            let path = "/repos/\(repository.fullName)/actions/runs/\(runId)/jobs?filter=latest&per_page=100"
            let read = await readPages(JobsPage.self, id: id, path: path, from: page, owner: .run(runId), token: token, etagLifetime: Self.jobsETagLifetime, cap: cap, progress: &progress)
            let readJobs = read.pages.flatMap(\.jobs)
            progress.busy.formUnion(readJobs.filter { $0.status == "in_progress" }.compactMap(\.runnerName).filter { !$0.isEmpty })
            let jobs = gathered + readJobs
            let jobsAnswer = [gatheredFrom, read.firstAnswer].compactMap { $0 }.min()
            page = nil
            gathered = []
            gatheredFrom = nil
            if let cutAt = read.cutAt {
                return .cut(Resume(runs: Array(pending[index...]), page: cutAt, gathered: jobs, gatheredFrom: jobsAnswer))
            }
            if let stop = read.stop, let outcome = await repositoryStop(stop, id: id, name: name, run: runId) {
                return outcome
            }
            if read.complete {
                let now = clock.instant()
                memories[id]?.repositoryMemories[name]?.runs[runId]?.jobs = jobs
                memories[id]?.repositoryMemories[name]?.runs[runId]?.jobsConfirmedAt = now
                memories[id]?.repositoryMemories[name]?.runs[runId]?.jobsReadFor = RunVersion(run.run)
                memories[id]?.repositoryMemories[name]?.runs[runId]?.jobsAnswer = jobsAnswer
                memories[id]?.repositoryMemories[name]?.runs[runId]?.confirmedAt = now
            }
        }
        return await readVisibility(id, repository, token: token, cap: cap, progress: &progress) ?? .done
    }

    private func remember(_ run: GitHubRun, listedAs status: String, in repository: RepositoryInfo, id: Int, at now: ContinuousClock.Instant) {
        let name = repository.fullName.lowercased()
        if memories[id]?.repositoryMemories[name] == nil {
            memories[id]?.repositoryMemories[name] = RepositoryMemory(fullName: repository.fullName)
        }
        if memories[id]?.repositoryMemories[name]?.runs[run.id] == nil {
            memories[id]?.repositoryMemories[name]?.runs[run.id] = RunMemory(run: run, status: status, confirmedAt: now)
        } else {
            memories[id]?.repositoryMemories[name]?.runs[run.id]?.run = run
            memories[id]?.repositoryMemories[name]?.runs[run.id]?.status = status
            memories[id]?.repositoryMemories[name]?.runs[run.id]?.confirmedAt = now
        }
    }

    // Queued runs only when they are new, changed, or their jobs were last confirmed 5 minutes ago, since
    // most new demand arrives with a new run. In-progress runs every poll, because a needs: job or a
    // released matrix leg can become queued without the run showing it.
    private func runsNeedingJobs(_ id: Int, _ name: String) -> [Int] {
        let runs = memories[id]?.repositoryMemories[name]?.runs.values.map { $0 } ?? []
        let now = clock.instant()
        let oldestFirst: (RunMemory, RunMemory) -> Bool = { ($0.run.createdAt, $0.run.id) < ($1.run.createdAt, $1.run.id) }
        let queued = runs.filter { run in
            guard run.status == "queued" else {
                return false
            }
            guard let confirmed = run.jobsConfirmedAt, run.jobsReadFor == RunVersion(run.run) else {
                return true
            }
            return now - confirmed >= Self.jobsConfirmationAge
        }
        let inProgress = runs.filter { $0.status == "in_progress" }
        return (queued.sorted(by: oldestFirst) + inProgress.sorted(by: oldestFirst)).map(\.run.id)
    }

    // Groups inherited from the enterprise are judged by GitHub's own visible_to_repository filter.
    private func readVisibility(_ id: Int, _ repository: RepositoryInfo, token: String, cap: Int, progress: inout PollProgress) async -> RepositoryOutcome? {
        let name = repository.fullName.lowercased()
        let now = clock.instant()
        if let answer = memories[id]?.visibility[name], now - answer.at < Self.visibilityInterval {
            return nil
        }
        let context = demandContext(installations: [id])
        let jobs = queuedJobs(in: memories[id]?.repositoryMemories[name])
        guard jobs.contains(where: { RunnerGroupAccess.needsVisibility($0.job, context: context) }), progress.requests.sent < cap else {
            return nil
        }
        let path = "/orgs/\(repository.owner)/actions/runner-groups?visible_to_repository=\(repository.name)&per_page=100"
        let read = await readPages(RunnerGroupsPage.self, id: id, path: path, owner: .visibility(name), token: token, cap: cap, progress: &progress)
        let what = "the runner groups visible to \(name)"
        switch read.stop {
        case .held(let hold):
            memories[id]?.visibilityFailures[name] = read.stop?.message
            return .stopped(.held(hold))
        case .failed(401, let message):
            memories[id]?.visibilityFailures[name] = "401 \(message)"
            return .stopped(.failed("\(what) answered 401 \(message)"))
        case .failed(nil, let message):
            memories[id]?.visibilityFailures[name] = "no answer: \(message)"
            return .stopped(.failed("\(what) got no answer: \(message)"))
        case .skipped:
            return nil
        default:
            break
        }
        guard read.cutAt == nil else {
            return nil
        }
        guard read.complete else {
            let failure = read.stop?.message ?? "the list did not reach its last page"
            memories[id]?.visibility[name] = nil
            memories[id]?.visibilityFailures[name] = failure
            noteUnread(id, name, "\(what): \(failure)")
            return nil
        }
        memories[id]?.visibility[name] = VisibilityAnswer(groups: Set(read.pages.flatMap(\.runnerGroups).map(\.id)), at: now)
        return nil
    }

    // A request that got no usable answer leaves the repository's earlier memory in use, and the poll is
    // not counted as successful.
    private func noteUnread(_ id: Int, _ name: String, _ reason: String) {
        if memories[id]?.unread[name] == nil {
            memories[id]?.unread[name] = reason
        }
    }

    private func repositoryStop(_ stop: PageStop, id: Int, name: String, run: Int?) async -> RepositoryOutcome? {
        let what = run.map { "the jobs of run \($0) of \(name)" } ?? "the run listings of \(name)"
        switch stop {
        case .held(let hold):
            return .stopped(.held(hold))
        case .redirected(let status):
            dropRepository(id, name)
            memories[id]?.skipped[name] = "answered \(status); the repository was renamed or transferred"
            memories[id]?.refreshDue = true
            return .done
        case .notFound(let message):
            if let run {
                dropRun(id, name, run)
                return nil
            }
            dropRepository(id, name)
            memories[id]?.skipped[name] = "404 \(message)"
            return .done
        // Actions: read is granted per installation, so a missing permission shows on every repository,
        // while one repository's 403 must not stop the others.
        case .missingPermission(let message):
            memories[id]?.skipped[name] = "403 \(message)"
            memories[id]?.forbidden.insert(name)
            if let memory = memories[id], memory.forbidden.count >= 2, !memory.answeredSinceRefresh {
                let hold = permissionHold(message)
                await holds.place(hold, for: pollingKey(id))
                return .stopped(.held(hold))
            }
            return .done
        case .failed(401, let message):
            return .stopped(.failed("\(what) answered 401 \(message)"))
        // A host that does not answer would cost a timeout for every later request, so the installation's
        // poll ends here and the next one starts with this repository.
        case .failed(nil, let message):
            return .stopped(.failed("\(what) got no answer: \(message)"))
        case .failed:
            noteUnread(id, name, "\(what): \(stop.message)")
            return nil
        case .skipped:
            return nil
        }
    }

    private func dropRepository(_ id: Int, _ name: String) {
        let runs = Set(memories[id]?.repositoryMemories[name]?.runs.keys.map { $0 } ?? [])
        memories[id]?.repositoryMemories[name] = nil
        memories[id]?.visibility[name] = nil
        let kept = memories[id]?.pages.filter { _, page in
            switch page.owner {
            case .repository(let owner), .visibility(let owner):
                return owner != name
            case .run(let run):
                return !runs.contains(run)
            case .refresh:
                return true
            }
        }
        memories[id]?.pages = kept ?? [:]
    }

    private func dropRun(_ id: Int, _ name: String, _ run: Int) {
        memories[id]?.repositoryMemories[name]?.runs[run] = nil
        let kept = memories[id]?.pages.filter { $0.value.owner != .run(run) }
        memories[id]?.pages = kept ?? [:]
    }

    private func boundRememberedRuns() {
        var remembered: [(confirmedAt: ContinuousClock.Instant, id: Int, name: String, run: Int)] = []
        for (id, memory) in memories {
            for (name, repository) in memory.repositoryMemories {
                remembered += repository.runs.values.map { ($0.confirmedAt, id, name, $0.run.id) }
            }
        }
        guard remembered.count > Self.maxRememberedRuns else {
            return
        }
        for run in remembered.sorted(by: { $0.confirmedAt < $1.confirmedAt }).prefix(remembered.count - Self.maxRememberedRuns) {
            dropRun(run.id, run.name, run.run)
        }
    }

    private func queuedJobs(in repository: RepositoryMemory?) -> [(job: QueuedJob, observedAt: ContinuousClock.Instant)] {
        guard let repository else {
            return []
        }
        return repository.runs.values.flatMap { run -> [(job: QueuedJob, observedAt: ContinuousClock.Instant)] in
            guard let jobsConfirmedAt = run.jobsConfirmedAt else {
                return []
            }
            // A runner taking a job of a queued run changes the run, so listing it unchanged confirms its jobs too.
            let unchanged = run.status == "queued" && run.jobsReadFor == RunVersion(run.run)
            let observedAt = unchanged ? max(jobsConfirmedAt, run.confirmedAt) : jobsConfirmedAt
            return run.jobs
                .filter { job in rechecked[job.id].map { (run.jobsAnswer ?? 0) > $0.answer } ?? true }
                .compactMap { QueuedJob.demand(from: $0, repository: repository.fullName) }
                .map { ($0, observedAt) }
        }
    }

    // A mark stays while a jobs list read before the recheck could still put the job back: its run is
    // remembered from such a read, or the cursor holds a read of it that started before.
    private func pruneRechecked() {
        rechecked = rechecked.filter { _, mark in
            memories.values.contains { memory in
                if let resume = memory.cursor?.resume, resume.runs.contains(mark.run) {
                    return true
                }
                return memory.repositoryMemories.values.contains { repository in
                    repository.runs[mark.run].map { ($0.jobsAnswer ?? 0) <= mark.answer } ?? false
                }
            }
        }
    }

    private func rememberedJobs() -> [DemandJob] {
        let context = demandContext(installations: Array(memories.keys))
        var jobs: [Int: DemandJob] = [:]
        for memory in memories.values {
            for repository in memory.repositoryMemories.values {
                for (job, observedAt) in queuedJobs(in: repository) {
                    if let known = jobs[job.id], known.observedAt >= observedAt {
                        continue
                    }
                    jobs[job.id] = DemandJob(
                        job: job,
                        match: JobRouting.match(job, context: context),
                        servingRoutes: JobRouting.servingRoutes(job, context: context),
                        observedAt: observedAt
                    )
                }
            }
        }
        return jobs.values.sorted { ($0.job.createdAt, $0.job.id) < ($1.job.createdAt, $1.job.id) }
    }

    private func demandContext(installations: [Int]) -> DemandContext {
        var repositories: [String: RepositoryInfo] = [:]
        var groups: [String: OrganizationGroups] = [:]
        var visibilityFailures: [String: String] = [:]
        for id in installations {
            guard let memory = memories[id] else {
                continue
            }
            repositories.merge(memory.repositories ?? [:]) { first, _ in first }
            visibilityFailures.merge(memory.visibilityFailures) { first, _ in first }
            for (organization, found) in memory.groups {
                var visible: [Int: Set<Int>] = [:]
                for (name, answer) in memory.visibility where JobRouting.owner(of: name) == organization {
                    if let repository = memory.repositories?[name] {
                        visible[repository.id] = answer.groups
                    }
                }
                groups[organization] = OrganizationGroups(
                    groups: found.groups,
                    selectedRepositories: found.selectedRepositories,
                    unreadable: found.unreadable,
                    visibleGroups: visible
                )
            }
        }
        return DemandContext(routes: currentRoutes, listedRepositories: listedRepositories, repositories: repositories, groups: groups, visibilityFailures: visibilityFailures)
    }

    // Each image or local VM is read once, however many routes, entries or targets share it.
    static func refreshed(
        _ routes: [DemandRoute], guest: (Config.VM) -> GuestOS?, notPulled: (Config.VM) -> Bool,
        version: (Config.VM, GuestOS?) -> RouteVersion = { _, _ in .known(nil) }
    ) -> [DemandRoute] {
        var guests: [String: GuestOS?] = [:]
        var missing: [String: Bool] = [:]
        var versions: [String: RouteVersion] = [:]
        let key = { (vm: Config.VM) in "\(vm.source.type.rawValue) \(vm.source.resolvedSource)" }
        return routes.map { route in
            route.refreshed(
                guest: { vm in
                    if let stated = vm.guestOverride {
                        return stated
                    }
                    if let known = guests[key(vm)] {
                        return known
                    }
                    let read = guest(vm)
                    guests[key(vm)] = read
                    return read
                },
                notPulled: { vm in
                    if let known = missing[key(vm)] {
                        return known
                    }
                    let read = notPulled(vm)
                    missing[key(vm)] = read
                    return read
                },
                version: { vm, guest in
                    let at = "\(key(vm)) \(guest?.rawValue ?? "-")"
                    if let known = versions[at] {
                        return known
                    }
                    let read = version(vm, guest)
                    versions[at] = read
                    return read
                }
            )
        }
    }

    private func readPages<Page: Decodable>(
        _ type: Page.Type,
        id: Int,
        path: String,
        from start: URL? = nil,
        owner: PageOwner,
        token: String,
        maxPages: Int? = nil,
        etagLifetime: Duration? = nil,
        cap: Int? = nil,
        progress: inout PollProgress
    ) async -> PageRead<Page> {
        var read = PageRead<Page>()
        guard let first = try? host.endpoint(path) else {
            read.stop = .failed(status: nil, message: "\(path) is not a valid URL")
            return read
        }
        read.first = first
        var url = start ?? first
        var visited = Set<String>()
        while true {
            if let cap, progress.requests.sent >= cap {
                read.cutAt = url
                read.capped = true
                return read
            }
            let key = url.absoluteString
            visited.insert(key)
            let now = clock.instant()
            if let notBefore = memories[id]?.notBefore[key], notBefore > now {
                read.stop = .skipped
                return read
            }
            let remembered = memories[id]?.pages[key]
            let usable = remembered.flatMap { page in etagLifetime.map { now - page.deliveredAt < $0 } ?? true } ?? false
            let request = GitHubRequest(method: "GET", url: url, token: token, ifNoneMatch: usable ? remembered?.etag : nil)
            let exchange = await send(request, key: pollingKey(id))
            progress.count(exchange)
            if let response = exchange.response {
                memories[id]?.notBefore[key] = response.pollInterval.map { now + .seconds($0) }
            }
            let next: URL?
            let leftHost: Bool
            switch exchange.responseClass {
            case .success:
                guard let response = exchange.response, let page = try? Self.decoder().decode(Page.self, from: response.body) else {
                    memories[id]?.pages[key] = nil
                    read.stop = .failed(status: exchange.response?.status, message: "\(url.path) answered a body sand could not read")
                    return read
                }
                let link = response.header("link")
                next = GitHubTransport.nextPage(link: link, host: host)
                leftHost = next == nil && Self.hasNextLink(link)
                memories[id]?.pages[key] = response.header("etag").map {
                    PageMemory(etag: $0, body: response.body, next: next, leftHost: leftHost, owner: owner, deliveredAt: now, confirmedAt: now)
                }
                read.pages.append(page)
            case .notModified:
                guard usable, let remembered, let response = exchange.response, let page = try? Self.decoder().decode(Page.self, from: remembered.body) else {
                    memories[id]?.pages[key] = nil
                    read.stop = .failed(status: 304, message: "\(url.path) answered 304 without a remembered body")
                    return read
                }
                let link = response.header("link")
                if link != nil {
                    next = GitHubTransport.nextPage(link: link, host: host)
                    leftHost = next == nil && Self.hasNextLink(link)
                } else {
                    next = remembered.next
                    leftHost = remembered.leftHost
                }
                memories[id]?.pages[key]?.next = next
                memories[id]?.pages[key]?.leftHost = leftHost
                memories[id]?.pages[key]?.confirmedAt = now
                read.pages.append(page)
            default:
                memories[id]?.pages[key] = nil
                read.stop = PageStop(exchange)
                return read
            }
            if owner != .refresh {
                memories[id]?.answeredSinceRefresh = true
            }
            read.firstAnswer = read.firstAnswer ?? exchange.answer
            // Listings with status return at most 1,000 runs, so one that reaches page 10 may be missing some.
            if let maxPages, read.pages.count >= maxPages {
                read.capped = true
                return read
            }
            guard let next else {
                read.complete = !leftHost
                read.capped = leftHost
                return read
            }
            guard !visited.contains(next.absoluteString) else {
                return read
            }
            url = next
        }
    }

    private func send(_ request: GitHubRequest, key: HoldKey, urgent: Bool = false) async -> Exchange {
        await enterGate(urgent: urgent)
        if let hold = await holds.hold(for: key) {
            leaveGate()
            return .notSent(hold)
        }
        let result: Result<GitHubResponse, Error>
        do {
            result = .success(try await transport.send(request))
        } catch {
            result = .failure(error)
        }
        answers += 1
        let answer = answers
        // The hold and the dropped token are in place before the next request checks them.
        defer { leaveGate() }
        switch result {
        case .failure(let error):
            return .noResponse(error.localizedDescription)
        case .success(let response):
            let earlier = await holds.earlierRateLimitHolds(for: key)
            let responseClass = GitHubResponseClassifier.classify(response, clock: clock, earlierRateLimitHolds: earlier)
            await holds.record(response, as: responseClass, for: key)
            if response.status == 401, key.counter != .app {
                await credentials.dropToken(request.token)
            }
            return .answered(response, responseClass, answer: answer)
        }
    }

    // GitHub asks for serial requests, and the actor is reentrant, so every request waits here for the one before.
    private func enterGate(urgent: Bool) async {
        guard gateBusy else {
            gateBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            if urgent {
                urgentWaiters.append(continuation)
            } else {
                waiters.append(continuation)
            }
        }
    }

    private func leaveGate() {
        if !urgentWaiters.isEmpty {
            urgentWaiters.removeFirst().resume()
        } else if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            gateBusy = false
        }
    }

    private var appKey: HoldKey {
        HoldKey(apiURL: host.apiURL, app: app, installation: nil, counter: .app)
    }

    private func pollingKey(_ id: Int) -> HoldKey {
        HoldKey(apiURL: host.apiURL, app: app, installation: id, counter: .polling)
    }

    private func permissionHold(_ message: String) -> Hold {
        Hold(
            until: clock.instant() + GitHubResponseClassifier.permissionRetry,
            untilDate: clock.date().addingTimeInterval(GitHubResponseClassifier.permissionRetry.seconds),
            reason: .missingPermission(message)
        )
    }

    private static func hasNextLink(_ link: String?) -> Bool {
        link?.lowercased().replacingOccurrences(of: " ", with: "").contains("rel=\"next\"") == true
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

private enum Target: Hashable, CustomStringConvertible {
    case organization(String)
    case repository(owner: String, name: String)

    var owner: String {
        switch self {
        case .organization(let organization):
            return organization
        case .repository(let owner, _):
            return owner
        }
    }

    var repository: String? {
        if case .repository(_, let name) = self {
            return name
        }
        return nil
    }

    var organization: String? {
        if case .organization(let organization) = self {
            return organization
        }
        return nil
    }

    var fullName: String? {
        repository.map { "\(owner)/\($0)" }
    }

    var scope: RunnerScope {
        fullName.map { .repository($0) } ?? .organization(owner)
    }

    var description: String {
        switch self {
        case .organization(let organization):
            return "organization \(organization)"
        case .repository(let owner, let name):
            return "repository \(owner)/\(name)"
        }
    }
}

private struct DemandFailure: Error {
    let state: InstallationStatus.State
    var dropsInstallation = false
    var noAnswer = false

    init(_ state: InstallationStatus.State, dropsInstallation: Bool = false) {
        self.state = state
        self.dropsInstallation = dropsInstallation
    }

    init(_ error: Error) {
        if let failure = error as? DemandFailure {
            self = failure
        } else {
            self.init(.failed(error.localizedDescription))
        }
    }
}

private enum Exchange {
    case notSent(Hold)
    // `answer` counts the client's answers in the order they arrived, since requests pass the gate one at a time.
    case answered(GitHubResponse, GitHubResponseClass, answer: Int)
    case noResponse(String)

    var response: GitHubResponse? {
        if case .answered(let response, _, _) = self {
            return response
        }
        return nil
    }

    var answer: Int? {
        if case .answered(_, _, let answer) = self {
            return answer
        }
        return nil
    }

    var body: Data? {
        response?.body
    }

    var responseClass: GitHubResponseClass {
        switch self {
        case .notSent(let hold):
            return .hold(hold)
        case .answered(_, let responseClass, _):
            return responseClass
        case .noResponse(let message):
            return .other(status: nil, message: message)
        }
    }

    var message: String {
        response?.message ?? ""
    }

    func failureState(doing what: String) -> InstallationStatus.State {
        switch responseClass {
        case .hold(let hold):
            return .held(hold)
        case .missingPermission(let message):
            return .failed("\(what) was refused (403 \(message))")
        case .redirected(let status):
            return .failed("\(what) answered \(status)")
        case .other(let status?, let message):
            return .failed("\(what) answered \(status) \(message)")
        case .other(nil, let message):
            return .failed("\(what) got no answer: \(message)")
        case .success, .notModified, .notFound:
            return .failed("\(what) answered \(response?.status ?? 0)")
        }
    }
}

private enum PageOwner: Hashable {
    case refresh
    case repository(String)
    case run(Int)
    case visibility(String)
}

private struct PageMemory {
    let etag: String
    let body: Data
    var next: URL?
    var leftHost: Bool
    let owner: PageOwner
    let deliveredAt: ContinuousClock.Instant
    var confirmedAt: ContinuousClock.Instant
}

private enum PageStop {
    case held(Hold)
    case redirected(Int)
    case missingPermission(String)
    case notFound(String)
    case failed(status: Int?, message: String)
    case skipped

    init(_ exchange: Exchange) {
        switch exchange.responseClass {
        case .hold(let hold):
            self = .held(hold)
        case .redirected(let status):
            self = .redirected(status)
        case .missingPermission(let message):
            self = .missingPermission(message)
        case .notFound:
            self = .notFound(exchange.message)
        case .other(let status, let message):
            self = .failed(status: status, message: message)
        case .success, .notModified:
            self = .failed(status: exchange.response?.status, message: "unexpected answer")
        }
    }

    var message: String {
        switch self {
        case .held(let hold):
            return "held until \(hold.untilDate)"
        case .redirected(let status):
            return "answered \(status)"
        case .missingPermission(let message):
            return "403 \(message)"
        case .notFound(let message):
            return "404 \(message)"
        case .failed(let status?, let message):
            return "\(status) \(message)"
        case .failed(nil, let message):
            return "no answer: \(message)"
        case .skipped:
            return "asked again too soon after an x-poll-interval answer"
        }
    }
}

private struct PageRead<Page> {
    var first: URL?
    var firstAnswer: Int?
    var pages: [Page] = []
    var complete = false
    var capped = false
    var cutAt: URL?
    var stop: PageStop?
}

private struct PollProgress {
    var requests = RequestCount()
    var busy = Set<String>()
    var cappedListings: [String] = []

    mutating func count(_ exchange: Exchange) {
        switch exchange {
        case .notSent:
            return
        case .answered(let response, _, _):
            requests.sent += 1
            switch response.status {
            case 200...299:
                requests.ok += 1
            case 304:
                requests.notModified += 1
            default:
                requests.other += 1
            }
        case .noResponse:
            requests.sent += 1
            requests.other += 1
        }
    }
}

private enum RefreshOutcome {
    case refreshed
    case held(Hold)
    case failed(String)
}

private enum RepositoryOutcome {
    case done
    case cut(Resume)
    case listingCut
    case stopped(InstallationStatus.State)
}

// Where the cap stopped a repository: the runs whose jobs are still to read, the page of the first one,
// and the jobs its earlier pages gave, with the answer that brought the first of those pages.
private struct Resume {
    let runs: [Int]
    let page: URL?
    let gathered: [GitHubJob]
    let gatheredFrom: Int?
}

private struct RecheckMark {
    let run: Int
    let answer: Int
}

private struct Cursor {
    let repository: String
    let resume: Resume?
}

private struct RunVersion: Equatable {
    let updatedAt: Date
    let runAttempt: Int?

    init(_ run: GitHubRun) {
        updatedAt = run.updatedAt
        runAttempt = run.runAttempt
    }
}

private struct RunMemory {
    var run: GitHubRun
    var status: String
    var jobs: [GitHubJob] = []
    var jobsConfirmedAt: ContinuousClock.Instant?
    var jobsReadFor: RunVersion?
    var jobsAnswer: Int?
    var confirmedAt: ContinuousClock.Instant

    init(run: GitHubRun, status: String, confirmedAt: ContinuousClock.Instant) {
        self.run = run
        self.status = status
        self.confirmedAt = confirmedAt
    }
}

private struct RepositoryMemory {
    let fullName: String
    var runs: [Int: RunMemory] = [:]
}

private struct VisibilityAnswer {
    let groups: Set<Int>
    let at: ContinuousClock.Instant
}

private struct InstallationMemory {
    var organizations: [String] = []
    var repositoryTargets: [String] = []
    var repositories: [String: RepositoryInfo]?
    var groups: [String: OrganizationGroups] = [:]
    var watchList: [String] = []
    var lastRefresh: ContinuousClock.Instant?
    var refreshDue = false
    var skipped: [String: String] = [:]
    var unread: [String: String] = [:]
    var missingTargets: [String: String] = [:]
    var forbidden = Set<String>()
    var answeredSinceRefresh = false
    var cursor: Cursor?
    var repositoryMemories: [String: RepositoryMemory] = [:]
    var visibility: [String: VisibilityAnswer] = [:]
    var visibilityFailures: [String: String] = [:]
    var pages: [String: PageMemory] = [:]
    var notBefore: [String: ContinuousClock.Instant] = [:]
}

private struct InstallationPayload: Decodable {
    let id: Int
    let permissions: [String: String]?
    let suspendedAt: String?
}

private struct AccessTokenPayload: Decodable {
    let token: String
    let expiresAt: String?
}

private struct RepositoriesPage: Decodable {
    struct Repository: Decodable {
        struct Owner: Decodable {
            let login: String
        }

        let id: Int
        let name: String
        let fullName: String
        let owner: Owner
        let `private`: Bool
        let archived: Bool?

        var info: RepositoryInfo {
            RepositoryInfo(id: id, name: name, fullName: fullName, owner: owner.login, isPrivate: `private`, archived: archived ?? false)
        }
    }

    let repositories: [Repository]
}

private struct RunnerGroupsPage: Decodable {
    struct Group: Decodable {
        let id: Int
        let name: String
        let visibility: String
        let `default`: Bool
        let inherited: Bool?
        let allowsPublicRepositories: Bool?
        let restrictedToWorkflows: Bool?
        let selectedWorkflows: [String]?

        var info: RunnerGroupInfo {
            RunnerGroupInfo(
                id: id,
                name: name,
                visibility: visibility,
                isDefault: `default`,
                inherited: inherited ?? false,
                allowsPublicRepositories: allowsPublicRepositories ?? false,
                restrictedToWorkflows: restrictedToWorkflows ?? false,
                selectedWorkflows: selectedWorkflows ?? []
            )
        }
    }

    let runnerGroups: [Group]
}

private struct GroupRepositoriesPage: Decodable {
    struct Repository: Decodable {
        let id: Int
    }

    let repositories: [Repository]
}

private struct RunsPage: Decodable {
    let workflowRuns: [GitHubRun]
}

private struct JobsPage: Decodable {
    let jobs: [GitHubJob]
}
