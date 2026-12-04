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
    let state: State
    let watchedRepositories: Int
    let skippedRepositories: [String: String]
    let requests: RequestCount
    let rateLimit: RateLimit?
}

struct InstallationDetails: Sendable, Equatable {
    let permissions: [String: String]
    let suspendedAt: String?
}

// One client per API URL and App ID, so an installation is polled once and a repository is watched once
// however many github entries name it.
actor GitHubDemandClient {
    static let refreshInterval: Duration = .seconds(600)

    nonisolated let server: String
    nonisolated let host: GitHubHost
    nonisolated let appId: Int
    nonisolated let pollInterval: Duration
    nonisolated let routes: [DemandRoute]
    nonisolated let listedRepositories: Set<String>
    nonisolated let organizationTargets: [String]
    nonisolated let repositoryTargets: [String]

    private let auth: GitHubAuthenticating
    private let transport: GitHubTransport
    private let credentials: GitHubCredentialCache
    private let holds: GitHubHolds
    private let clock: DemandClock

    private var memories: [Int: InstallationMemory] = [:]
    private var details: [Int: InstallationDetails] = [:]
    private var movedDrops: [String: Int] = [:]
    private var runningPoll: Task<[InstallationStatus], Never>?
    private var gateBusy = false
    private var urgentWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(
        config: Config,
        entries: [Int],
        session: URLSessionProtocol,
        auth: GitHubAuthenticating,
        guest: (Config.VM) -> GuestOS?,
        credentials: GitHubCredentialCache,
        holds: GitHubHolds,
        clock: DemandClock
    ) throws {
        precondition(!entries.isEmpty, "a demand client needs at least one github entry")
        let servers = entries.map { config.github[$0] }
        host = try GitHubHost(serverUrl: servers[0].serverUrl)
        appId = auth.appId
        server = zip(entries, servers).map { $1.resolvedName ?? "github[\($0)]" }.joined(separator: ", ")
        let fallback = ConfigDuration(Config.defaultPollInterval)?.seconds ?? 30
        let shortest = servers.map { ConfigDuration(config.pollInterval(for: $0))?.seconds ?? fallback }.min() ?? fallback
        pollInterval = .seconds(shortest)
        routes = DemandRoute.routes(config: config, entries: entries, guest: guest)
        listedRepositories = Set(servers.flatMap { $0.repositories.map { $0.lowercased() } })
        organizationTargets = Self.unique(servers.flatMap { $0.organizations.map { $0.lowercased() } })
        repositoryTargets = Self.unique(servers.flatMap { $0.repositories.map { $0.lowercased() } })
        self.auth = auth
        transport = GitHubTransport.demand(host: host, session: session)
        self.credentials = credentials
        self.holds = holds
        self.clock = clock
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

    // A call while a poll runs joins it, so two polls never advance the memory at once.
    func poll() async -> [InstallationStatus] {
        if let running = runningPoll {
            return await running.value
        }
        let task = Task {
            let statuses = await runPoll()
            runningPoll = nil
            return statuses
        }
        runningPoll = task
        return await task.value
    }

    private func runPoll() async -> [InstallationStatus] {
        var statuses: [InstallationStatus] = []
        var installations: [Int: [Target]] = [:]
        for target in targets {
            switch await resolve(target) {
            case .success(let id):
                installations[id, default: []].append(target)
            case .failure(let failure):
                statuses.append(InstallationStatus(
                    id: nil,
                    targets: [target.description],
                    state: failure.state,
                    watchedRepositories: 0,
                    skippedRepositories: [:],
                    requests: RequestCount(),
                    rateLimit: nil
                ))
            }
        }
        for id in installations.keys.sorted() {
            statuses.append(await pollInstallation(id, targets: installations[id] ?? []))
        }
        return statuses
    }

    // MARK: installations

    private var targets: [Target] {
        organizationTargets.map { Target.organization($0) } + repositoryTargets.map { name in
            let owner = JobRouting.owner(of: name)
            return Target.repository(owner: owner, name: String(name.dropFirst(owner.count + 1)))
        }
    }

    private func resolve(_ target: Target) async -> Result<Int, DemandFailure> {
        let scope = GitHubCredentialCache.Scope(apiURL: host.apiURL, appId: appId, organization: target.owner, repository: target.repository)
        do {
            let id = try await credentials.installationID(for: scope) { [self] in
                try await lookUp(target)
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
            throw DemandFailure(exchange.failureState(doing: "the installation lookup for \(target)"))
        }
    }

    private func mint(_ id: Int) async throws -> GitHubCredentialCache.AccessToken {
        let exchange = try await sendWithJWT(method: "POST", path: "/app/installations/\(id)/access_tokens")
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

    private func sendWithJWT(method: String, path: String) async throws -> Exchange {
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
        return await send(GitHubRequest(method: method, url: url, token: jwt), key: appKey)
    }

    private func pollInstallation(_ id: Int, targets: [Target]) async -> InstallationStatus {
        let installation = GitHubCredentialCache.Installation(apiURL: host.apiURL, appId: appId, id: id)
        var progress = PollProgress()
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
        return await status(id, targets: targets, state: state, progress: progress)
    }

    private func status(_ id: Int, targets: [Target], state: InstallationStatus.State, progress: PollProgress) async -> InstallationStatus {
        let memory = memories[id]
        return InstallationStatus(
            id: id,
            targets: targets.map(\.description),
            state: state,
            watchedRepositories: memory?.watchList.count ?? 0,
            skippedRepositories: (memory?.missingTargets ?? [:]).merging(memory?.skipped ?? [:]) { first, _ in first },
            requests: progress.requests,
            rateLimit: await holds.rateLimit(for: pollingKey(id))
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
        let repositoriesRead = await readPages(RepositoriesPage.self, id: id, path: "/installation/repositories?per_page=100", token: token, progress: &progress)
        if let outcome = await refreshFailure(repositoriesRead, id: id) {
            return outcome
        }
        let repositories = repositoriesRead.pages.flatMap(\.repositories).map(\.info)
        let organizations = memories[id]?.organizations ?? []
        var groups: [String: OrganizationGroups] = [:]
        for organization in organizations where routes.contains(where: { $0.organizations.contains(organization) }) {
            let groupsRead = await readPages(RunnerGroupsPage.self, id: id, path: "/orgs/\(organization)/actions/runner-groups?per_page=100", token: token, progress: &progress)
            if let outcome = await refreshFailure(groupsRead, id: id) {
                return outcome
            }
            let found = groupsRead.pages.flatMap(\.runnerGroups).map(\.info)
            var selected: [Int: Set<Int>] = [:]
            var unreadable: [Int: String] = [:]
            for group in RunnerGroupAccess.groupsToRead(routes: routes, organization: organization, groups: found) {
                let path = "/orgs/\(organization)/actions/runner-groups/\(group.id)/repositories?per_page=100"
                let read = await readPages(GroupRepositoriesPage.self, id: id, path: path, token: token, progress: &progress)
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
        let ownedBy = Set(memory.organizations)
        let listed = Set(memory.repositoryTargets)
        memory.watchList = repositories
            .filter { !$0.archived && (ownedBy.contains($0.owner.lowercased()) || listed.contains($0.fullName.lowercased())) }
            .map { $0.fullName.lowercased() }
            .sorted()
        memories[id] = memory
        return .refreshed
    }

    private func refreshFailure<Page>(_ read: PageRead<Page>, id: Int) async -> RefreshOutcome? {
        switch read.stop {
        case nil:
            return read.complete ? nil : .failed("a list read during the refresh of installation \(id) did not reach its last page")
        case .held(let hold):
            return .held(hold)
        case .missingPermission(let message):
            let hold = permissionHold(message)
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
            return .failed("the refresh of installation \(id) failed: \(stop.message)")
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
                    await credentials.dropInstallation(GitHubCredentialCache.Installation(apiURL: host.apiURL, appId: appId, id: id))
                }
            }
        }
        memories[id]?.missingTargets = missing
    }


    private func readPages<Page: Decodable>(
        _ type: Page.Type,
        id: Int,
        path: String,
        token: String,
        progress: inout PollProgress
    ) async -> PageRead<Page> {
        var read = PageRead<Page>()
        guard var url = try? host.endpoint(path) else {
            read.stop = .failed(status: nil, message: "\(path) is not a valid URL")
            return read
        }
        var visited = Set<String>()
        while true {
            let key = url.absoluteString
            visited.insert(key)
            let now = clock.instant()
            if let notBefore = memories[id]?.notBefore[key], notBefore > now {
                read.stop = .skipped
                return read
            }
            let remembered = memories[id]?.pages[key]
            let request = GitHubRequest(method: "GET", url: url, token: token, ifNoneMatch: remembered?.etag)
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
                    PageMemory(etag: $0, body: response.body, next: next, leftHost: leftHost, deliveredAt: now, confirmedAt: now)
                }
                read.pages.append(page)
            case .notModified:
                guard let remembered, let response = exchange.response, let page = try? Self.decoder().decode(Page.self, from: remembered.body) else {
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
            guard let next else {
                read.complete = !leftHost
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
        leaveGate()
        switch result {
        case .failure(let error):
            return .noResponse(Self.describe(error))
        case .success(let response):
            let earlier = await holds.earlierRateLimitHolds(for: key)
            let responseClass = GitHubResponseClassifier.classify(response, clock: clock, earlierRateLimitHolds: earlier)
            await holds.record(response, as: responseClass, for: key)
            if response.status == 401, key.counter != .app {
                await credentials.dropToken(request.token)
            }
            return .answered(response, responseClass)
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
        HoldKey(apiURL: host.apiURL, appId: appId, installation: nil, counter: .app)
    }

    private func pollingKey(_ id: Int) -> HoldKey {
        HoldKey(apiURL: host.apiURL, appId: appId, installation: id, counter: .polling)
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

    private static func describe(_ error: Error) -> String {
        if let error = error as? URLError {
            return error.localizedDescription
        }
        if case GitHubServiceError.invalidResponse = error {
            return "the server did not answer with an HTTP response"
        }
        return String(describing: error)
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

    init(_ state: InstallationStatus.State, dropsInstallation: Bool = false) {
        self.state = state
        self.dropsInstallation = dropsInstallation
    }

    init(_ error: Error) {
        if let failure = error as? DemandFailure {
            self = failure
        } else {
            self.init(.failed(String(describing: error)))
        }
    }
}

private enum Exchange {
    case notSent(Hold)
    case answered(GitHubResponse, GitHubResponseClass)
    case noResponse(String)

    var response: GitHubResponse? {
        if case .answered(let response, _) = self {
            return response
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
        case .answered(_, let responseClass):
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

private struct PageMemory {
    let etag: String
    let body: Data
    var next: URL?
    var leftHost: Bool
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
    var pages: [Page] = []
    var complete = false
    var stop: PageStop?
}

private struct PollProgress {
    var requests = RequestCount()

    mutating func count(_ exchange: Exchange) {
        switch exchange {
        case .notSent:
            return
        case .answered(let response, _):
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

private struct InstallationMemory {
    var organizations: [String] = []
    var repositoryTargets: [String] = []
    var repositories: [String: RepositoryInfo]?
    var groups: [String: OrganizationGroups] = [:]
    var watchList: [String] = []
    var lastRefresh: ContinuousClock.Instant?
    var refreshDue = false
    var skipped: [String: String] = [:]
    var missingTargets: [String: String] = [:]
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
