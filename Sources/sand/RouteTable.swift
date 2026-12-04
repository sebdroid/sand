import Foundation

// What sand validate prints after the issues: every route grouped by server, two lines each,
// so a row stays readable in an 80-column terminal.
enum RouteTable {
    static func shown(for config: Config) -> Bool {
        !config.runnerTypes.isEmpty || config.runners.contains { $0.warm != nil || $0.maxRunners != nil || $0.idleTimeout != nil }
    }

    static func lines(_ config: Config, routes: [RunnerRoute], only: [String] = []) -> [String] {
        let served = routes.filter { Config.serves($0.name, only: only) }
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
            if let appId = server.appId {
                header += ", app \(appId)"
            }
            header += ", polls every \(config.pollInterval(for: server))"
            lines += ["", header] + block(rows.map { ($0, $0.targetsText) })
        }
        let runners = config.runners.enumerated().filter { Config.serves($0.element.name, only: only) }
        if !runners.isEmpty {
            let rows = runners.map { index, runner -> (RunnerRoute, String) in
                if let route = served.first(where: { $0.source == .runner(index) }) {
                    return (route, "\(route.targetsText) on \(route.server)")
                }
                return (scriptRoute(runner, index: index), "script")
            }
            lines += ["", "runners"] + block(rows)
        }
        let unknown = ConfigValidator.unique(served.filter { route in
            if case .runnerType = route.source { return route.guest == nil } else { return false }
        }.map(\.name))
        if !unknown.isEmpty {
            lines += [""] + wrap("sand cannot tell the guest of \(ConfigValidator.list(unknown)) yet, so it counts \(unknown.count == 1 ? "it" : "them") as macOS. Set vm.guest or pull the image to be sure.")
        }
        return lines.isEmpty ? [] : ["Routes:"] + lines
    }

    private static func block(_ rows: [(route: RunnerRoute, targets: String)]) -> [String] {
        let nameWidth = rows.map(\.route.name.count).max() ?? 0
        let targetWidth = rows.map(\.targets.count).max() ?? 0
        let capWidth = rows.map { caps($0.route).count }.max() ?? 0
        let indent = String(repeating: " ", count: nameWidth + 4)
        return rows.flatMap { route, targets -> [String] in
            var first = "  \(pad(route.name, nameWidth))  \(pad(targets, targetWidth))  warm \(route.warm)  max \(caps(route))"
            if route.isOnDemand {
                first += String(repeating: " ", count: capWidth - caps(route).count) + "  idle \(route.idleTimeout)"
            }
            return route.labels.isEmpty ? [first] : [first, "\(indent)labels \(route.labels.joined(separator: ", "))"]
        }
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
