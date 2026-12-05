import Foundation

extension ConfigValidator {
    func validateScriptEntries(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        var owners: [String: String] = [:]
        for type in config.runnerTypes {
            owners[type.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = "runnerType \(type.name)"
        }
        for runner in config.runners {
            let name = runner.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            owners[name] = owners[name] ?? "runner \(runner.name)"
        }
        let localSources = Self.localSourceNames(config.runners.map(\.vm) + types.compactMap(\.vm))
        let knownTypes = Self.list(config.runnerTypes.map(\.name))
        for (index, entry) in config.script.enumerated() {
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? "script[\(index)]" : "script \(name)"
            var entryIssues: [ConfigValidationIssue] = []
            func error(_ message: String) {
                entryIssues.append(.init(severity: .error, message: message))
            }
            if name.isEmpty {
                error("name must not be empty.")
            } else {
                if name.contains(where: { !($0.isASCII && ($0.isLetter || $0.isNumber)) && !"-_.".contains($0) }) {
                    error("name may only contain letters, digits, '-', '_' and '.', since it becomes part of VM names.")
                }
                if let owner = owners[name.lowercased()] {
                    error("name is also used by \(owner); names must be unique across script entries, runnerTypes and runners, ignoring case, so that --only names one of them.")
                } else {
                    owners[name.lowercased()] = label
                }
                if localSources.contains(name.lowercased()) {
                    error("name must differ from every local vm.source.name.")
                }
            }
            let typeName = entry.runnerType.trimmingCharacters(in: .whitespacesAndNewlines)
            if typeName.isEmpty {
                error("runnerType is required.")
            } else if let typeIndex = config.scriptRunnerType(entry) {
                if types[typeIndex].vm == nil {
                    error("runner type '\(typeName)' has no vm.source, here or in defaults.vm, so it has no VM to boot.")
                }
            } else {
                error("runnerType: unknown runner type '\(typeName)'; known: \(knownTypes).")
            }
            if entry.run.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("run must not be empty.")
            }
            if let drain = entry.drain, drain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("drain must not be empty when provided.")
            }
            if entry.resolvedWarm < 0 {
                error("warm must be 0 or more.")
            } else if entry.resolvedWarm == 0 {
                entryIssues.append(.init(severity: .warning, message: "warm is 0, so this entry keeps no VM running."))
            }
            for secretName in entry.secretNames {
                validateSecret(secretName, entry.secrets[secretName] ?? .init(), issues: &entryIssues)
            }
            issues.append(contentsOf: entryIssues.map { $0.labelled(label) })
        }
        issues.append(contentsOf: validateScriptVMNames(config, types: types))
        return issues
    }

    static func isEnvironmentName(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter || first == "_" else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private func validateSecret(_ name: String, _ secret: Config.ScriptSecret, issues: inout [ConfigValidationIssue]) {
        func error(_ message: String) {
            issues.append(.init(severity: .error, message: message))
        }
        let key = "secrets.\(name)"
        if !Self.isEnvironmentName(name) {
            error("\(key): the name must be an environment variable name, letters, digits and '_', not starting with a digit.")
        } else if name.uppercased().hasPrefix("SAND_") {
            error("\(key): names starting with SAND_ are sand's own.")
        }
        switch (secret.path, secret.command) {
        case (.some, .some):
            error("\(key) sets both path and command; set exactly one.")
        case (nil, nil):
            error("\(key) needs one of path or command.")
        case let (path?, nil):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                error("\(key).path must not be empty.")
            } else if let problem = Self.secretFileProblem(trimmed, name: name) {
                error(problem)
            } else {
                validatePrivateKeyPermissions(trimmed, key: "\(key).path", issues: &issues)
            }
        case let (nil, command?):
            if command.isEmpty {
                error("\(key).command must not be empty.")
            } else if command[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error("\(key).command[0] (the program) must not be empty.")
            }
        }
    }

    // A script entry's VMs are <name>-1 to <name>-<warm>, and a runners entry's VM or a local source with such a
    // name would be deleted before a clone. Checked whatever warm is, since warm can change on a reload.
    private func validateScriptVMNames(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        var names: [(name: String, owner: String)] = config.runners.map { ($0.name, "runner \($0.name)") }
        for (name, vm) in config.runners.map({ ($0.name, $0.vm) }) + types.compactMap({ type in type.vm.map { (type.name, $0) } }) {
            if vm.source.type == .local, let source = vm.source.name {
                names.append((source, "the local vm.source.name of \(name)"))
            }
        }
        var issues: [ConfigValidationIssue] = []
        for entry in config.script {
            let prefix = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty else {
                continue
            }
            let stem = "\(prefix.lowercased())-"
            for (name, owner) in names {
                let lowered = name.lowercased()
                guard lowered.hasPrefix(stem) else {
                    continue
                }
                let suffix = lowered.dropFirst(stem.count)
                if !suffix.isEmpty, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) {
                    issues.append(.init(
                        severity: .error,
                        message: "\(owner) is named '\(name)', which could clash with the VMs of script \(prefix) (\(prefix)-<n>); rename one of them."
                    ))
                }
            }
        }
        return issues
    }

    // stopAfter counts the warm VMs of a type, so a type that boots on demand anywhere cannot have it.
    func validateTypeStopAfter(_ config: Config, routes: [RunnerRoute]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        for (index, type) in config.runnerTypes.enumerated() {
            guard let stopAfter = type.stopAfter else {
                continue
            }
            let name = type.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? "runnerTypes[\(index)]" : "runnerType \(name)"
            var typeIssues: [ConfigValidationIssue] = []
            if stopAfter <= 0 {
                typeIssues.append(.init(severity: .error, message: "stopAfter must be greater than 0."))
            }
            let typeRoutes = routes.filter { if case .runnerType(index, _, _) = $0.source { return true } else { return false } }
            var servers: [Int] = []
            for route in typeRoutes where route.isOnDemand {
                if case let .runnerType(_, server, _) = route.source, !servers.contains(server) {
                    servers.append(server)
                }
            }
            for server in servers {
                typeIssues.append(.init(
                    severity: .error,
                    message: "stopAfter cannot be combined with on-demand VMs, but \(config.githubLabel(server)) boots this type on demand; leave it out of that entry's offers, or give each overrides line for it a maxRunners equal to its warm."
                ))
            }
            let warmScript = config.script.contains { config.scriptRunnerType($0) == index && $0.resolvedWarm > 0 }
            if !warmScript, !typeRoutes.contains(where: { $0.warm > 0 }) {
                typeIssues.append(.init(severity: .warning, message: "stopAfter has no effect, since no script entry or route keeps a VM of this type warm."))
            }
            issues.append(contentsOf: typeIssues.map { $0.labelled(label) })
        }
        return issues
    }
}
