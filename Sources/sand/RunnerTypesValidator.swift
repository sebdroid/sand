import Foundation

extension ConfigValidator {
    func validateRunnerTypes(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if config.runnerTypes.isEmpty, !config.github.isEmpty {
            issues.append(.init(severity: .error, message: "github lists servers, but runnerTypes is empty; define the types they offer under runnerTypes."))
        }
        if config.github.isEmpty, config.script.isEmpty, !config.runnerTypes.isEmpty {
            issues.append(.init(severity: .error, message: "runnerTypes lists types, but github is empty; list the GitHub servers that offer them under github."))
        }
        if config.defaults != nil, config.runnerTypes.isEmpty {
            issues.append(.init(severity: .warning, message: "defaults applies only to runnerTypes entries, and this file defines none, so nothing reads it."))
        }
        Self.checkDuration(config.pollInterval, key: "pollInterval", label: nil, issues: &issues)
        Self.checkDuration(config.defaults?.idleTimeout, key: "idleTimeout", label: "defaults", issues: &issues)
        if let defaults = config.defaults {
            issues += Self.parkIssues(after: defaults.parkAfter, for: defaults.parkFor, resolvedAfter: defaults.parkAfter, stopAfter: false).map { $0.labelled("defaults") }
        }
        let routes = config.routes(guest: guest(for:))
        issues.append(contentsOf: validateTypes(config, types: types))
        issues.append(contentsOf: validateServers(config, routes: routes))
        issues.append(contentsOf: validateTypeRouteKeys(config, routes: routes))
        issues.append(contentsOf: validateCaps(config, routes: routes))
        issues.append(contentsOf: validateGeneratedNames(config, types: types, routes: routes))
        issues.append(contentsOf: validateScriptEntries(config, types: types))
        issues.append(contentsOf: validateTypeStopAfter(config, routes: routes))
        issues.append(contentsOf: Self.runnerDownloadIssues(config, types: types))
        return issues
    }

    // With runnerCache false each guest downloads the runner from github.com and release-assets.githubusercontent.com,
    // whatever server it registers with. Softnet lets guests reach public addresses unless a softnetBlock rule closes
    // them, so only those rules can keep the download out.
    static func runnerDownloadIssues(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var entries: [(label: String, vm: Config.VM, servers: [String?])] = []
        let installing = config.runnerTypeIndicesInstallingRunner
        for (index, type) in types.enumerated() {
            guard installing.contains(index), let vm = type.vm, vm.runnerCache == .off else {
                continue
            }
            let servers = config.github.filter { config.offeredTypeIndices($0).contains(index) }.map(\.serverUrl)
            entries.append(("runner type \(type.name)", vm, servers))
        }
        var issues: [ConfigValidationIssue] = []
        for entry in entries {
            if entry.vm.run.softnet, !entry.vm.run.softnetBlock.isEmpty {
                issues.append(.init(severity: .warning, message: "\(entry.label): runnerCache false needs github.com and release-assets.githubusercontent.com reachable; check that the vm.run.softnetBlock rules leave them open"))
            }
            var seen = Set<String>()
            for serverUrl in entry.servers {
                guard let host = try? GitHubHost(serverUrl: serverUrl), host != .dotCom,
                      let name = URLComponents(string: host.webURL)?.host, seen.insert(name).inserted else {
                    continue
                }
                issues.append(.init(severity: .warning, message: "\(entry.label): runnerCache false downloads the runner from github.com, not from \(name); guests that cannot reach github.com never get a runner"))
            }
        }
        return issues
    }

    func validateOnly(_ only: [String], config: Config) -> [ConfigValidationIssue] {
        let known = config.runnerTypes.map(\.name) + config.script.map(\.name)
        let lowered = Set(known.map { $0.lowercased() })
        return only.filter { !lowered.contains($0.lowercased()) }.map { name in
            .init(severity: .error, message: "--only: unknown runner type or script entry '\(name)'; known: \(Self.list(known)).")
        }
    }

    private func validateTypes(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var owners: [String: String] = [:]
        let cacheDirs = Self.runnerCacheDirs(config, types: types)
        let toolCacheImages = Self.toolCacheImages(types: types)
        let toolCacheBuildImages = Self.toolCacheBuildImages(types: types)
        let installing = config.runnerTypeIndicesInstallingRunner
        for (index, type) in config.runnerTypes.enumerated() {
            let resolved = types[index]
            let name = type.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? "runnerTypes[\(index)]" : "runnerType \(name)"
            var typeIssues: [ConfigValidationIssue] = []
            if name.isEmpty {
                typeIssues.append(.init(severity: .error, message: "name must not be empty."))
            } else {
                if !Self.isPlainName(name) {
                    typeIssues.append(.init(severity: .error, message: "name may only contain letters, digits, '-', '_' and '.', since it becomes a runner label and part of VM names."))
                }
                if let builtIn = RunnerLabels.builtInNames.first(where: { $0.lowercased() == name.lowercased() }) {
                    typeIssues.append(.init(
                        severity: .warning,
                        message: "name is the label \(builtIn), which sand gives runners itself, so a job cannot ask for this type by its name; rename it."
                    ))
                }
                if let owner = owners[name.lowercased()] {
                    typeIssues.append(.init(severity: .error, message: "name is also used by \(owner); names must be unique across runnerTypes, ignoring case."))
                } else {
                    owners[name.lowercased()] = label
                }
            }
            if let runnerName = type.runnerName {
                if runnerName.isEmpty {
                    typeIssues.append(.init(severity: .error, message: "runnerName must not be empty when set."))
                } else if !Self.isPlainName(runnerName) {
                    typeIssues.append(.init(
                        severity: .error,
                        message: "runnerName may only contain letters, digits, '-', '_' and '.', since it is passed to config.sh on a command line."
                    ))
                } else if !installing.contains(index), config.script.contains(where: { config.scriptRunnerType($0) == index }) {
                    typeIssues.append(.init(severity: .warning, message: "runnerName names no runner, since no github entry offers this type and its script entries register none."))
                }
            }
            if let maxRunners = type.maxRunners, maxRunners <= 0 {
                typeIssues.append(.init(severity: .error, message: "maxRunners must be greater than 0."))
            }
            Self.checkDuration(type.idleTimeout, key: "idleTimeout", label: nil, issues: &typeIssues)
            typeIssues += Self.parkIssues(after: type.parkAfter, for: type.parkFor, resolvedAfter: resolved.parkAfter, stopAfter: type.stopAfter != nil)
            if let vm = resolved.vm {
                validateVM(vm, issues: &typeIssues)
                validateRunnerCache(vm, github: installing.contains(index), issues: &typeIssues)
                validateMountsAvoidRunnerCache(vm.mounts, cacheDirs: cacheDirs, issues: &typeIssues)
                validateMountsAvoidToolCache(vm.mounts, images: toolCacheImages, buildImages: toolCacheBuildImages, issues: &typeIssues)
            } else {
                typeIssues.append(.init(severity: .error, message: "vm.source is required, here or in defaults.vm."))
            }
            if let preRun = resolved.preRun, preRun.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                typeIssues.append(.init(severity: .error, message: "preRun must not be empty when provided."))
            }
            if let postRun = resolved.postRun, postRun.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                typeIssues.append(.init(severity: .error, message: "postRun must not be empty when provided."))
            }
            if let healthCheck = resolved.healthCheck {
                validateHealthCheck(healthCheck, issues: &typeIssues)
            }
            if !config.github.isEmpty, !config.github.contains(where: { config.offeredTypeIndices($0).contains(index) }),
               !config.script.contains(where: { config.scriptRunnerType($0) == index }) {
                typeIssues.append(.init(severity: .warning, message: "no github entry offers it."))
            }
            issues.append(contentsOf: typeIssues.map { $0.labelled(label) })
        }
        return issues
    }

    private func validateServers(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var names: [String: String] = [:]
        let knownTypes = Self.list(config.runnerTypes.map(\.name))
        for (index, server) in config.github.enumerated() {
            let label = config.githubLabel(index)
            var serverIssues: [ConfigValidationIssue] = []
            func error(_ message: String) {
                serverIssues.append(.init(severity: .error, message: message))
            }
            if let name = server.name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("name must not be empty when set.")
            } else if let name = server.resolvedName {
                if let other = names[name.lowercased()] {
                    error("name is also used by \(other); give each github entry its own name, ignoring case. Two entries on one host need a name each.")
                } else {
                    names[name.lowercased()] = "github[\(index)]"
                }
            }
            Self.appIssues(appId: server.appId, clientId: server.clientId, prefix: "").forEach(error)
            if let keyPath = validatePrivateKeySource(path: server.privateKeyPath, command: server.privateKeyCommand, issues: &serverIssues) {
                validatePrivateKeyPermissions(keyPath, key: "privateKeyPath", issues: &serverIssues)
            }
            do {
                if try GitHubHost(serverUrl: server.serverUrl).webURL.hasPrefix("http://") {
                    serverIssues.append(.init(severity: .warning, message: "serverUrl uses http; the GitHub App token and the runner configs are sent unencrypted."))
                }
            } catch {
                serverIssues.append(.init(severity: .error, message: "serverUrl \(error)"))
            }
            if server.organizations.isEmpty, server.repositories.isEmpty {
                error("list at least one organization or repository.")
            }
            let organizations = Set(server.organizations.map { $0.lowercased() })
            for (position, organization) in server.organizations.enumerated() {
                if organization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    error("organizations[\(position)] must not be empty.")
                } else if organization.contains("/") {
                    error("organizations[\(position)]: '\(organization)' is not an organization name; list repositories under repositories.")
                }
            }
            for (position, repository) in server.repositories.enumerated() {
                let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                    error("repositories[\(position)]: '\(repository)' must be owner/name.")
                    continue
                }
                if organizations.contains(parts[0].lowercased()) {
                    serverIssues.append(.init(severity: .warning, message: "repository '\(repository)' belongs to the listed organization \(parts[0]); its jobs get a repository runner."))
                }
            }
            if let runnerGroup = server.runnerGroup {
                if runnerGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    error("runnerGroup must not be empty when set.")
                } else if server.organizations.isEmpty {
                    error("runnerGroup needs an organization; repository runners always register in the default group.")
                }
            }
            if let maxRunners = server.maxRunners, maxRunners <= 0 {
                error("maxRunners must be greater than 0.")
            }
            Self.checkDuration(server.pollInterval, key: "pollInterval", label: nil, issues: &serverIssues)
            if let offers = server.offers {
                if offers.isEmpty {
                    serverIssues.append(.init(severity: .warning, message: "offers is empty, so this server offers no runner types; leave it out to offer every type."))
                }
                var offered: [String: Int] = [:]
                for (position, name) in offers.enumerated() {
                    if config.runnerTypeIndex(named: name) == nil {
                        error("offers[\(position)]: unknown runner type '\(name)'; known: \(knownTypes).")
                    }
                    if let earlier = offered[name.lowercased()] {
                        serverIssues.append(.init(severity: .warning, message: "offers[\(position)]: '\(name)' repeats offers[\(earlier)]."))
                    } else {
                        offered[name.lowercased()] = position
                    }
                }
            }
            serverIssues.append(contentsOf: validateOverrides(config, server: server, routes: routes.filter { $0.source.server == index }, knownTypes: knownTypes))

            let onDemand = routes.filter { route in
                route.source.server == index && route.isOnDemand && route.source.override.flatMap { server.overrides[$0].registration } == nil
            }
            if server.resolvedRegistration == .token {
                if onDemand.isEmpty {
                    serverIssues.append(.init(severity: .warning, message: "registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."))
                } else {
                    let names = Self.unique(onDemand.map(\.name))
                    error("registration: token needs every route here to be warm, but \(Self.list(names)) \(names.count == 1 ? "boots" : "boot") on demand, which needs jit; set registration: token on the overrides lines that keep VMs warm instead, or registration: jit on an overrides line for \(names.count == 1 ? "it" : "each").")
                }
            }
            issues.append(contentsOf: serverIssues.map { $0.labelled(label) })
        }
        issues.append(contentsOf: validateSharedTargets(config, routes: routes))
        return issues
    }

    // Two entries that boot VMs on demand for one target would both boot for its jobs. One App's demand client never
    // reads another App's warm runners as supply, so beside an entry that boots on demand only the same App may stay.
    private func validateSharedTargets(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        for shared in config.sharedTargets(routes: routes) {
            guard let booting = shared.onDemand.first else {
                continue
            }
            func place(_ index: Int) -> String {
                let server = config.github[index]
                let written = (shared.kind == .organization ? server.organizations : server.repositories).first { $0.lowercased() == shared.target.lowercased() }
                let own = shared.throughOrganization.contains(index) ? ", whose organization this entry lists," : ""
                let other = shared.throughOrganization.contains(booting) ? "served by \(config.githubLabel(booting)) through its organization" : "listed in \(config.githubLabel(booting))"
                return "\(shared.kind.rawValue) '\(written ?? shared.target)' on \(shared.webURL)\(own) is also \(other)"
            }
            for index in shared.onDemand.dropFirst() {
                issues.append(.init(
                    severity: .error,
                    message: "\(place(index)), and both boot VMs on demand for it; only one github entry may boot VMs for a target, so keep this entry's VMs for it warm with overrides lines, or list it in one entry."
                ).labelled(config.githubLabel(index)))
            }
            let app = config.github[booting].app
            for index in shared.entries where !shared.onDemand.contains(index) && config.github[index].app != app {
                issues.append(.init(
                    severity: .error,
                    message: "\(place(index)), which boots VMs on demand for it with another App; sand reads each App's queue on its own and would not count this entry's warm runners for those jobs, so use the same App here, or list the target in one entry."
                ).labelled(config.githubLabel(index)))
            }
        }
        return issues
    }

    // routes are the server's own, so each line's checks read what its route resolves to, the type's warm included.
    private func validateOverrides(_ config: Config, server: Config.GitHubServer, routes: [RunnerRoute], knownTypes: String) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let offered = config.offeredTypeIndices(server)
        var covered: [Int: [(line: Int, organizations: [String], repositories: [String])]] = [:]
        for (index, line) in server.overrides.enumerated() {
            let type = line.runnerType.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = type.isEmpty ? "overrides[\(index)]" : "overrides[\(index)] (\(type))"
            func error(_ message: String) {
                issues.append(.init(severity: .error, message: "\(label): \(message)"))
            }
            let typeIndex = config.runnerTypeIndex(named: type)
            if type.isEmpty {
                error("runnerType is required.")
            } else if typeIndex == nil {
                issues.append(.init(severity: .error, message: "overrides[\(index)]: unknown runner type '\(type)'; known: \(knownTypes)."))
            } else if let typeIndex, !offered.contains(typeIndex) {
                if let offers = server.offers {
                    error("runner type '\(type)' is not offered here; offers lists \(Self.list(offers)).")
                } else {
                    error("runner type '\(type)' is kept for its script entries, so a server offers it only when its offers lists it.")
                }
            }
            for (kind, named, listed) in [
                ("organization", line.organizations ?? [], server.organizations),
                ("repository", line.repositories ?? [], server.repositories),
            ] {
                let known = Set(listed.map { $0.lowercased() })
                for target in named where !known.contains(target.lowercased()) {
                    error("\(kind) '\(target)' is not listed on this server; listed: \(Self.list(listed)).")
                }
            }
            let targets = line.targets(serverOrganizations: server.organizations, serverRepositories: server.repositories)
            let all = targets.organizations + targets.repositories
            if all.isEmpty {
                error("covers no target; list some of the server's organizations or repositories, or leave both out.")
            }
            if let runnerGroup = line.runnerGroup {
                if runnerGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    error("runnerGroup must not be empty when set.")
                } else if targets.organizations.isEmpty {
                    error("runnerGroup needs an organization in this line; repository runners always register in the default group.")
                }
            }
            let lineWarm = line.warm ?? 0
            if lineWarm < 0 {
                error("warm must be 0 or more.")
            } else if lineWarm > 0, all.count > 1 {
                error("warm: \(lineWarm) needs exactly one target, but this line covers \(Self.list(all)).")
            }
            let route = routes.first { $0.source.override == index }
            let warm = route?.warm ?? lineWarm
            let keepsEveryVMWarm = route.map { $0.warm > 0 && !$0.isOnDemand } ?? line.keepsEveryVMWarm
            if let maxRunners = line.maxRunners {
                if maxRunners <= 0 {
                    error("maxRunners must be greater than 0.")
                } else if maxRunners < warm {
                    error("maxRunners (\(maxRunners)) must not be below warm (\(warm)).")
                }
            }
            if line.registration == .token {
                if !keepsEveryVMWarm {
                    error("registration: token needs every VM of this line to be warm; set warm and leave maxRunners out or at warm, or use jit.")
                } else if server.resolvedRegistration != .token {
                    issues.append(.init(severity: .warning, message: "\(label): registration is token; each VM gets a reusable registration token instead of a single-use just-in-time runner config."))
                }
            }
            Self.checkDuration(line.idleTimeout, key: "idleTimeout", label: label, issues: &issues)
            if line.idleTimeout != nil, keepsEveryVMWarm {
                issues.append(.init(severity: .warning, message: "\(label): idleTimeout has no effect, since this line keeps \(warm) warm and boots none on demand."))
            }
            if let typeIndex {
                for earlier in covered[typeIndex] ?? [] {
                    let overlap = Self.intersection(targets.organizations, earlier.organizations) + Self.intersection(targets.repositories, earlier.repositories)
                    if !overlap.isEmpty {
                        error("\(Self.list(overlap)) \(overlap.count == 1 ? "is" : "are") already covered by overrides[\(earlier.line)]; two lines for one type must not cover the same target.")
                    }
                }
                covered[typeIndex, default: []].append((index, targets.organizations, targets.repositories))
            }
        }
        return issues
    }

    // A type's warm and runnerGroup apply only where they can mean one thing. Where they cannot, the message gives the
    // overrides line to write instead, with the type's maxRunners when it lets the line boot VMs on demand.
    private func validateTypeRouteKeys(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        for (typeIndex, type) in config.runnerTypes.enumerated() where type.warm != nil || type.runnerGroup != nil {
            let name = type.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? "runnerTypes[\(typeIndex)]" : "runnerType \(name)"
            let reach = config.reach(ofType: typeIndex)
            let entries = reach.entries.map(config.githubLabel)
            var typeIssues: [ConfigValidationIssue] = []
            func error(_ message: String) {
                typeIssues.append(.init(severity: .error, message: message))
            }
            func line(_ keys: [String]) -> String {
                "- { " + (["runnerType: \(type.name)"] + keys).joined(separator: ", ") + " }"
            }
            func targetKey(_ target: Config.TypeReach.Target) -> String {
                "\(target.kind == .organization ? "organizations" : "repositories"): [\(target.name)]"
            }
            func newLine(_ keys: [String], under entry: Int) -> String {
                "\(line(keys)) under \(config.githubLabel(entry))'s overrides"
            }
            func lineRoutes(_ entry: Int) -> [(route: RunnerRoute, line: Config.GitHubServer.Override?)] {
                routes.filter { $0.source.type == typeIndex && $0.source.server == entry }.map { route in
                    (route, route.source.override.map { config.github[entry].overrides[$0] })
                }
            }
            // A second line for a target is refused, so a target that already has a line for the type takes the keys
            // there, and one whose line covers several targets cannot take warm at all.
            func warmPlace(_ warm: Int, entries: [Int]) -> String? {
                let maxRunners = type.maxRunners.flatMap { $0 > warm ? "maxRunners: \($0)" : nil }
                for entry in entries {
                    let targets = reach.targets.filter { $0.entry == entry }
                    let entryRoutes = lineRoutes(entry)
                    for target in targets {
                        let covering = entryRoutes.first {
                            (target.kind == .organization ? $0.route.organizations : $0.route.repositories).contains { $0.lowercased() == target.name.lowercased() }
                        }
                        guard let covering else {
                            continue
                        }
                        guard let existing = covering.line else {
                            let keys = (targets.count > 1 ? [targetKey(target)] : []) + ["warm: \(warm)"] + (maxRunners.map { [$0] } ?? [])
                            return newLine(keys, under: entry)
                        }
                        if covering.route.targets.count == 1, existing.warm == nil {
                            let keys = ["warm: \(warm)"] + (existing.maxRunners == nil ? maxRunners.map { [$0] } ?? [] : [])
                            return "\(keys.joined(separator: ", ")) added to \(covering.route.label)"
                        }
                    }
                }
                return nil
            }
            func groupPlace(_ group: String, entry: Int) -> String? {
                let entryRoutes = lineRoutes(entry).filter { !$0.route.organizations.isEmpty }
                guard entryRoutes.contains(where: { $0.line != nil }) else {
                    return newLine(["runnerGroup: \(group)"], under: entry)
                }
                let places = entryRoutes.compactMap { pair -> String? in
                    guard let existing = pair.line else {
                        return newLine(["organizations: [\(pair.route.organizations.joined(separator: ", "))]", "runnerGroup: \(group)"], under: entry)
                    }
                    return existing.runnerGroup == nil ? "runnerGroup: \(group) added to \(pair.route.label)" : nil
                }
                return places.isEmpty ? nil : Self.prose(places)
            }

            if let warm = type.warm {
                if warm < 0 {
                    error("warm must be 0 or more.")
                } else if warm > 0, reach.entries.isEmpty {
                    typeIssues.append(.init(severity: .warning, message: "warm has no effect, since no github entry offers this type; a script entry keeps its own warm."))
                } else if warm > 0, reach.entries.count == 1, reach.targets.count > 1 {
                    let place = warmPlace(warm, entries: reach.entries).map { ": " + $0 } ?? ""
                    error("warm: \(warm) needs exactly one target, but \(entries[0]) offers this type to \(Self.list(reach.targets.map(\.name))); keep it on an overrides line for one of them instead\(place).")
                } else if warm > 0, reach.entries.count > 1 {
                    let place = warmPlace(warm, entries: reach.entries).map { ", such as " + $0 } ?? ""
                    error("warm: \(warm) needs exactly one target, but \(Self.prose(entries)) offer this type; keep it on an overrides line of the entry that keeps it warm instead\(place).")
                } else if warm > 0, reach.takesWarm, let route = routes.first(where: { $0.source.type == typeIndex }), let override = route.source.override,
                          config.github[route.source.server].overrides[override].warm != nil {
                    typeIssues.append(.init(severity: .warning, message: "warm is also set by \(route.label), which wins; keep one."))
                }
            }

            if let runnerGroup = type.runnerGroup {
                let withOrganizations = reach.entries.filter { !config.github[$0].organizations.isEmpty }
                if runnerGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    error("runnerGroup must not be empty when set.")
                } else if reach.entries.isEmpty {
                    typeIssues.append(.init(severity: .warning, message: "runnerGroup has no effect, since no github entry offers this type."))
                } else if withOrganizations.isEmpty {
                    error("runnerGroup needs an organization, but this type is offered only to repositories, whose runners always register in the default group; remove it.")
                } else if withOrganizations.count > 1 {
                    let place = groupPlace(runnerGroup, entry: withOrganizations[0]).map { ", such as " + $0 } ?? ""
                    error("runnerGroup names a group of one server's organizations, but \(Self.prose(withOrganizations.map(config.githubLabel))) offer this type to organizations; keep it on an overrides line for this type in each entry that lists organizations instead\(place).")
                } else if reach.entries.count > 1 {
                    let place = groupPlace(runnerGroup, entry: withOrganizations[0]).map { ": " + $0 } ?? ""
                    error("runnerGroup applies only when one github entry offers this type, and others offer it to repositories; keep it on an overrides line for this type instead\(place).")
                }
            }
            issues.append(contentsOf: typeIssues.map { $0.labelled(label) })
        }
        return issues
    }

    private func validateCaps(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var warmByType: [Int: Int] = [:]
        var warmByServer: [Int: Int] = [:]
        for route in routes {
            let (type, server, override) = (route.source.type, route.source.server, route.source.override)
            warmByType[type, default: 0] += route.warm
            warmByServer[server, default: 0] += route.warm
            if route.isOnDemand, route.guest == .linux, route.maxRunners == nil, route.typeMaxRunners == nil, route.serverMaxRunners == nil {
                issues.append(.init(
                    severity: .error,
                    message: "\(route.label): an on-demand Linux route needs a cap, so a burst of jobs cannot boot one VM each; set maxRunners on the type, the server or an overrides line."
                ))
            }
            if let override, let maxRunners = config.github[server].overrides[override].maxRunners, let typeMax = route.typeMaxRunners, typeMax > 0, maxRunners > typeMax {
                issues.append(.init(
                    severity: .warning,
                    message: "\(route.label): maxRunners (\(maxRunners)) is above the type's maxRunners (\(typeMax)), which still applies."
                ))
            }
        }
        for (index, type) in config.runnerTypes.enumerated() {
            if let maxRunners = type.maxRunners, maxRunners > 0, let warm = warmByType[index], warm > maxRunners {
                issues.append(.init(severity: .error, message: "runnerType \(type.name): its routes keep \(warm) VMs warm, above its maxRunners (\(maxRunners))."))
            }
        }
        for (index, server) in config.github.enumerated() {
            if let maxRunners = server.maxRunners, maxRunners > 0, let warm = warmByServer[index], warm > maxRunners {
                issues.append(.init(severity: .error, message: "\(config.githubLabel(index)): its routes keep \(warm) VMs warm, above its maxRunners (\(maxRunners))."))
            }
        }
        return issues
    }

    // On-demand VMs are named <name>-od<n> and the warm VMs of a type's routes <type>-warm<n>, so no other VM
    // sand creates or clones from may look like one.
    private func validateGeneratedNames(_ config: Config, types: [Config.ResolvedRunnerType], routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        let onDemand = Self.unique(routes.filter(\.isOnDemand).map(\.name))
        let warm = Self.unique(routes.filter { $0.warm > 0 }.map(\.name))
        let stems = onDemand.map { (prefix: $0, marker: "od", kind: "on-demand") } + warm.map { (prefix: $0, marker: "warm", kind: "warm") }
        guard !stems.isEmpty else {
            return []
        }
        var names: [(name: String, owner: String)] = config.runnerTypes.map { ($0.name, "runnerType \($0.name)") }
        for (name, vm) in types.compactMap({ type in type.vm.map { (type.name, $0) } }) {
            if vm.source.type == .local, let source = vm.source.name {
                names.append((source, "the local vm.source.name of \(name)"))
            }
        }
        var issues: [ConfigValidationIssue] = []
        for (prefix, marker, kind) in stems {
            let stem = "\(prefix.lowercased())-\(marker)"
            for (name, owner) in names {
                let lowered = name.lowercased()
                guard lowered.hasPrefix(stem) else {
                    continue
                }
                let suffix = lowered.dropFirst(stem.count)
                if !suffix.isEmpty, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) {
                    issues.append(.init(
                        severity: .error,
                        message: "\(owner) is named '\(name)', which could clash with the \(kind) VMs of \(prefix) (\(prefix)-\(marker)<n>); rename one of them."
                    ))
                }
            }
        }
        return issues
    }

    // For the place that sets the keys; resolvedAfter is the parkAfter that applies there, its own or the one it takes.
    static func parkIssues(after: String?, for duration: String?, resolvedAfter: String?, stopAfter: Bool) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if let after, ParkRule(after: after, for: nil) == nil {
            issues.append(.init(severity: .error, message: "parkAfter must be a whole number greater than 0 or never, not '\(after)'."))
        }
        if let duration, ParkRule(after: nil, for: duration) == nil {
            issues.append(.init(severity: .error, message: "parkFor must be reload or an interval, not '\(duration)'. An interval is \(ConfigDuration.acceptedForms)"))
        }
        let never = ParkRule(after: resolvedAfter, for: nil).map { $0.after == nil } ?? false
        if duration != nil, never {
            issues.append(.init(severity: .warning, message: "parkFor has no effect, since parkAfter is never."))
        }
        if stopAfter, never {
            issues.append(.init(severity: .warning, message: "parkAfter is never, so a failed run under stopAfter is tried again for as long as it fails, and sand runs until its stopAfter runs have finished."))
        }
        return issues
    }

    static func isPlainName(_ name: String) -> Bool {
        name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    static func checkDuration(_ value: String?, key: String, label: String?, issues: inout [ConfigValidationIssue]) {
        guard let value, ConfigDuration(value) == nil else {
            return
        }
        let message = "\(key) must be an interval, not '\(value)'. An interval is \(ConfigDuration.acceptedForms)"
        issues.append(.init(severity: .error, message: label.map { "\($0): \(message)" } ?? message))
    }

    static func list(_ names: [String]) -> String {
        names.isEmpty ? "none" : names.joined(separator: ", ")
    }

    // "a", "a and b", "a, b and c".
    static func prose(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else {
            return names.first ?? "none"
        }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0.lowercased()).inserted }
    }

    private static func intersection(_ lhs: [String], _ rhs: [String]) -> [String] {
        let other = Set(rhs.map { $0.lowercased() })
        return lhs.filter { other.contains($0.lowercased()) }
    }
}

extension ConfigValidationIssue {
    func labelled(_ label: String) -> ConfigValidationIssue {
        ConfigValidationIssue(severity: severity, message: "\(label): \(message)")
    }
}
