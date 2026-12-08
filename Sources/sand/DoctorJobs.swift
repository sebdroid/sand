import Foundation

// `sand doctor --jobs`: reads each server's queue once, the way the scheduler will, and says what it found.
// It sends only GET requests, plus the installation token mint that every sand run already makes.
enum DoctorJobs {
    static let maxPolls = 5
    static let longestLap: Duration = .seconds(300)
    static let skippedLine = "- github jobs: skipped because of the config errors above"

    private struct Permission {
        let name: String
        let level: String
    }

    static func afterConfigCheck(
        config: Config?,
        issues configIssues: [ConfigValidationIssue],
        session: URLSessionProtocol,
        auth: (Config.GitHubServer) throws -> GitHubAuthenticating,
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        notPulled: @escaping @Sendable (Config.VM) -> Bool = { _ in false },
        version: @escaping RouteVersionReader = { _, _ in .known(nil) },
        clock: DemandClock,
        stateDirectory: URL? = nil,
        memory: (host: HostFacts, detector: GuestOSDetector)? = nil
    ) async -> (lines: [String], issues: [ConfigValidationIssue]) {
        guard let config, !configIssues.contains(where: { $0.severity == .error }) else {
            return ([skippedLine], [])
        }
        return await run(
            config: config, session: session, auth: auth, guest: guest, notPulled: notPulled, version: version, clock: clock, stateDirectory: stateDirectory, memory: memory
        )
    }

    static func run(
        config: Config,
        session: URLSessionProtocol,
        auth: (Config.GitHubServer) throws -> GitHubAuthenticating,
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        notPulled: @escaping @Sendable (Config.VM) -> Bool = { _ in false },
        version: @escaping RouteVersionReader = { _, _ in .known(nil) },
        clock: DemandClock,
        stateDirectory: URL? = nil,
        isRunning: (Int32) -> Bool = DoctorJobs.isRunning,
        memory: (host: HostFacts, detector: GuestOSDetector)? = nil
    ) async -> (lines: [String], issues: [ConfigValidationIssue]) {
        let saved = stateDirectory.map { SavedState.read(directory: $0, isRunning: isRunning) }
        var held: SavedMemory?
        if let memory, let limit = config.memoryLimit(on: memory.host), case let .found(state, writerRunning: true) = saved {
            held = SavedMemory(config: config, state: state, limit: limit, detector: memory.detector, guest: guest)
        }
        let parks = stateDirectory.map { DoctorParks(stateDirectory: $0, isRunning: isRunning, now: clock.date()) }
        var report = Report()
        await checkJobs(
            config: config, session: session, auth: auth, guest: guest, notPulled: notPulled, version: version, clock: clock, saved: saved, memory: held, parks: parks,
            report: &report
        )
        if let saved, let stateDirectory {
            describe(saved, path: OnDemandStateStore.fileURL(directory: stateDirectory).path, now: clock.date(), memory: held, report: &report)
        }
        return (report.lines, report.issues)
    }

    private static func checkJobs(
        config: Config,
        session: URLSessionProtocol,
        auth: (Config.GitHubServer) throws -> GitHubAuthenticating,
        guest: @escaping @Sendable (Config.VM) -> GuestOS?,
        notPulled: @escaping @Sendable (Config.VM) -> Bool,
        version: @escaping RouteVersionReader,
        clock: DemandClock,
        saved: SavedState?,
        memory: SavedMemory?,
        parks: DoctorParks?,
        report: inout Report
    ) async {
        let keys: [DemandClientKey]
        do {
            keys = try GitHubDemandClient.clientKeys(config: config)
        } catch {
            report.error("github jobs: serverUrl \(error)")
            return
        }
        guard !keys.isEmpty else {
            report.line("- github jobs: the config has no github entries, so there is nothing to read")
            return
        }
        let routes = config.routes(guest: guest)
        var pacing: Pacing?
        if case let .found(state, writerRunning: true) = saved {
            pacing = Pacing(state: state, routes: routes, memory: memory)
        }
        let parked: (DemandJob) -> String = { job in
            guard let parks, case let .matched(index, _) = job.match, routes.indices.contains(index) else {
                return ""
            }
            return parks.note(for: routes[index])
        }
        report.line("- github jobs:")
        for key in keys {
            let entry = key.githubEntries[0]
            let name = config.github[entry].resolvedName ?? "github[\(entry)]"
            let client: GitHubDemandClient
            do {
                client = try GitHubDemandClient(
                    config: config,
                    entries: key.githubEntries,
                    session: session,
                    auth: try auth(GitHubDemandClient.credential(for: key, config: config)),
                    guest: guest,
                    notPulled: notPulled,
                    version: version,
                    credentials: GitHubCredentialCache(now: clock.date),
                    holds: GitHubHolds(clock: clock),
                    clock: clock
                )
            } catch {
                report.line("  github \(name): the App's private key could not be read")
                report.error("github \(name): the private key of App \(key.app?.description ?? "?") could not be read: \(error.localizedDescription)")
                continue
            }
            await check(client, clock: clock, pacing: pacing, parked: parked, report: &report)
        }
    }

    static func appAuth(_ server: Config.GitHubServer, keys: GitHubAppKeys) throws -> GitHubAuthenticating {
        try keys.auth(app: server.app ?? .appId(0), source: server.privateKeySource)
    }

    private static func check(_ client: GitHubDemandClient, clock: DemandClock, pacing: Pacing?, parked: (DemandJob) -> String, report: inout Report) async {
        report.line("  github \(client.server) (\(client.host.apiURL)), App \(client.app)")
        var snapshot = await client.poll(pollsLeft: 1)
        var reached: [Int: Int] = [:]
        var requests: [Int: RequestCount] = [:]
        var capped: [Int: [String]] = [:]
        var unread: [Int: [String: String]] = [:]
        var polls = 1
        func add(_ snapshot: DemandSnapshot) {
            for status in snapshot.installations {
                guard let id = status.id else {
                    continue
                }
                reached[id, default: 0] += status.watchedRepositories - status.notReached
                requests[id, default: RequestCount()].add(status.requests)
                let known = capped[id] ?? []
                capped[id] = known + status.cappedListings.filter { !known.contains($0) }
                unread[id, default: [:]].merge(status.unreadRepositories) { first, _ in first }
            }
        }
        add(snapshot)
        while polls < maxPolls, snapshot.installations.contains(where: { status in
            guard let id = status.id, status.state == .ok else {
                return false
            }
            return (reached[id] ?? 0) < status.watchedRepositories
        }) {
            snapshot = await client.poll(pollsLeft: 1)
            polls += 1
            add(snapshot)
        }

        let label = "github \(client.server)"
        for status in snapshot.installations {
            let targets = status.targets.joined(separator: ", ")
            guard let id = status.id else {
                let text = describe(status.state)
                report.line("    \(targets): \(text)")
                report.error("\(label): \(targets): \(text)")
                continue
            }
            let state = status.state == .ok ? "reachable" : describe(status.state)
            report.line("    \(targets): installation \(id), \(state)")
            if status.state != .ok {
                report.error("\(label): installation \(id) (\(targets)): \(state)")
            }
            let details = await client.installationDetails(id)
            checkPermissions(details, needed: neededPermissions(client, targets: status.targets), label: "\(label): installation \(id)", report: &report)
            if let suspendedAt = details?.suspendedAt {
                report.line("      suspended since \(suspendedAt)")
                report.error("\(label): installation \(id) has been suspended since \(suspendedAt)")
            }
            let lists = await client.installationLists(id)
            let skipped = status.skippedRepositories.sorted { $0.key < $1.key }
            if let lists {
                var watched = "      repositories watched: \(status.watchedRepositories)"
                if lists.archivedLeftOut > 0 {
                    watched += " (\(lists.archivedLeftOut) archived left out)"
                }
                if !skipped.isEmpty {
                    watched += "; skipped: " + skipped.map { "\($0.key) (\($0.value))" }.joined(separator: ", ")
                }
                report.line(watched)
            }
            for (repository, reason) in skipped {
                report.error("\(label): \(repository): \(reason)")
            }
            for (repository, reason) in (unread[id] ?? [:]).sorted(by: { $0.key < $1.key }) {
                report.line("      not read: \(repository) (\(reason))")
                report.error("\(label): \(repository) could not be read: \(reason)")
            }
            checkGroups(client, lists: lists, label: label, report: &report)
            report.line("      requests: \(describe(requests[id] ?? status.requests)); \(describe(status.rateLimit))")
            let notReached = max(0, status.watchedRepositories - (reached[id] ?? 0))
            if status.state == .ok, notReached > 0 {
                report.line("      not reached in \(count(polls, "poll", "polls")): \(count(notReached, "repository", "repositories"))")
            }
            for listing in capped[id] ?? [] {
                report.line("      capped listing, so some queued runs may be missed: \(listing)")
            }
            if lists != nil, details?.suspendedAt == nil, !status.state.isHeld {
                checkLap(status, client: client, label: "\(label): installation \(id)", report: &report)
            }
        }

        if snapshot.jobs.isEmpty {
            report.line("    queued jobs: none")
        } else {
            report.line("    queued jobs:")
            for job in snapshot.jobs {
                let now = clock.date()
                report.line("      " + describe(job, client: client, now: now) + (pacing?.notes(for: job, apiURL: client.host.apiURL, now: now) ?? "") + parked(job))
            }
        }
    }

    private static func neededPermissions(_ client: GitHubDemandClient, targets: [String]) -> [Permission] {
        let organizations = Set(targets.compactMap { $0.hasPrefix("organization ") ? String($0.dropFirst("organization ".count)) : nil })
        let repositories = Set(targets.compactMap { $0.hasPrefix("repository ") ? String($0.dropFirst("repository ".count)) : nil })
        var needed = [Permission(name: "actions", level: "read")]
        if client.routes.contains(where: { !$0.organizations.isDisjoint(with: organizations) }) {
            needed.append(Permission(name: "organization_self_hosted_runners", level: "write"))
        }
        if client.routes.contains(where: { !$0.repositories.isDisjoint(with: repositories) }) {
            needed.append(Permission(name: "administration", level: "write"))
        }
        return needed
    }

    private static func checkPermissions(_ details: InstallationDetails?, needed: [Permission], label: String, report: inout Report) {
        guard let details else {
            report.line("      permissions: unknown, the installation lookup was not read")
            return
        }
        let levels = ["read": 1, "write": 2, "admin": 3]
        var parts: [String] = []
        for permission in needed {
            let granted = details.permissions[permission.name]
            parts.append("\(permission.name) \(granted ?? "none") (needs \(permission.level))")
            if (granted.flatMap { levels[$0] } ?? 0) < (levels[permission.level] ?? 0) {
                report.error("\(label) needs the \(permission.name) permission at \(permission.level), and the App has \(granted ?? "none").")
            }
        }
        report.line("      permissions: " + parts.joined(separator: ", "))
    }

    private static func checkGroups(_ client: GitHubDemandClient, lists: InstallationLists?, label: String, report: inout Report) {
        for (organization, found) in (lists?.groups ?? [:]).sorted(by: { $0.key < $1.key }) {
            var names: [String?] = []
            for route in client.routes where route.organizations.contains(organization) && !names.contains(route.runnerGroup) {
                names.append(route.runnerGroup)
            }
            let parts = names.map { name -> String in
                guard let group = RunnerGroupAccess.group(named: name, in: found.groups) else {
                    let missing = name ?? "default"
                    report.error("\(label): there is no runner group \(missing) in \(organization), so jobs there never match the routes that use it; \(GitHubRunnerGroupError.listing(found.groups.map(\.name)))")
                    return "\(missing) (not found)"
                }
                var detail: String
                if group.inherited {
                    detail = "inherited, asked per repository"
                } else if group.visibility == "selected", let selected = found.selectedRepositories[group.id] {
                    detail = "selected, \(count(selected.count, "repository", "repositories"))"
                } else if group.visibility == "selected", let reason = found.unreadable[group.id] {
                    detail = "selected, repositories unreadable: \(reason)"
                } else {
                    detail = group.visibility
                }
                if group.restrictedToWorkflows {
                    detail += ", restricted to selected workflows"
                }
                return "\(group.name) (\(detail))"
            }
            report.line("      runner groups in \(organization): " + parts.joined(separator: ", "))
        }
    }

    private static func checkLap(_ status: InstallationStatus, client: GitHubDemandClient, label: String, report: inout Report) {
        let polls = max(status.lapPolls, 1)
        let lap = client.pollInterval * polls
        report.line("      full lap: \(count(status.watchedRepositories, "repository", "repositories")), about \(count(polls, "poll", "polls")) at \(describe(client.pollInterval))")
        if lap > longestLap {
            report.warning("\(label): a full lap over \(count(status.watchedRepositories, "repository", "repositories")) takes about \(describe(lap)), so a queued job can wait that long before sand sees it. Narrowing the App's repository selection shortens it.")
        }
    }

    private static func describe(_ job: DemandJob, client: GitHubDemandClient, now: Date) -> String {
        let queued = job.job
        let group: String
        if let name = queued.runnerGroupName, !name.isEmpty {
            group = "group \(name) (id \(queued.runnerGroupId.map(String.init) ?? "none"))"
        } else if let id = queued.runnerGroupId, id != 0 {
            group = "group id \(id)"
        } else {
            group = "group none shown"
        }
        let age = describe(.seconds(max(0, Int(now.timeIntervalSince(queued.createdAt)))))
        let head = "\(queued.repository) job \(queued.id) \"\(queued.name)\" [\(queued.labels.joined(separator: ", "))], \(group), \(age) old"
        switch job.match {
        case .matched(let index, let scope):
            let title = client.routes.first { $0.index == index }?.title ?? "route \(index)"
            return "\(head) -> \(title), \(describe(scope))"
        case .unmatched(let reason):
            return "\(head) -> none: \(describe(reason))"
        }
    }

    // Delays and backoffs hold boots back only while their sand run lives, so a dead writer's are left out.
    private static func describe(_ saved: SavedState, path: String, now: Date, memory: SavedMemory?, report: inout Report) {
        let state: OnDemandState
        let writerRunning: Bool
        switch saved {
        case .missing:
            return
        case .unreadable(let error):
            report.line("- sand run state: \(error)")
            report.warning("sand run state: \(error)")
            return
        case let .found(found, running):
            (state, writerRunning) = (found, running)
        }
        if writerRunning {
            report.line("- sand run state (\(path)), written by sand run pid \(state.pid):")
        } else {
            report.line("- sand run state (\(path)): from a sand run (pid \(state.pid)) that is no longer running, so its boot delays and backoffs are left out")
        }
        if state.runners.isEmpty {
            report.line("    on-demand runners: none")
        } else {
            report.line("    on-demand runners:")
            for record in state.runners.sorted(by: { $0.vm < $1.vm }) {
                var line = "      \(record.vm): \(record.phase) since \(clockTime(record.phaseSince)), \(record.route), \(describe(record.scope))"
                if let name = record.runnerName {
                    line += ", runner \(name)" + (record.runnerId.map { " (id \($0))" } ?? "")
                }
                if record.registrationGone {
                    line += ", registration gone"
                }
                report.line(line)
            }
        }
        guard writerRunning else {
            return
        }
        if let memory {
            report.line("    \(memory.line)")
        }
        func until(_ date: Date) -> String {
            date > now ? "until \(clockTime(date))" : "ended \(clockTime(date))"
        }
        if state.bootDelays.isEmpty {
            report.line("    boot delays: none")
        } else {
            report.line("    boot delays:")
            for delay in state.bootDelays {
                report.line("      \(delay.route) [\(delay.labels.joined(separator: ", "))]: \(until(delay.until)) (\(delay.wasted) wasted boots)")
            }
        }
        if state.backoffs.isEmpty {
            report.line("    backoffs: none")
        } else {
            report.line("    backoffs:")
            for backoff in state.backoffs {
                report.line("      \(backoff.key): \(until(backoff.until)) after \(count(backoff.failures, "failure", "failures")): \(backoff.lastError)")
            }
        }
    }

    static func isRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else {
            return false
        }
        return kill(pid, 0) == 0 || errno != ESRCH
    }

    static func describe(_ scope: RunnerScope) -> String {
        switch scope {
        case .organization(let organization):
            return "organization \(organization)"
        case .repository(let repository):
            return "repository \(repository)"
        }
    }

    private static func waitsForPull(_ routes: [ImageWaitRoute], held: Bool) -> String {
        let one = routes.count == 1
        let titles = ConfigValidator.prose(routes.map(\.title))
        let images = ConfigValidator.unique(routes.map(\.image))
        let learns = held
            ? "\(titles) \(one ? "comes" : "come") first for this job, and sand learns whether \(one ? "it runs" : "they run")"
            : "sand learns whether \(titles) \(one ? "runs" : "run")"
        let from = images.count == 1
            ? "\(one ? "its" : "their") image, \(images[0]), which is not pulled yet. sand run pulls it"
            : "their images, \(ConfigValidator.prose(images)), which are not pulled yet. sand run pulls them"
        // vm.guest saves only the wait for the guest: a job that also asks for the version still waits for a VM to say it.
        let guestOnly = routes.filter { $0.kind == .guest }
        let version = guestOnly.count == routes.count ? "" : ", then reads which system \(one ? "it runs" : "they run") once a VM of \(images.count == 1 ? "it" : "each") boots"
        let avoids = guestOnly.isEmpty ? "" : "; vm.guest on \(ConfigValidator.prose(ConfigValidator.unique(guestOnly.map(\.typeName)))) avoids the wait"
        return "\(learns) macOS or Linux from \(from) before other images and logs why if a pull is refused\(version)\(avoids)"
    }

    // Only a route that boots on demand gets a system check boot.
    private static func checkBoot(_ routes: [ImageWaitRoute], each: Bool) -> String {
        guard routes.contains(where: \.onDemand) else {
            return ""
        }
        return ", or with a short system check boot\(each && routes.allSatisfy(\.onDemand) ? " of each" : "") once this Mac is not busy"
    }

    private static func waitsForVersion(_ routes: [ImageWaitRoute]) -> String {
        let one = routes.count == 1
        let images = ConfigValidator.unique(routes.map(\.image))
        let image = images.count == 1
            ? "a VM of \(one ? "its" : "their") image, \(images[0]), boots"
            : "a VM of each of their images, \(ConfigValidator.prose(images)), boots"
        return "sand learns which system \(ConfigValidator.prose(routes.map(\.title))) \(one ? "runs" : "run") when \(image)\(checkBoot(routes, each: images.count > 1))"
    }

    private static func waitsForNewCopy(_ routes: [ImageWaitRoute]) -> String {
        let one = routes.count == 1
        let carried = ConfigValidator.unique(routes.compactMap { route -> String? in
            guard case .pulledAgain(let label) = route.kind else {
                return nil
            }
            return label
        })
        let images = ConfigValidator.unique(routes.map(\.image))
        let image = images.count == 1
            ? "\(one ? "its" : "their") image, \(images[0]), was pulled again, and sand learns which system the new copy runs"
            : "their images, \(ConfigValidator.prose(images)), were pulled again, and sand learns which system each new copy runs"
        return "\(ConfigValidator.prose(routes.map(\.title))) \(one ? "carries" : "carry") \(ConfigValidator.prose(carried)) from before \(image) when a VM of it boots\(checkBoot(routes, each: false))"
    }

    static func describe(_ reason: UnmatchedReason) -> String {
        switch reason {
        case .noLabels:
            return "the job has no labels"
        case .notATarget:
            return "its repository is not a target here"
        case .noRouteWithLabels(let labels):
            return "no route here has all of \(labels.joined(separator: ", "))"
        case .waitingForImage(let labels, let routes, let held):
            let guests = routes.filter(\.kind.waitsForPull)
            let versions = routes.filter { $0.kind == .version }
            let again = routes.filter { !$0.kind.waitsForPull && $0.kind != .version }
            let clauses = [
                guests.isEmpty ? nil : waitsForPull(guests, held: held != nil),
                versions.isEmpty ? nil : waitsForVersion(versions),
                again.isEmpty ? nil : waitsForNewCopy(again),
            ].compactMap { $0 }
            let start = held != nil && guests.count == routes.count ? "" : "no route here has all of \(labels.joined(separator: ", ")) yet: "
            return start + clauses.joined(separator: "; ")
        case .groupDenies(let group, let reason):
            return "runner group \(group) does not take it (\(reason))"
        case .groupUnknown(let group, let reason):
            return "sand cannot tell whether runner group \(group) takes it (\(reason))"
        }
    }

    private static func describe(_ state: InstallationStatus.State) -> String {
        switch state {
        case .ok:
            return "reachable"
        case .held(let hold):
            switch hold.reason {
            case .rateLimited:
                return "rate limited, held until \(clockTime(hold.untilDate))"
            case .missingPermission(let message):
                return "refused (\(message)), held until \(clockTime(hold.untilDate))"
            }
        case .notInstalled(let message), .moved(let message), .failed(let message):
            return message
        }
    }

    private static func describe(_ requests: RequestCount) -> String {
        var parts = ["\(requests.ok) answered 200", "\(requests.notModified) answered 304"]
        if requests.other > 0 {
            parts.append("\(requests.other) other")
        }
        return "\(requests.sent) (\(parts.joined(separator: ", ")))"
    }

    private static func describe(_ rateLimit: RateLimit?) -> String {
        guard let rateLimit else {
            return "no rate limit numbers"
        }
        return "rate limit: \(rateLimit.remaining) of \(rateLimit.limit) left, resets \(clockTime(rateLimit.resetDate))"
    }

    static func describe(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        if seconds < 60 {
            return "\(seconds)s"
        }
        if seconds < 3_600 {
            return seconds % 60 == 0 ? "\(seconds / 60)m" : "\(seconds / 60)m \(seconds % 60)s"
        }
        let minutes = seconds % 3_600 / 60
        return minutes == 0 ? "\(seconds / 3_600)h" : "\(seconds / 3_600)h \(minutes)m"
    }

    static func clockTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "HH:mm'Z'"
        return formatter.string(from: date)
    }

    // Job names, labels and error texts come from GitHub, and whoever can push a workflow chooses a job's name.
    static func printable(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControl) else {
            return text
        }
        var result = ""
        for scalar in text.unicodeScalars {
            if isControl(scalar) {
                let hex = String(scalar.value, radix: 16)
                result += hex.count == 1 ? "\\x0\(hex)" : "\\x\(hex)"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    private static func count(_ value: Int, _ one: String, _ many: String) -> String {
        "\(value) \(value == 1 ? one : many)"
    }

    private struct Report {
        var lines: [String] = []
        var issues: [ConfigValidationIssue] = []

        mutating func line(_ text: String) {
            lines.append(DoctorJobs.printable(text))
        }

        mutating func error(_ message: String) {
            issues.append(ConfigValidationIssue(severity: .error, message: DoctorJobs.printable(message)))
        }

        mutating func warning(_ message: String) {
            issues.append(ConfigValidationIssue(severity: .warning, message: DoctorJobs.printable(message)))
        }
    }
}

private enum SavedState {
    case missing
    case unreadable(String)
    case found(OnDemandState, writerRunning: Bool)

    static func read(directory: URL, isRunning: (Int32) -> Bool) -> SavedState {
        do {
            guard let state = try OnDemandStateStore.readWithoutLock(directory: directory) else {
                return .missing
            }
            return .found(state, writerRunning: isRunning(state.pid))
        } catch {
            return .unreadable(String(describing: error))
        }
    }
}

// The memory a running sand run holds, worked out from the config's warm entries and each recorded VM's own
// config.json, without running Tart.
private struct SavedMemory {
    let budgetMb: Int
    let warmMb: Int
    let recorded: [(vm: String, mb: Int)]
    let routeSizes: [Int?]

    init(config: Config, state: OnDemandState, limit: MemoryLimit, detector: GuestOSDetector, guest: (Config.VM) -> GuestOS?) {
        let plan = MemoryPlan(config: config, detector: detector, limit: limit)
        budgetMb = plan.budgetMb
        warmMb = plan.warmMb
        recorded = state.runners.filter { $0.phase != "vmGone" }.sorted { $0.vm < $1.vm }.compactMap { record in
            detector.memoryMb(vmNamed: record.vm).map { (record.vm, MemoryLimit.counted($0)) }
        }
        routeSizes = config.routes(guest: guest).map { route in
            MemoryPlan.vm(of: route, config: config).flatMap { detector.memoryMb(for: $0).countedMb }
        }
    }

    var heldMb: Int {
        warmMb + recorded.map(\.mb).reduce(0, +)
    }

    var line: String {
        let runners = recorded.map { "\($0.vm) \(MemoryText.describe($0.mb))" }
        let parts = ["warm \(MemoryText.describe(warmMb))"] + (runners.isEmpty ? [] : [runners.joined(separator: ", ")])
        return "memory: sand run holds \(MemoryText.part(heldMb, of: budgetMb)) for guests (\(parts.joined(separator: "; ")))"
    }

    func note(route index: Int) -> String? {
        guard routeSizes.indices.contains(index), let need = routeSizes[index], need > budgetMb - heldMb else {
            return nil
        }
        return "needs \(MemoryText.describe(need)), \(MemoryText.describe(max(0, budgetMb - heldMb))) of \(MemoryText.describe(budgetMb)) for guests free now"
    }
}

// The boot delays and backoffs a running sand run holds, to show next to the jobs they hold back.
private struct Pacing {
    let state: OnDemandState
    let routes: [RunnerRoute]
    let memory: SavedMemory?

    func notes(for job: DemandJob, apiURL: String, now: Date) -> String {
        guard case let .matched(index, scope) = job.match, routes.indices.contains(index) else {
            return ""
        }
        let route = routes[index]
        var notes: [String] = []
        let labels = BootDelayKey(routeIndex: index, labels: job.job.labels).labels
        if let delay = state.bootDelays.first(where: { $0.belongs(toRouteLabelled: route.label, identity: route.identity) && $0.labels == labels && $0.until > now }) {
            notes.append("boot delayed until \(DoctorJobs.clockTime(delay.until)) (\(delay.wasted) wasted boots)")
        }
        if let backoff = active(PacingKey.type(route.name), now: now) {
            notes.append("type \(route.name) backs off until \(DoctorJobs.clockTime(backoff.until)): \(backoff.lastError)")
        }
        let registration = PacingKey.registration(route.name, scope: ScopeKey(apiURL: apiURL, scope: scope.lowercased))
        if let backoff = active(registration, now: now) {
            notes.append("registration at \(DoctorJobs.describe(scope)) backs off until \(DoctorJobs.clockTime(backoff.until)): \(backoff.lastError)")
        }
        if let note = memory?.note(route: index) {
            notes.append(note)
        }
        return notes.map { "; " + $0 }.joined()
    }

    private func active(_ key: String, now: Date) -> RecordedBackoff? {
        state.backoffs.first { $0.key == key && $0.until > now }
    }
}

private extension InstallationStatus.State {
    var isHeld: Bool {
        if case .held = self {
            return true
        }
        return false
    }
}

private extension RequestCount {
    mutating func add(_ count: RequestCount) {
        sent += count.sent
        ok += count.ok
        notModified += count.notModified
        other += count.other
    }
}
