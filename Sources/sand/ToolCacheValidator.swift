import Foundation

extension ConfigValidator {
    static let toolCacheNameLimit = 32
    static let buildTimeoutRange = ConfigDuration(seconds: 600)...ConfigDuration(seconds: 21_600)

    // One entry per runner type and github runners entry: its label in messages, its VM and who its runners serve.
    private struct ToolCacheTaker {
        let label: String
        let vm: Config.VM
        let readers: [String]
    }

    func validateToolCaches(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ConfigValidationIssue] {
        let catalog = config.toolCacheCatalog
        var issues = Self.toolCacheHostIssues(config)
        var lowered: [String: String] = [:]
        for name in config.toolCaches.entries.keys.sorted() {
            if let other = lowered[name.lowercased()] {
                issues.append(.init(severity: .error, message: "toolCaches.\(other) and toolCaches.\(name) differ only in case; cache names must be unique ignoring case, because each names a volume and macOS volume names ignore case"))
            } else {
                lowered[name.lowercased()] = name
            }
            issues += validateToolCacheEntry(name, config.toolCaches.entries[name] ?? .empty)
        }
        issues += Self.sharedImageIssues(catalog)
        let takers = toolCacheTakers(config, types: types)
        for taker in takers {
            issues += validateVMToolCaches(taker, catalog: catalog)
        }
        issues += toolCacheUseIssues(config, takers: takers)
        return issues
    }

    static func toolCacheHostIssues(_ config: Config) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        if let tools = config.host?.caches?.tools {
            let folder = tools.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDirectory: ObjCBool = false
            if folder.isEmpty {
                issues.append(.init(severity: .error, message: "host.caches.tools must not be empty."))
            } else if folder.contains(":") {
                issues.append(.init(severity: .error, message: "host.caches.tools must not contain ':', which Tart reads as the start of disk options: \(folder)."))
            } else if FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), !isDirectory.boolValue {
                issues.append(.init(severity: .error, message: "host.caches.tools must be a directory: \(folder)."))
            }
        }
        if let path = config.host?.caches?.dotComTokenPath, path.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(.init(severity: .error, message: "host.caches.dotComTokenPath must not be empty when set."))
        }
        return issues
    }

    // A guest mounts each cache's volume by the cache's name, and what an image showed in a guest is kept per image file,
    // so two caches on one file would answer for each other. macOS volumes usually ignore case, so paths do too.
    static func sharedImageIssues(_ catalog: Config.ToolCacheCatalog) -> [ConfigValidationIssue] {
        var owner: [String: String] = [:]
        var issues: [ConfigValidationIssue] = []
        for name in catalog.definedNames {
            guard let image = catalog.resolve(name)?.image, !image.trimmingCharacters(in: .whitespaces).isEmpty else {
                continue
            }
            let key = URL(fileURLWithPath: (image as NSString).standardizingPath).resolvingSymlinksInPath().path.lowercased()
            if let first = owner[key] {
                guard first.lowercased() != name.lowercased() else {
                    continue
                }
                issues.append(.init(severity: .error, message: "toolCaches.\(first) and toolCaches.\(name) use the same image \(image); each cache needs an image of its own, because a guest finds a cache's volume by the cache's name"))
            } else {
                owner[key] = name
            }
        }
        return issues
    }

    static func isValidToolCacheName(_ name: String) -> Bool {
        guard name.count <= toolCacheNameLimit, let first = name.first, first.isASCII, first.isLetter else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func validateToolCacheEntry(_ name: String, _ entry: Config.ToolCacheEntry) -> [ConfigValidationIssue] {
        let builtIn = Config.ToolCacheCatalog.builtIn
        let label = "toolCaches.\(name)"
        var issues: [ConfigValidationIssue] = []
        func error(_ message: String) {
            issues.append(.init(severity: .error, message: message))
        }
        if !Self.isValidToolCacheName(name) {
            error("\(label): a cache name starts with a letter, holds only letters, digits and -, and has at most \(Self.toolCacheNameLimit) characters")
        } else if name != builtIn, name.lowercased() == builtIn {
            error("\(label): github is the built-in cache's name; write it in lower case")
        }
        switch entry {
        case .on:
            error(name == builtIn ? "toolCaches.github: true is not needed; leave github out or write github: {}" : "\(label): true is not a cache; write what \(name) holds, such as tools.add, steps or image")
        case .off:
            if name != builtIn {
                error("\(label): false is only for github; delete the entry to remove \(name)")
            }
        case .empty:
            if name != builtIn {
                error("\(label) holds nothing")
            }
        case .defined(let definition):
            issues += validateToolCacheDefinition(name, definition)
        }
        return issues
    }

    private func validateToolCacheDefinition(_ name: String, _ definition: Config.ToolCacheDefinition) -> [ConfigValidationIssue] {
        let builtIn = name == Config.ToolCacheCatalog.builtIn
        let label = "toolCaches.\(name)"
        var issues: [ConfigValidationIssue] = []
        func error(_ message: String) {
            issues.append(.init(severity: .error, message: message))
        }
        var from: ToolCacheBuildSpec.Defaults = builtIn ? .github : .none
        if let text = definition.from {
            if let parsed = ToolCacheBuildSpec.Defaults(text) {
                from = parsed
                if builtIn, parsed == .none {
                    error("toolCaches.github: from: none would empty the built-in; write github: false to turn it off")
                }
            } else {
                error("\(label).from must be github, none, or github@ followed by 7 to 40 lowercase hex characters of an actions/runner-images commit, not '\(text)'.")
            }
        }
        if let image = definition.image {
            issues += Self.imageIssues(label: label, image: image)
            let keys = definition.builderKeysSet
            if !keys.isEmpty {
                error("\(label).image is a hand-made image that sand never builds, so \(Self.prose(keys.map { "\(label).\($0)" })) would never be read; remove \(keys.count == 1 ? "it" : "them"), or remove image")
            }
        }
        for (list, lists) in [("add", definition.tools?.add), ("remove", definition.tools?.remove)] {
            for key in (lists ?? [:]).keys.sorted() {
                let prefix = "\(label).tools.\(list).\(key)"
                guard ToolCacheBuildSpec.Tool.named(key) != nil else {
                    let known = ToolCacheBuildSpec.Tool.allCases.map(\.rawValue).sorted().joined(separator: ", ")
                    error(key.lowercased() == "java"
                        ? "\(prefix): GitHub publishes no tool cache build of Java; fill a cache with actions/setup-java under steps instead. The tools are \(known)."
                        : "\(prefix) is not a tool sand caches; the tools are \(known).")
                    continue
                }
                for pattern in lists?[key] ?? [] {
                    if let problem = VersionPattern.problem(pattern.trimmingCharacters(in: .whitespaces)) {
                        error("\(prefix): the version pattern '\(pattern)' \(problem); write it as GitHub's toolset files do, such as 3.12.*.")
                    }
                }
            }
        }
        for action in definition.actions?.add ?? [] where ToolCacheBuildSpec.ActionRef(action) == nil {
            error("\(label).actions.add: '\(action)' is not owner/repo@ref or owner/repo/path@ref.")
        }
        for repository in definition.actions?.remove ?? [] where !ToolCacheBuildSpec.ActionRef.isRepository(repository) {
            error("\(label).actions.remove: '\(repository)' is not owner/repo.")
        }
        if from == .none, definition.image == nil {
            for key in ["tools", "actions"] where key == "tools" ? definition.tools?.remove != nil : definition.actions?.remove != nil {
                error("\(label).\(key).remove removes from an empty list: \(name) starts empty, so list only what it holds in \(key).add")
            }
        }
        for (index, step) in (definition.steps ?? []).enumerated() {
            issues += Self.stepIssues(cache: name, number: index + 1, step: step)
        }
        if let refresh = definition.refresh {
            if refresh.trimmingCharacters(in: .whitespaces) == "always" {
                error("\(label).refresh: always would rebuild the image on every start of sand; use an interval such as 7d, or never.")
            } else if ToolCacheBuildSpec.Refresh(refresh) == nil {
                error("\(label).refresh must be an interval or never, not '\(refresh)'. An interval is \(ConfigDuration.acceptedForms)")
            }
        }
        if let timeout = definition.buildTimeout, !(ConfigDuration(timeout).map(Self.buildTimeoutRange.contains) ?? false) {
            error("\(label).buildTimeout must be from 10m to 6h; a build always has a limit, because it holds a place a job may need")
        }
        let holds = definition.image != nil || from != .none || !(definition.tools?.add ?? [:]).values.allSatisfy(\.isEmpty)
            || !(definition.actions?.add ?? []).isEmpty || !(definition.steps ?? []).isEmpty
            || !(definition.script ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !builtIn, !holds {
            error("\(label) holds nothing")
        }
        for variable in (definition.env ?? [:]).keys.sorted() {
            if let issue = ToolCacheEnvNames.nameIssue(cache: name, name: variable) {
                issues.append(issue)
            }
            if let issue = ToolCacheEnvNames.valueIssue(cache: name, name: variable, value: definition.env?[variable] ?? "") {
                issues.append(issue)
            }
        }
        issues += ToolCacheEnvNames.commandIssues(cache: name, commands: definition.commands ?? [:])
        return issues
    }

    private static func imageIssues(label: String, image: String) -> [ConfigValidationIssue] {
        guard !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [.init(severity: .error, message: "\(label).image must not be empty.")]
        }
        var issues: [ConfigValidationIssue] = []
        if image.contains(":") {
            issues.append(.init(severity: .error, message: "\(label).image must not contain ':', which Tart reads as the start of disk options: \(image)."))
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: image, isDirectory: &isDirectory), isDirectory.boolValue {
            issues.append(.init(severity: .error, message: "\(label).image must be a disk image file, not a directory: \(image)."))
        }
        if let suffix = ToolCacheFiles.reservedSuffix(of: image) {
            issues.append(.init(severity: .error, message: "\(label).image must not contain '\(suffix)', which sand uses for the files it keeps next to the image: \(image)."))
        }
        return issues
    }

    // sand runs only JavaScript actions from a repository in a build, evaluates no expressions, and gives a build no
    // credentials. A credential's value is never repeated in a message.
    private static func stepIssues(cache: String, number: Int, step: Config.ToolCacheDefinition.Step) -> [ConfigValidationIssue] {
        let label = "toolCaches.\(cache)"
        let prefix = "\(label) step \(number):"
        let uses = step.uses.trimmingCharacters(in: .whitespaces)
        var messages: [String] = []
        if uses.hasPrefix("./") {
            messages.append("\(prefix) \(uses) is a local action; a cache build has no checkout of a repository, so name it as owner/repo@ref")
        } else if uses.hasPrefix("docker://") {
            messages.append("\(prefix) \(uses) is a container action; sand runs no containers in a cache build")
        } else if ToolCacheBuildSpec.ActionRef(uses) == nil {
            messages.append("\(prefix) '\(uses)' is not owner/repo@ref or owner/repo/path@ref")
        }
        for input in (step.with ?? [:]).keys.sorted() where step.with?[input]?.contains("${{") == true {
            messages.append("\(prefix) \(uses) input \(input) holds an expression, and sand evaluates no expressions in a cache build; write the value itself")
        }
        messages += ToolCacheStepInputRules.issues(cache: cache, number: number, uses: uses, with: step.with ?? [:])
        return messages.map { .init(severity: .error, message: $0) }
    }

    private func toolCacheTakers(_ config: Config, types: [Config.ResolvedRunnerType]) -> [ToolCacheTaker] {
        var takers: [ToolCacheTaker] = []
        for (index, type) in types.enumerated() {
            guard let vm = type.vm else {
                continue
            }
            var readers: [String] = []
            for server in config.github where config.offeredTypeIndices(server).contains(index) {
                let host = Config.githubHostName(serverUrl: server.serverUrl) ?? "github.com"
                let owners = server.organizations + server.repositories.compactMap { $0.split(separator: "/").first.map(String.init) }
                readers += owners.map { "\($0) on \(host)" }
            }
            takers.append(ToolCacheTaker(label: "runner type \(type.name)", vm: vm, readers: readers))
        }
        for runner in config.runners {
            var readers: [String] = []
            if runner.provisioner.type == .github, let github = runner.provisioner.github {
                readers.append("\(github.organization) on \(Config.githubHostName(serverUrl: github.serverUrl) ?? "github.com")")
            }
            takers.append(ToolCacheTaker(label: "runner \(runner.name)", vm: runner.vm, readers: readers))
        }
        return takers
    }

    private func validateVMToolCaches(_ taker: ToolCacheTaker, catalog: Config.ToolCacheCatalog) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let builtIn = Config.ToolCacheCatalog.builtIn
        if let written = taker.vm.toolCaches {
            if written.count > Config.ToolCacheCatalog.maxPerVM {
                issues.append(.init(severity: .error, message: "\(taker.label): vm.toolCaches lists \(written.count) caches; at most \(Config.ToolCacheCatalog.maxPerVM) are allowed"))
            }
            var seen = Set<String>()
            for name in written {
                if !seen.insert(name).inserted {
                    issues.append(.init(severity: .error, message: "\(taker.label): vm.toolCaches lists \(name) more than once"))
                } else if name == builtIn, catalog.builtInOff {
                    issues.append(.init(severity: .error, message: "\(taker.label) lists github, which toolCaches.github turns off"))
                } else if name != builtIn, catalog.entries[name] == nil {
                    let known = catalog.definedNames
                    issues.append(.init(severity: .error, message: "\(taker.label): vm.toolCaches names \(name), which toolCaches does not define; \(known.isEmpty ? "it defines none" : "known: \(Self.list(known))")."))
                }
            }
        }
        let caches = taker.vm.resolvedToolCaches
        let holdingList = caches.filter { $0.builds && ($0.definition.from.flatMap(ToolCacheBuildSpec.Defaults.init) ?? ($0.name == builtIn ? .github : .none)) != .none }
        if holdingList.count > 1 {
            issues.append(.init(severity: .warning, message: "\(taker.label) takes toolCaches \(Self.prose(holdingList.map(\.name))), which all hold GitHub's list; only the first one's copies are linked."))
        }
        // Command names are compared ignoring case, because the folder their links go into on macOS ignores case.
        for (kind, values) in [("command", { (cache: Config.ToolCache) in cache.definition.commands ?? [:] }), ("variable", { $0.definition.env ?? [:] })] {
            var first: [String: String] = [:]
            for cache in caches {
                for name in values(cache).keys.sorted() {
                    let key = kind == "command" ? name.lowercased() : name
                    guard let earlier = first[key] else {
                        first[key] = cache.name
                        continue
                    }
                    guard earlier != cache.name else {
                        continue
                    }
                    let message = kind == "command"
                        ? "\(taker.label): the command \(name) is in the commands of \(earlier) and \(cache.name); the first listed wins"
                        : "\(taker.label): \(name) is set by the env of \(earlier) and \(cache.name); the first listed wins"
                    issues.append(.init(severity: .warning, message: message))
                }
            }
        }
        return issues
    }

    // Said per written cache: one no runner type takes, a hand-made image that is missing or that Linux types take, a
    // script that both macOS and Linux builders would run, and private actions that runners of several owners would
    // clone.
    private func toolCacheUseIssues(_ config: Config, takers: [ToolCacheTaker]) -> [ConfigValidationIssue] {
        var issues: [ConfigValidationIssue] = []
        let catalog = config.toolCacheCatalog
        for name in catalog.definedNames where config.toolCaches.entries[name] != nil {
            guard let cache = catalog.resolve(name) else {
                continue
            }
            let users = takers.filter { $0.vm.resolvedToolCaches.contains { $0.name == name } }
            let macOS = users.filter { guest(for: $0.vm) != .linux }
            let linux = users.filter { guest(for: $0.vm) == .linux }
            if users.isEmpty {
                issues.append(.init(severity: .warning, message: cache.builds
                    ? "toolCaches.\(name) is used by no macOS runner type; sand never builds it."
                    : "toolCaches.\(name) is taken by no runner type, so no VM clones its image."))
                continue
            }
            if !cache.builds, !linux.isEmpty {
                issues.append(.init(severity: .warning, message: "toolCaches.\(name).image is a macOS disk, so \(Self.prose(linux.map(\.label))) \(linux.count == 1 ? "boots" : "boot") without it; a Linux type takes only a cache sand builds."))
            }
            if !cache.builds, !macOS.isEmpty, !cache.image.contains(":"), !FileManager.default.fileExists(atPath: cache.image) {
                issues.append(.init(severity: .warning, message: "toolCaches.\(name).image \(cache.image) does not exist yet; macOS VMs boot without the tool cache until it does."))
            }
            if cache.builds, !macOS.isEmpty, !linux.isEmpty, !(cache.definition.script ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(severity: .warning, message: "toolCaches.\(name).script runs in a macOS builder and in an Ubuntu builder, since both macOS and Linux runner types take the cache; make it work on both, reading SAND_TOOL_CACHE_PLATFORM, or give each a cache of its own."))
            }
            var readers: [String] = []
            for reader in users.flatMap(\.readers) where !readers.contains(reader.lowercased()) {
                readers.append(reader.lowercased())
            }
            if cache.builds, !(cache.definition.actions?.add ?? []).isEmpty, readers.count > 1 {
                issues.append(.init(severity: .warning, message: "toolCaches.\(name).actions.add puts actions on its image, which the runners of \(Self.prose(readers)) all clone; every job of every runner whose VMs take this cache can read them, so give runners that must not share private actions a cache of their own."))
            }
        }
        return issues
    }
}
