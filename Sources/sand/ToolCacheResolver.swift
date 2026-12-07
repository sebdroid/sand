import Foundation

// Everything a build installs, resolved on the host from GitHub's data before any VM boots.
struct ToolCachePlan: Sendable, Equatable {
    struct Defaults: Codable, Sendable, Equatable {
        var value: String
        var repository: String?
        var commit: String?
        var commitDate: Date?
    }

    struct Tool: Codable, Sendable, Equatable {
        var tool: ToolCacheBuildSpec.Tool
        var version: String
        var pattern: String
        var from: String
        var url: String
        // sha256 hex published beside the file, which only ruby-builder has.
        var digest: String?
        var bytes: Int64?
        // The oldest macOS the build runs on, once read from its binary.
        var minimumOS: String? = nil
        var calledForBy: [Int] = []

        var fileName: String {
            URL(string: url)?.lastPathComponent ?? "\(tool.rawValue)-\(version).tar.gz"
        }
    }

    struct Removed: Codable, Sendable, Equatable {
        var tool: ToolCacheBuildSpec.Tool
        var version: String
        var by: String
    }

    struct Skipped: Codable, Sendable, Equatable {
        var what: String
        var reason: String
        // Kept for a version no served macOS can run, so a later resolve need not read its binary again.
        var minimumOS: String? = nil
    }

    struct Release: Codable, Sendable, Equatable {
        var tag: String
        var url: String
        var digest: String?
        var bytes: Int64?
    }

    // A setup action of the cache's steps, resolved to the commit the build runs.
    struct Step: Codable, Sendable, Equatable {
        var number: Int
        var uses: String
        var folder: String
        var path: String?
        var sha: String
        var host: String
        var url: String
    }

    struct AddedAction: Codable, Sendable, Equatable {
        var action: String
        var folder: String
        var sha: String
        // The API root it was read from, whose token the tarball download needs again.
        var host: String
        var url: String
    }

    var defaults: Defaults
    var tools: [Tool]
    var removed: [Removed]
    var skipped: [Skipped]
    var release: Release?
    var actionsRemove: [String]
    var added: [AddedAction]
    var skippedActions: [Skipped]
    var steps: [Step] = []
    var fingerprint: String
    var platform: ToolCachePlatform = .macOS
    // The served macOS majors the union is worked out for, and the toolset file each one's plan came from.
    var majors: [Int] = []
    var toolsets: [Int: String] = [:]
    // An Ubuntu image's one toolset file.
    var toolset: String? = nil
    // What steps or a script build needs the macOS it was built on, so for a cache with either a new base major
    // rebuilds.
    var baseMajor: Int? = nil

    // What a refresh check compares: when it matches the lock file, a new build would install the same files. A
    // version left out because no served macOS runs it installs nothing, so it is not part of it.
    var contentKey: String {
        struct Key: Encodable {
            let fingerprint: String
            let tools: [String]
            let release: String?
            let added: [String]
            let skipped: [String]
            let toolsets: [String]
            let baseMajor: Int?
            let steps: [String]?
        }
        let key = Key(
            fingerprint: fingerprint,
            tools: tools.map { "\($0.tool.rawValue) \($0.version) \($0.url) \($0.digest ?? "-")" }.sorted(),
            release: release.map { "\($0.tag) \($0.url) \($0.digest ?? "-")" },
            added: added.map { "\($0.action) \($0.sha)" }.sorted(),
            skipped: (skipped.filter { $0.minimumOS == nil } + skippedActions).map { "\($0.what): \($0.reason)" }.sorted(),
            toolsets: Set(toolsets.values).union(toolset.map { [$0] } ?? []).sorted(),
            baseMajor: baseMajor,
            steps: steps.isEmpty ? nil : steps.map { "\($0.number) \($0.uses) \($0.sha)" }
        )
        return ToolCacheBuildSpec.sha256Hex(ToolCacheBuildSpec.canonicalJSON(key))
    }

    // One line for the log and sand doctor, such as "Python 3.11.9, 3.12.10; Node 24.23.0".
    var toolSummary: String {
        let groups = ToolCacheBuildSpec.Tool.allCases.compactMap { tool -> String? in
            let versions = tools.filter { $0.tool == tool }.map(\.version)
            return versions.isEmpty ? nil : "\(tool.title) \(versions.joined(separator: ", "))"
        }
        return groups.isEmpty ? "no tools" : groups.joined(separator: "; ")
    }

    static func minimumKey(_ tool: ToolCacheBuildSpec.Tool, _ version: String) -> String {
        "\(tool.rawValue) \(version)"
    }

    // Sets each version's minimum from what is known, and moves a version no served major can run to the skips.
    // Returns a line for each version it moved. A version whose minimum is not known yet stays.
    mutating func applyMinimums(_ known: [String: String]) -> [String] {
        for index in tools.indices {
            let tool = tools[index]
            tools[index].minimumOS = tool.tool == .python ? MachOMinimum.python(tool.version) : known[Self.minimumKey(tool.tool, tool.version)] ?? tool.minimumOS
        }
        guard let newest = majors.max() else {
            return []
        }
        var lines: [String] = []
        tools.removeAll { tool in
            guard let minimum = tool.minimumOS, let needed = MachOMinimum.parts(minimum).first else {
                return false
            }
            let callers = tool.calledForBy.isEmpty ? majors : tool.calledForBy
            guard !callers.contains(where: { $0 >= needed }), let caller = callers.max() else {
                return false
            }
            let reason = caller == newest
                ? "needs macOS \(minimum), and the newest macOS served here is \(newest)"
                : "needs macOS \(minimum), and the newest macOS served here that calls for it is \(caller)"
            skipped.append(.init(what: "\(tool.tool.title) \(tool.version)", reason: reason, minimumOS: minimum))
            lines.append("\(tool.tool.rawValue) \(tool.version) \(reason)")
            return true
        }
        for index in tools.indices {
            if let needed = tools[index].minimumOS.flatMap({ MachOMinimum.parts($0).first }) {
                tools[index].calledForBy.removeAll { $0 < needed }
            }
        }
        return lines
    }

    // What changed against the last build, for the line that says why a refresh is due.
    func changes(since lock: ToolCacheLock) -> [String] {
        var lines: [String] = []
        for tool in ToolCacheBuildSpec.Tool.allCases {
            let old = lock.tools.filter { $0.tool == tool }.map(\.version)
            let new = tools.filter { $0.tool == tool }.map(\.version)
            for version in new where !old.contains(version) {
                let replaced = old.first { o in !new.contains(o) && o.split(separator: ".").prefix(2) == version.split(separator: ".").prefix(2) }
                lines.append(replaced.map { "\(tool.title) \($0) -> \(version)" } ?? "\(tool.title) \(version) added")
            }
            for version in old where !new.contains(version) && !lines.contains(where: { $0.hasPrefix("\(tool.title) \(version) ->") }) {
                lines.append("\(tool.title) \(version) dropped")
            }
        }
        if release?.tag != lock.actions.release?.tag {
            lines.append("action archives \(lock.actions.release?.tag ?? "none") -> \(release?.tag ?? "none")")
        }
        for action in added where !lock.actions.added.contains(where: { $0.action == action.action && $0.sha == action.sha }) {
            lines.append("\(action.action) at \(action.sha.prefix(7))")
        }
        for step in steps where !(lock.steps ?? []).contains(where: { $0.uses == step.uses && $0.sha == step.sha }) {
            lines.append("step \(step.number) \(step.uses) at \(step.sha.prefix(7))")
        }
        return lines
    }
}

// A GitHub host whose runners use the image, tried for actions.add before github.com.
struct ToolCacheActionHost: Sendable {
    let apiRoot: String
    let label: String
    let token: @Sendable () async throws -> String?
}

enum ToolCacheResolveError: LocalizedError, Equatable {
    case notFound(String)
    case unusable(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let what), .unusable(let what):
            return what
        }
    }
}

struct ToolCacheResolver: Sendable {
    static let runnerImages = "actions/runner-images"
    static let dotComAPI = "https://api.github.com"
    static let rubyPages = 5
    static let releasePages = 5

    let fetcher: ToolCacheFetcher
    var actionHosts: [ToolCacheActionHost] = []
    var dotComToken: String? = nil
    var log: @Sendable (LogLevel, String) -> Void = { _, _ in }

    private var apiToken: String? {
        dotComToken
    }

    // For macOS, one plan per served macOS major, from that major's toolset and the same manifests for tools.add,
    // joined into the union one image holds. Without majors, the newest toolset alone, as when nothing is known of the
    // guests. minimums are what earlier builds read from the binaries, so a version none of the majors can run is a
    // skip. An Ubuntu image has one plan, from its version's toolset and the manifests' files for that version.
    func resolve(_ spec: ToolCacheBuildSpec, majors: [Int] = [], minimums: [String: String] = [:]) async throws -> ToolCachePlan {
        let platform = spec.platform
        var plan = ToolCachePlan(
            defaults: .init(value: spec.defaults.text),
            tools: [],
            removed: [],
            skipped: [],
            release: nil,
            actionsRemove: spec.actionsRemove,
            added: [],
            skippedActions: [],
            fingerprint: spec.fingerprint
        )
        plan.platform = platform
        plan.majors = platform == .macOS ? Array(Set(majors)).sorted() : []
        if spec.hasStepsOrScript {
            plan.baseMajor = spec.buildsOnNewest ? plan.majors.last : plan.majors.first
        }
        let groups: [Int?] = plan.majors.isEmpty ? [nil] : plan.majors
        var patterns: [Int?: [ToolCacheBuildSpec.Tool: [(pattern: String, from: String)]]] = [:]
        var manifests: [ToolCacheBuildSpec.Tool: URL] = [:]
        var commitDate: Date?
        if spec.defaults != .none {
            let toolsets = try await githubToolsets(spec.defaults, platform: platform, majors: plan.majors)
            plan.defaults = toolsets.defaults
            plan.toolsets = toolsets.files
            plan.toolset = toolsets.file
            commitDate = toolsets.defaults.commitDate
            for group in groups {
                for entry in toolsets.entries[group] ?? [] {
                    patterns[group, default: [:]][entry.tool, default: []] += entry.patterns.map { ($0, "defaults") }
                    if let url = entry.manifest {
                        manifests[entry.tool] = url
                    }
                }
            }
        }
        for group in groups {
            for (tool, list) in spec.add {
                patterns[group, default: [:]][tool, default: []] += list.map { ($0, "add") }
            }
        }
        var rubyReleases: [RubyRelease]?
        var manifestEntries: [ToolCacheBuildSpec.Tool: [ManifestEntry]] = [:]
        var picks: [String: ToolCachePlan.Tool?] = [:]
        for group in groups {
            for tool in ToolCacheBuildSpec.Tool.allCases {
                guard let wanted = patterns[group]?[tool], !wanted.isEmpty else {
                    continue
                }
                for item in wanted {
                    let pickKey = "\(tool.rawValue) \(item.pattern) \(item.from)"
                    if picks[pickKey] == nil {
                        if tool == .ruby {
                            if rubyReleases == nil {
                                let all = groups.flatMap { patterns[$0]?[.ruby] ?? [] }.map(\.pattern)
                                rubyReleases = try await self.rubyReleases(patterns: all, platform: platform)
                            }
                            picks[pickKey] = .some(Self.pickRuby(item.pattern, from: item.from, releases: rubyReleases ?? []))
                        } else {
                            if manifestEntries[tool] == nil {
                                manifestEntries[tool] = try await self.manifest(manifests[tool] ?? Self.defaultManifest(tool), tool: tool)
                            }
                            picks[pickKey] = .some(Self.pick(item.pattern, from: item.from, tool: tool, manifest: manifestEntries[tool] ?? [], platform: platform))
                        }
                    }
                    guard let picked = picks[pickKey] ?? nil else {
                        let what = "\(tool.title) \(item.pattern)"
                        if item.from == "add" {
                            throw ToolCacheResolveError.notFound("tools.add \(what) matches no \(platform.buildName) build GitHub publishes")
                        }
                        if !plan.skipped.contains(where: { $0.what == what }) {
                            log(.warning, "tool cache build: GitHub's list asks for \(what), which has no \(platform.buildName) build; left out")
                            plan.skipped.append(.init(what: what, reason: "no \(platform.buildName) build"))
                        }
                        continue
                    }
                    if let index = plan.tools.firstIndex(where: { $0.tool == picked.tool && $0.version == picked.version }) {
                        if let group, !plan.tools[index].calledForBy.contains(group) {
                            plan.tools[index].calledForBy.append(group)
                        }
                    } else {
                        var entry = picked
                        entry.calledForBy = group.map { [$0] } ?? []
                        plan.tools.append(entry)
                    }
                }
            }
        }
        for (tool, list) in spec.remove {
            for pattern in list {
                for entry in plan.tools where entry.tool == tool && VersionPattern.matches(pattern, entry.version) {
                    plan.removed.append(.init(tool: tool, version: entry.version, by: pattern))
                }
                plan.tools.removeAll { $0.tool == tool && VersionPattern.matches(pattern, $0.version) }
            }
        }
        keepOnePythonPerMinor(&plan)
        plan.tools.sort { ($0.tool, VersionPattern.numeric($0.version) ?? []) < ($1.tool, VersionPattern.numeric($1.version) ?? []) }
        if platform == .macOS {
            for line in plan.applyMinimums(minimums) {
                log(.info, "tool cache build: \(line)")
            }
        }
        if spec.defaults != .none {
            plan.release = try await actionVersions(at: commitDate)
        }
        for action in spec.actionsAdd {
            switch await resolveAction(action) {
            case .success(let added):
                if !plan.added.contains(where: { $0.folder == added.folder && $0.sha == added.sha }) {
                    plan.added.append(added)
                }
            case .failure(let skip):
                log(.warning, "tool cache build: skipped \(action.text): \(skip.reason)")
                plan.skippedActions.append(.init(what: action.text, reason: skip.reason))
            }
        }
        for (index, step) in spec.steps.enumerated() {
            switch await resolveAction(step.action, added: false) {
            case .success(let found):
                plan.steps.append(.init(number: index + 1, uses: step.action.text, folder: found.folder, path: step.action.path, sha: found.sha, host: found.host, url: found.url))
            case .failure(let skip):
                throw ToolCacheResolveError.notFound("toolCaches.\(spec.name) step \(index + 1): \(step.action.text) cannot be resolved to a commit (\(skip.reason))")
            }
        }
        return plan
    }

    // Python's setup.sh deletes every other patch of its minor from the tool cache, and the framework has one
    // Versions/X.Y per minor, so one patch per minor is installed: the one tools.add asked for, else the highest.
    private func keepOnePythonPerMinor(_ plan: inout ToolCachePlan) {
        let pythons = plan.tools.filter { $0.tool == .python }
        let minors = Dictionary(grouping: pythons) { $0.version.split(separator: ".").prefix(2).joined(separator: ".") }
        for (minor, group) in minors.sorted(by: { $0.key < $1.key }) where group.count > 1 {
            let kept = group.max { a, b in
                if (a.from == "add") != (b.from == "add") {
                    return b.from == "add"
                }
                return VersionPattern.isNewer(VersionPattern.numeric(b.version) ?? [], than: VersionPattern.numeric(a.version) ?? [])
            }!
            for dropped in group where dropped.version != kept.version {
                let reason = "Python installs one patch per minor; \(kept.version) is kept for \(minor)"
                log(.warning, "tool cache build: left out Python \(dropped.version): \(reason)")
                plan.skipped.append(.init(what: "Python \(dropped.version)", reason: reason))
                plan.tools.removeAll { $0.tool == .python && $0.version == dropped.version }
            }
        }
    }

    // MARK: GitHub's list

    struct ToolsetEntry: Sendable {
        let tool: ToolCacheBuildSpec.Tool
        let patterns: [String]
        let manifest: URL?
    }

    private struct CommitJSON: Decodable {
        struct Inner: Decodable {
            struct Person: Decodable { let date: Date? }
            let committer: Person?
        }
        let sha: String
        let commit: Inner
    }

    private struct ContentJSON: Decodable {
        let name: String
    }

    struct GitHubToolsets: Sendable {
        var defaults: ToolCachePlan.Defaults
        // By served macOS major.
        var files: [Int: String] = [:]
        // An Ubuntu image's one file.
        var file: String? = nil
        var entries: [Int?: [ToolsetEntry]] = [:]
    }

    // The commit of GitHub's list, and the toolset files the plans read. For macOS, per served major:
    // toolset-<major>.json, the newest file for a major newer than every file, and the oldest, with a warning, for one
    // older than all of them; without majors, the newest file alone, under the key nil. For Ubuntu, the arm64 file of
    // its version, or with a warning the one of the newest older version, under the key nil.
    func githubToolsets(_ defaults: ToolCacheBuildSpec.Defaults, platform: ToolCachePlatform, majors: [Int]) async throws -> GitHubToolsets {
        let repository = Self.runnerImages
        var info = ToolCachePlan.Defaults(value: defaults.text, repository: repository)
        let sha: String
        switch defaults {
        case .pinned(let commit):
            let url = try Self.url("\(Self.dotComAPI)/repos/\(repository)/commits/\(commit)")
            let response: ToolCacheHTTPResponse
            do {
                response = try await fetcher.data(url, token: apiToken)
            } catch let error as ToolCacheFetchError where error.status == 404 || error.status == 422 {
                throw ToolCacheResolveError.notFound("\(repository) has no commit \(commit)")
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let commitJSON = try? decoder.decode(CommitJSON.self, from: response.body) else {
                throw ToolCacheResolveError.unusable("\(repository) commit \(commit): the answer is not a commit")
            }
            sha = commitJSON.sha
            info.commitDate = commitJSON.commit.committer?.date
        case .github:
            let url = try Self.url("\(Self.dotComAPI)/repos/\(repository)/commits/main")
            sha = String(decoding: try await fetcher.data(url, accept: "application/vnd.github.sha", token: apiToken).body, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        case .none:
            return GitHubToolsets(defaults: info)
        }
        guard Self.isSHA(sha) else {
            throw ToolCacheResolveError.unusable("\(repository): the commit answer is not a SHA")
        }
        info.commit = sha
        let listing = try Self.url("\(Self.dotComAPI)/repos/\(repository)/contents/\(platform.toolsetFolder)?ref=\(sha)")
        let names = try await fetcher.json([ContentJSON].self, listing, token: apiToken).0.map(\.name)
        var chosen: [Int?: String] = [:]
        // The platform each file is written for, which its entries are checked against.
        var written: [String: ToolCachePlatform] = [:]
        if case .ubuntu(let version) = platform {
            let file = try ubuntuToolset(names, for: version, commit: sha)
            chosen[nil] = file.name
            written[file.name] = .ubuntu(file.version)
        } else {
            chosen = try macOSToolsets(names, majors: majors, commit: sha)
        }
        var parsed: [String: [ToolsetEntry]] = [:]
        for file in Set(chosen.values).sorted(by: { (Self.toolsetNumber($0) ?? 0) < (Self.toolsetNumber($1) ?? 0) }) {
            let url = try Self.url("https://raw.githubusercontent.com/\(repository)/\(sha)/\(platform.toolsetFolder)/\(file)")
            let body = try await fetcher.data(url, accept: "application/json").body
            parsed[file] = try Self.toolsetEntries(body, name: file, commit: sha, platform: written[file] ?? platform, log: log)
        }
        let files = parsed.keys.sorted { (Self.toolsetNumber($0) ?? 0) < (Self.toolsetNumber($1) ?? 0) }
        log(.info, "tool cache build: GitHub's list at \(repository)@\(sha.prefix(7)) (\(files.joined(separator: ", ")))")
        var result = GitHubToolsets(defaults: info)
        for (major, file) in chosen {
            result.entries[major] = parsed[file] ?? []
            if let major {
                result.files[major] = file
            } else if platform != .macOS {
                result.file = file
            }
        }
        return result
    }

    private func macOSToolsets(_ names: [String], majors: [Int], commit sha: String) throws -> [Int?: String] {
        let numbered = names.compactMap { name in Self.toolsetNumber(name).map { ($0, name) } }.sorted { $0.0 < $1.0 }
        guard let oldest = numbered.first, let newest = numbered.last else {
            throw ToolCacheResolveError.notFound("\(Self.runnerImages) has no macOS toolset file at \(sha.prefix(7))")
        }
        var chosen: [Int?: String] = [:]
        for major in majors {
            if let exact = numbered.first(where: { $0.0 == major }) {
                chosen[major] = exact.1
            } else if major > newest.0 {
                chosen[major] = newest.1
            } else if major < oldest.0 {
                log(.warning, "tool cache build: GitHub's list has no toolset for macOS \(major); \(oldest.1), the oldest, is used for it")
                chosen[major] = oldest.1
            } else {
                chosen[major] = numbered.last { $0.0 < major }?.1 ?? oldest.1
            }
        }
        if majors.isEmpty {
            chosen[nil] = newest.1
        }
        return chosen
    }

    // GitHub's Python and Ruby builds are made per Ubuntu version, so a version newer than every file still takes an
    // older version's list with a warning, and one older than every file has none.
    private func ubuntuToolset(_ names: [String], for version: String, commit sha: String) throws -> (name: String, version: String) {
        let wanted = VersionPattern.numeric(version) ?? []
        let files = names.compactMap { name in
            Self.ubuntuToolsetVersion(name).flatMap { written in VersionPattern.numeric(written).map { (name: name, version: written, numbers: $0) } }
        }
        if let exact = files.first(where: { $0.numbers == wanted }) {
            return (exact.name, exact.version)
        }
        guard let older = files.filter({ VersionPattern.isNewer(wanted, than: $0.numbers) }).max(by: { VersionPattern.isNewer($1.numbers, than: $0.numbers) }) else {
            throw ToolCacheResolveError.notFound("\(Self.runnerImages) has no \(ToolCacheBuildSpec.architecture) toolset file for Ubuntu \(version) or an older Ubuntu at \(sha.prefix(7))")
        }
        log(.warning, "tool cache build: GitHub's list has no toolset for Ubuntu \(version); \(older.name), the newest for an older Ubuntu, is used for it")
        return (older.name, older.version)
    }

    // toolset-<YYMM>-arm64.json holds the list of Ubuntu YY.MM on arm64; the folder also holds the x64 toolset-<YYMM>.json.
    static func ubuntuToolsetVersion(_ name: String) -> String? {
        let suffix = "-\(ToolCacheBuildSpec.architecture).json"
        guard name.hasPrefix("toolset-"), name.hasSuffix(suffix) else {
            return nil
        }
        let middle = name.dropFirst("toolset-".count).dropLast(suffix.count)
        guard middle.count == 4, middle.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return "\(middle.prefix(2)).\(middle.suffix(2))"
    }

    // Only toolset-<number>.json counts: the folder also holds files such as toolset-xcode-27.json.
    static func toolsetNumber(_ name: String) -> Int? {
        guard name.hasPrefix("toolset-"), name.hasSuffix(".json") else {
            return nil
        }
        let middle = name.dropFirst("toolset-".count).dropLast(".json".count)
        guard !middle.isEmpty, middle.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(middle)
    }

    // An entry gives its arm64 versions as arch: { arm64: { versions } }, as the macOS files do, or as arch: arm64 beside
    // versions, as the Ubuntu files do. An entry for another platform, or for another Ubuntu than the file's, is refused.
    static func toolsetEntries(_ body: Data, name: String, commit: String, platform: ToolCachePlatform, log: (LogLevel, String) -> Void) throws -> [ToolsetEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let list = root["toolcache"] as? [[String: Any]] else {
            throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) has no toolcache list")
        }
        var entries: [ToolsetEntry] = []
        for item in list {
            let title = item["name"] as? String ?? "?"
            guard let tool = ToolCacheBuildSpec.Tool.named(title) else {
                log(.info, "tool cache build: GitHub's list names \(title), which sand does not cache")
                continue
            }
            let versions: [String]
            if let arch = item["arch"] as? [String: Any], let arm = arch[ToolCacheBuildSpec.architecture] as? [String: Any], let list = arm["versions"] as? [String] {
                versions = list
            } else if item["arch"] as? String == ToolCacheBuildSpec.architecture, let list = item["versions"] as? [String] {
                versions = list
            } else {
                throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) has no arm64 list for \(title)")
            }
            if let named = item["platform"] as? String, named != platform.manifestPlatform {
                throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) names platform \(named) for \(title)")
            }
            if let expected = platform.manifestVersion, let named = item["platform_version"] as? String, named != expected {
                throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) names platform_version \(named) for \(title), and the file is for \(platform.title)")
            }
            let manifest = (item["url"] as? String).flatMap(URL.init(string:))
            entries.append(ToolsetEntry(tool: tool, patterns: versions, manifest: manifest))
        }
        return entries
    }

    // MARK: Python, Node and Go

    struct ManifestEntry: Decodable, Sendable {
        struct File: Decodable, Sendable {
            let filename: String?
            let arch: String
            let platform: String
            let platform_version: String?
            let download_url: String
        }
        let version: String
        let files: [File]
    }

    static func defaultManifest(_ tool: ToolCacheBuildSpec.Tool) -> URL {
        URL(string: "https://raw.githubusercontent.com/actions/\(tool.rawValue)-versions/main/versions-manifest.json")!
    }

    private func manifest(_ url: URL, tool: ToolCacheBuildSpec.Tool) async throws -> [ManifestEntry] {
        let response = try await fetcher.data(url, accept: "application/json")
        guard let entries = try? JSONDecoder().decode([ManifestEntry].self, from: response.body) else {
            throw ToolCacheResolveError.unusable("the \(tool.title) manifest \(ToolCacheFetcher.describe(url)) is not a versions manifest")
        }
        return entries
    }

    // The highest version with a file for the platform on arm64, as Install-Toolset takes the first in the manifest's
    // newest-first order. A file that names a platform_version must name the image's Ubuntu. The file must be a release
    // asset of the tool's own repository.
    static func pick(_ pattern: String, from: String, tool: ToolCacheBuildSpec.Tool, manifest: [ManifestEntry], platform: ToolCachePlatform = .macOS) -> ToolCachePlan.Tool? {
        var best: (numbers: [Int], entry: ManifestEntry, file: ManifestEntry.File)?
        for entry in manifest {
            guard let numbers = VersionPattern.numeric(entry.version), VersionPattern.matches(pattern, entry.version),
                  let file = entry.files.first(where: { file in
                      file.platform == platform.manifestPlatform && file.arch == ToolCacheBuildSpec.architecture
                          && (platform.manifestVersion == nil || file.platform_version == nil || file.platform_version == platform.manifestVersion)
                  }),
                  file.download_url.hasPrefix("https://github.com/actions/\(tool.rawValue)-versions/releases/download/") else {
                continue
            }
            if best.map({ VersionPattern.isNewer(numbers, than: $0.numbers) }) ?? true {
                best = (numbers, entry, file)
            }
        }
        return best.map { .init(tool: tool, version: $0.entry.version, pattern: pattern, from: from, url: $0.file.download_url, digest: nil, bytes: nil) }
    }

    // MARK: Ruby

    struct ReleaseJSON: Decodable, Sendable {
        struct Asset: Decodable, Sendable {
            let name: String
            let browser_download_url: String
            let digest: String?
            let size: Int64?
        }
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let published_at: Date?
        let assets: [Asset]
    }

    struct RubyRelease: Sendable {
        let version: String
        let numbers: [Int]
        let asset: ReleaseJSON.Asset
    }

    private static func releaseDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func rubyReleases(patterns: [String], platform: ToolCachePlatform) async throws -> [RubyRelease] {
        var found: [RubyRelease] = []
        for page in 1...Self.rubyPages {
            let url = try Self.url("\(Self.dotComAPI)/repos/ruby/ruby-builder/releases?per_page=100&page=\(page)")
            let response = try await fetcher.data(url, token: apiToken)
            guard let releases = try? Self.releaseDecoder().decode([ReleaseJSON].self, from: response.body) else {
                throw ToolCacheResolveError.unusable("ruby/ruby-builder's release list is not a list of releases")
            }
            found += Self.rubyBuilds(releases, platform: platform)
            if releases.isEmpty || patterns.allSatisfy({ pattern in found.contains { VersionPattern.matches(pattern, $0.version) } }) {
                break
            }
        }
        return found
    }

    // Tags ruby-X.Y.Z with no suffix, as GitHub's install-ruby.sh leaves out preview and rc builds, each with its asset for
    // the platform.
    static func rubyBuilds(_ releases: [ReleaseJSON], platform: ToolCachePlatform = .macOS) -> [RubyRelease] {
        releases.compactMap { release in
            guard release.draft != true, release.tag_name.hasPrefix("ruby-") else {
                return nil
            }
            let version = String(release.tag_name.dropFirst("ruby-".count))
            guard let numbers = VersionPattern.numeric(version), numbers.count == 3,
                  let asset = release.assets.first(where: { $0.name == platform.rubyAsset(version) }) else {
                return nil
            }
            return RubyRelease(version: version, numbers: numbers, asset: asset)
        }
    }

    static func pickRuby(_ pattern: String, from: String, releases: [RubyRelease]) -> ToolCachePlan.Tool? {
        let best = releases.filter { VersionPattern.matches(pattern, $0.version) }.max { VersionPattern.isNewer($1.numbers, than: $0.numbers) }
        return best.map {
            .init(tool: .ruby, version: $0.version, pattern: pattern, from: from, url: $0.asset.browser_download_url, digest: digestHex($0.asset.digest), bytes: $0.asset.size)
        }
    }

    static func digestHex(_ digest: String?) -> String? {
        guard let digest, digest.hasPrefix("sha256:") else {
            return nil
        }
        let hex = digest.dropFirst("sha256:".count).lowercased()
        return hex.count == 64 && hex.allSatisfy(\.isHexDigit) ? hex : nil
    }

    // MARK: Action archives

    // Unpinned, the latest release, as GitHub's image build takes it. Pinned, the release that was latest at the
    // commit's date; a commit older than the first release leaves the archives out.
    private func actionVersions(at date: Date?) async throws -> ToolCachePlan.Release? {
        let repository = "actions/action-versions"
        let release: ReleaseJSON
        if let date {
            var candidates: [ReleaseJSON] = []
            for page in 1...Self.releasePages {
                let url = try Self.url("\(Self.dotComAPI)/repos/\(repository)/releases?per_page=100&page=\(page)")
                guard let releases = try? Self.releaseDecoder().decode([ReleaseJSON].self, from: try await fetcher.data(url, token: apiToken).body) else {
                    throw ToolCacheResolveError.unusable("\(repository)'s release list is not a list of releases")
                }
                candidates += releases.filter { $0.draft != true && $0.prerelease != true && ($0.published_at.map { $0 <= date } ?? false) }
                if releases.count < 100 {
                    break
                }
            }
            guard let latest = candidates.max(by: { ($0.published_at ?? .distantPast) < ($1.published_at ?? .distantPast) }) else {
                log(.warning, "tool cache build: \(repository) has no release from before \(date.formatted(.iso8601)); the image gets no action archives")
                return nil
            }
            release = latest
        } else {
            let url = try Self.url("\(Self.dotComAPI)/repos/\(repository)/releases/latest")
            guard let latest = try? Self.releaseDecoder().decode(ReleaseJSON.self, from: try await fetcher.data(url, token: apiToken).body) else {
                throw ToolCacheResolveError.unusable("\(repository)'s latest release is not a release")
            }
            release = latest
        }
        guard let asset = release.assets.first(where: { $0.name == "action-versions.tar.gz" }) else {
            throw ToolCacheResolveError.notFound("\(repository) \(release.tag_name) has no action-versions.tar.gz")
        }
        let digest = Self.digestHex(asset.digest)
        if digest == nil {
            log(.warning, "tool cache build: \(repository) \(release.tag_name) publishes no digest, so its archive rests on TLS alone")
        }
        return .init(tag: release.tag_name, url: asset.browser_download_url, digest: digest, bytes: asset.size)
    }

    // MARK: actions.add

    struct ActionSkip: Error, Equatable {
        let reason: String
    }

    // The runners' own hosts first, with their App's token, then github.com, as Actions looks an action up.
    var actionRoots: [(root: String, label: String, token: @Sendable () async throws -> String?)] {
        var roots: [(root: String, label: String, token: @Sendable () async throws -> String?)] = actionHosts.map { ($0.apiRoot, $0.label, $0.token) }
        let dotCom = dotComToken
        roots.append((Self.dotComAPI, dotCom == nil ? "github.com" : "github.com with the token file", { dotCom }))
        return roots
    }

    // added says the action is an actions.add entry rather than a step's, which the log line names.
    private func resolveAction(_ action: ToolCacheBuildSpec.ActionRef, added: Bool = true) async -> Result<ToolCachePlan.AddedAction, ActionSkip> {
        var reasons: [String] = []
        for host in actionRoots {
            let token: String?
            do {
                token = try await host.token()
            } catch {
                reasons.append("\(host.label): no token (\(error.localizedDescription))")
                continue
            }
            let ref = action.ref.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "?#"))) ?? action.ref
            guard let url = URL(string: "\(host.root)/repos/\(action.owner)/\(action.repo)/commits/\(ref)") else {
                return .failure(ActionSkip(reason: "the ref cannot be put in a URL"))
            }
            do {
                let sha = String(decoding: try await fetcher.data(url, accept: "application/vnd.github.sha", token: token).body, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isSHA(sha) else {
                    reasons.append("\(host.label): the answer is not a commit SHA")
                    continue
                }
                log(.info, added ? "tool cache build: added \(action.text) (\(sha.prefix(7)), from \(host.label))" : "tool cache build: \(action.text) is \(sha.prefix(7)), from \(host.label)")
                return .success(.init(action: action.text, folder: action.folder, sha: sha, host: host.root, url: "\(host.root)/repos/\(action.owner)/\(action.repo)/tarball/\(sha)"))
            } catch let error as ToolCacheFetchError {
                reasons.append("\(host.label): \(error.status.map { "HTTP \($0)" } ?? error.reason)")
            } catch {
                reasons.append("\(host.label): \(error.localizedDescription)")
            }
        }
        return .failure(ActionSkip(reason: reasons.joined(separator: "; ")))
    }

    // The token an added action's tarball needs, from the host it was read from.
    func token(forRoot root: String) async throws -> String? {
        try await actionRoots.first { $0.root == root }?.token()
    }

    // MARK: Helpers

    static func isSHA(_ text: String) -> Bool {
        text.count == 40 && text.allSatisfy { $0.isHexDigit }
    }

    static func url(_ text: String) throws -> URL {
        guard let url = URL(string: text) else {
            throw ToolCacheResolveError.unusable("cannot make a URL of \(text)")
        }
        return url
    }
}

private func < (lhs: (ToolCacheBuildSpec.Tool, [Int]), rhs: (ToolCacheBuildSpec.Tool, [Int])) -> Bool {
    lhs.0 != rhs.0 ? lhs.0 < rhs.0 : VersionPattern.isNewer(rhs.1, than: lhs.1)
}
