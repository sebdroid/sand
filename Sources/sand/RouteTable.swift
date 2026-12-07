import Foundation

// What sand validate prints after the issues: every route grouped by server, two lines each, the second with its
// labels and memory, so a row stays readable in an 80-column terminal.
enum RouteTable {
    static func shown(for config: Config) -> Bool {
        !config.runnerTypes.isEmpty || !config.script.isEmpty || config.runners.contains { $0.warm != nil || $0.maxRunners != nil || $0.idleTimeout != nil }
    }

    // The memory of a route's or a script entry's VM as the table shows it, or nil while host.memory is unlimited.
    static func memory(_ config: Config, detector: GuestOSDetector) -> ((Config.VM?) -> String)? {
        guard config.limitsMemory else {
            return nil
        }
        return { vm in
            switch vm.map(detector.memoryMb(for:)) {
            case .known(let mb, _)?:
                return "\(MemoryText.describe(mb)), counts as \(MemoryText.describe(MemoryLimit.counted(mb)))"
            case .notPulled?:
                return "known once pulled"
            case .unreadable?, nil:
                return "unknown"
            }
        }
    }

    static func lines(_ config: Config, routes: [RunnerRoute], only: [String] = [], memory: ((Config.VM?) -> String)? = nil) -> [String] {
        let served = routes.filter { Config.serves($0.name, only: only) }
        let routeMemory = memory.map { memory in { (route: RunnerRoute) in memory(MemoryPlan.vm(of: route, config: config)) } }
        var lines: [String] = []
        for (index, server) in config.github.enumerated() {
            let rows = served.filter { if case .runnerType(_, index, _) = $0.source { return true } else { return false } }
            guard !rows.isEmpty else {
                continue
            }
            var header = server.resolvedName ?? "github[\(index)]"
            if let host = try? GitHubHost(serverUrl: server.serverUrl) {
                header += "  \(host.webURL)"
            }
            if let app = server.app {
                header += ", app \(app)"
            }
            header += ", polls every \(config.pollInterval(for: server))"
            lines += ["", header] + block(rows.map { ($0, $0.targetsText) }, memory: routeMemory)
        }
        let shared = sharedTargetLines(config, routes: routes)
        if !shared.isEmpty {
            lines += ["", "shared targets"] + shared
        }
        let runners = config.runners.enumerated().filter { Config.serves($0.element.name, only: only) }
        if !runners.isEmpty {
            let rows = runners.map { index, runner -> (RunnerRoute, String) in
                if let route = served.first(where: { $0.source == .runner(index) }) {
                    return (route, "\(route.targetsText) on \(route.server)")
                }
                return (scriptRoute(runner, index: index), "script")
            }
            lines += ["", "runners"] + block(rows, memory: routeMemory)
        }
        let scripts = config.script.filter { Config.serves($0.name, only: only) }
        if !scripts.isEmpty {
            let types = config.resolvedRunnerTypes
            lines += ["", "script"] + scriptBlock(scripts, memory: memory.map { memory in
                { (entry: Config.ScriptEntry) in memory(config.scriptRunnerType(entry).flatMap { types[$0].vm }) }
            })
        }
        let budgets = stopAfterBlock(config, scripts: scripts, routes: served)
        if !budgets.isEmpty {
            lines += ["", "stopAfter"] + budgets
        }
        let unknown = ConfigValidator.unique(served.filter { route in
            if case .runnerType = route.source { return route.guest == nil } else { return false }
        }.map(\.name))
        if !unknown.isEmpty {
            lines += [""] + wrap("sand cannot tell the guest of \(ConfigValidator.list(unknown)) yet, so it counts \(unknown.count == 1 ? "it" : "them") as macOS. Set vm.guest or pull the image to be sure.")
        }
        return lines.isEmpty ? [] : ["Routes:"] + lines
    }

    // How each runner type and github runners entry gets the Actions runner, under the one folder this Mac keeps it in.
    static func runnerCacheLines(_ config: Config, only: [String] = []) -> [String] {
        let installing = config.runnerTypeIndicesInstallingRunner
        let types = config.resolvedRunnerTypes.enumerated()
            .filter { installing.contains($0.offset) && Config.serves($0.element.name, only: only) }
            .compactMap { _, type in type.vm.map { (type.name, $0) } }
        let runners = config.runners.filter { $0.provisioner.type == .github && Config.serves($0.name, only: only) }.map { ("runner \($0.name)", $0.vm) }
        let rows = types + runners
        guard let folder = rows.first?.1.runnerCacheFolder else {
            return []
        }
        let width = rows.map(\.0.count).max() ?? 0
        return ["Runner cache: \(folder)"] + rows.map { "  \(pad($0.0, width))  \($0.1.runnerCache.configText)" }
    }

    // The tool caches each runner type and runners entry takes, saying so when a list leaves out github, and for a
    // Linux one the Ubuntu image its VMs take or that they boot without, then each cache they take with its build limit
    // and what it gives jobs. A Linux type that takes no cache is left out.
    static func toolCacheLines(
        _ config: Config, only: [String] = [], guest: (Config.VM) -> GuestOS?, facts: (Config.VMSource) -> ImageFacts? = { _ in nil }
    ) -> [String] {
        let catalog = config.toolCacheCatalog
        let builtIn = Config.ToolCacheCatalog.builtIn
        let rows = toolCacheRows(config, only: only, guest: guest).map { ($0.name, $0.vm) }
        guard !rows.isEmpty else {
            return []
        }
        let width = rows.map(\.0.count).max() ?? 0
        var taken: [Config.ToolCache] = []
        let typeLines = rows.map { name, vm -> String in
            let names = vm.resolvedToolCaches.map(\.name)
            for cache in vm.resolvedToolCaches where !taken.contains(where: { $0.name == cache.name }) {
                taken.append(cache)
            }
            var line = "  \(pad(name, width))  \(names.isEmpty ? "none" : names.joined(separator: ", "))"
            if !catalog.builtInOff, !names.contains(builtIn) {
                line += "; leaves out github"
            }
            if guest(vm) == .linux {
                // A hand-made image is a macOS disk, so only a cache sand builds gives a Linux VM an image.
                if let platform = facts(vm.source)?.toolCacheImagePlatform(guest: .linux), vm.resolvedToolCaches.contains(where: { $0.image(for: platform) != nil }) {
                    line += "; \(platform.title) image"
                } else {
                    line += "; boots without them"
                }
            }
            return line
        }
        let cacheWidth = taken.map(\.name.count).max() ?? 0
        let cacheLines = taken.sorted { ($0.name == builtIn ? 0 : 1, $0.name) < ($1.name == builtIn ? 0 : 1, $1.name) }.map { cache -> String in
            var parts = [cache.builds ? "built by sand, buildTimeout \(cache.definition.buildTimeout ?? Config.ToolCacheCatalog.defaultBuildTimeout)" : "image \(cache.image)"]
            if let env = cache.definition.env, !env.isEmpty {
                parts.append("env \(env.keys.sorted().joined(separator: ", "))")
            }
            if let commands = cache.definition.commands, !commands.isEmpty {
                parts.append("commands \(commands.keys.sorted().joined(separator: ", "))")
            }
            return "  \(pad(cache.name, cacheWidth))  \(parts.joined(separator: "; "))"
        }
        return ["Tool caches: \(catalog.root)"] + typeLines + (cacheLines.isEmpty ? [] : ["Each tool cache:"] + cacheLines)
    }

    // Why each Linux type that takes a cache boots without them, from what boots of its image recorded.
    static func toolCacheNotes(_ config: Config, only: [String] = [], guest: (Config.VM) -> GuestOS?, facts: (Config.VMSource) -> ImageFacts?) -> [String] {
        toolCacheRows(config, only: only, guest: guest).compactMap { row in
            guard guest(row.vm) == .linux else {
                return nil
            }
            return ToolCachePlatform.linuxRefusal(facts(row.vm.source)).map { "\(row.label): \($0.reason(source: row.vm.source.resolvedSource, subject: "it boots"))" }
        }
    }

    // The served runner types and runners entries, with how their rows and notes name them; Linux ones only when they
    // take a cache.
    private static func toolCacheRows(_ config: Config, only: [String], guest: (Config.VM) -> GuestOS?) -> [(name: String, label: String, vm: Config.VM)] {
        let types = config.resolvedRunnerTypes.filter { Config.serves($0.name, only: only) }.compactMap { type in type.vm.map { (type.name, "runner type \(type.name)", $0) } }
        let runners = config.runners.filter { Config.serves($0.name, only: only) }.map { ("runner \($0.name)", "runner \($0.name)", $0.vm) }
        return (types + runners).filter { guest($0.2) != .linux || !$0.2.resolvedToolCaches.isEmpty }
    }

    private static func block(_ rows: [(route: RunnerRoute, targets: String)], memory: ((RunnerRoute) -> String)?) -> [String] {
        let nameWidth = rows.map(\.route.name.count).max() ?? 0
        let targetWidth = rows.map(\.targets.count).max() ?? 0
        let capWidth = rows.map { caps($0.route).count }.max() ?? 0
        let indent = String(repeating: " ", count: nameWidth + 4)
        return rows.flatMap { route, targets -> [String] in
            var first = "  \(pad(route.name, nameWidth))  \(pad(targets, targetWidth))  warm \(route.warm)  max \(caps(route))"
            if route.isOnDemand {
                first += String(repeating: " ", count: capWidth - caps(route).count) + "  idle \(route.idleTimeout)"
            }
            var second = route.labels.isEmpty ? [] : ["labels \(route.labels.joined(separator: ", "))"]
            if let memory {
                second.append("memory \(memory(route))")
            }
            return [first] + (second.isEmpty ? [] : ["\(indent)\(second.joined(separator: "; "))"])
        }
    }

    // One row per entry: its name, its runner type and how many VMs run the command, then each VM's memory.
    private static func scriptBlock(_ entries: [Config.ScriptEntry], memory: ((Config.ScriptEntry) -> String)?) -> [String] {
        let nameWidth = entries.map(\.name.count).max() ?? 0
        let typeWidth = entries.map(\.runnerType.count).max() ?? 0
        let indent = String(repeating: " ", count: nameWidth + 4)
        return entries.flatMap { entry in
            ["  \(pad(entry.name, nameWidth))  \(pad(entry.runnerType, typeWidth))  warm \(entry.resolvedWarm)"] + (memory.map { ["\(indent)memory \($0(entry))"] } ?? [])
        }
    }

    // One row per runner type with stopAfter, naming every warm loop that draws on its one shared count.
    private static func stopAfterBlock(_ config: Config, scripts: [Config.ScriptEntry], routes: [RunnerRoute]) -> [String] {
        let rows = config.resolvedRunnerTypes.enumerated().compactMap { index, type -> (name: String, text: String)? in
            guard let stopAfter = type.stopAfter else {
                return nil
            }
            let entries = scripts.filter { $0.resolvedWarm > 0 && config.scriptRunnerType($0) == index }.map(\.name)
            let warmRoutes = routes.compactMap { route -> String? in
                guard case let .runnerType(routeType, server, _) = route.source, routeType == index, route.warm > 0 else {
                    return nil
                }
                return "\(route.name) on \(config.github[server].resolvedName ?? "github[\(server)]")"
            }
            let users = entries + warmRoutes
            return users.isEmpty ? nil : (type.name, "\(stopAfter) runs, counted across \(users.joined(separator: ", "))")
        }
        let nameWidth = rows.map(\.name.count).max() ?? 0
        return rows.map { "  \(pad($0.name, nameWidth))  \($0.text)" }
    }

    private static func sharedTargetLines(_ config: Config, routes: [RunnerRoute]) -> [String] {
        let rows = config.sharedTargets(routes: routes).map { shared -> (place: String, text: String) in
            let host = URLComponents(string: shared.webURL)?.host ?? shared.webURL
            let name = { (index: Int) in config.github[index].resolvedName ?? "github[\(index)]" }
            let warm = shared.entries.filter { !shared.onDemand.contains($0) }.map(name)
            let text = if let booting = shared.onDemand.first {
                "\(name(booting)) boots VMs for its jobs; \(ConfigValidator.prose(warm)) \(warm.count == 1 ? "keeps" : "keep") warm runners only"
            } else {
                "no entry boots VMs for its jobs; \(ConfigValidator.prose(warm)) keep warm runners only"
            }
            return ("\(shared.target) on \(host)", text)
        }
        let width = rows.map(\.place.count).max() ?? 0
        return rows.map { "  \(pad($0.place, width))  \($0.text)" }
    }

    private static func caps(_ route: RunnerRoute) -> String {
        let caps = [route.maxRunners.map(String.init), route.typeMaxRunners.map { "type \($0)" }, route.serverMaxRunners.map { "server \($0)" }].compactMap { $0 }
        return caps.isEmpty ? "-" : caps.joined(separator: ", ")
    }

    private static func wrap(_ text: String, width: Int = 78) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ") {
            if !line.isEmpty, line.count + 1 + word.count > width {
                lines.append(line)
                line = ""
            }
            line += line.isEmpty ? String(word) : " \(word)"
        }
        return line.isEmpty ? lines : lines + [line]
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text.padding(toLength: max(width, text.count), withPad: " ", startingAt: 0)
    }

    private static func scriptRoute(_ runner: Config.RunnerConfig, index: Int) -> RunnerRoute {
        RunnerRoute(
            source: .runner(index),
            label: "runner \(runner.name)",
            name: runner.name,
            server: "",
            organizations: [],
            repositories: [],
            runnerGroup: nil,
            labels: [],
            guest: nil,
            warm: runner.resolvedWarm,
            maxRunners: runner.resolvedMaxRunners,
            typeMaxRunners: nil,
            serverMaxRunners: nil,
            idleTimeout: runner.idleTimeout ?? Config.defaultIdleTimeout
        )
    }
}

extension RunnerRoute {
    // Only organization runners join a group, so the group goes right after the organizations.
    var targetsText: String {
        var organizationsText = organizations.joined(separator: ", ")
        if let runnerGroup, !organizations.isEmpty {
            organizationsText += " (group \(runnerGroup))"
        }
        return ([organizationsText] + repositories).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
