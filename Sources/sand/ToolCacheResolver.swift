import Foundation

// Everything a build installs, resolved on the host from GitHub's data before any VM boots.
struct ToolCachePlan: Sendable, Equatable {
    struct Defaults: Codable, Sendable, Equatable {
        var value: String
        var repository: String?
        var commit: String?
        var commitDate: Date?
        var toolset: String?
        var toolsetSHA256: String?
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
    }

    struct Release: Codable, Sendable, Equatable {
        var tag: String
        var url: String
        var digest: String?
        var bytes: Int64?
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
    var fingerprint: String

    // What a refresh check compares: when it matches the lock file, a new build would install the same files.
    var contentKey: String {
        struct Key: Encodable {
            let fingerprint: String
            let tools: [String]
            let release: String?
            let added: [String]
            let skipped: [String]
        }
        let key = Key(
            fingerprint: fingerprint,
            tools: tools.map { "\($0.tool.rawValue) \($0.version) \($0.url) \($0.digest ?? "-")" }.sorted(),
            release: release.map { "\($0.tag) \($0.url) \($0.digest ?? "-")" },
            added: added.map { "\($0.action) \($0.sha)" }.sorted(),
            skipped: (skipped + skippedActions).map { "\($0.what): \($0.reason)" }.sorted()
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
    static let toolsetFolder = "images/macos/toolsets"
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

    func resolve(_ spec: ToolCacheBuildSpec) async throws -> ToolCachePlan {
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
        var patterns: [ToolCacheBuildSpec.Tool: [(pattern: String, from: String)]] = [:]
        var manifests: [ToolCacheBuildSpec.Tool: URL] = [:]
        var commitDate: Date?
        if spec.defaults != .none {
            let toolset = try await githubToolset(spec.defaults)
            plan.defaults = toolset.defaults
            commitDate = toolset.defaults.commitDate
            for entry in toolset.entries {
                patterns[entry.tool, default: []] += entry.patterns.map { ($0, "defaults") }
                if let url = entry.manifest {
                    manifests[entry.tool] = url
                }
            }
        }
        for (tool, list) in spec.add {
            patterns[tool, default: []] += list.map { ($0, "add") }
        }
        var rubyReleases: [RubyRelease]?
        for tool in ToolCacheBuildSpec.Tool.allCases {
            guard let wanted = patterns[tool], !wanted.isEmpty else {
                continue
            }
            var found: [(pattern: String, from: String, tool: ToolCachePlan.Tool?)] = []
            if tool == .ruby {
                if rubyReleases == nil {
                    rubyReleases = try await self.rubyReleases(patterns: wanted.map(\.pattern))
                }
                for item in wanted {
                    found.append((item.pattern, item.from, Self.pickRuby(item.pattern, from: item.from, releases: rubyReleases ?? [])))
                }
            } else {
                let manifest = manifests[tool] ?? Self.defaultManifest(tool)
                let entries = try await self.manifest(manifest, tool: tool)
                for item in wanted {
                    found.append((item.pattern, item.from, Self.pick(item.pattern, from: item.from, tool: tool, manifest: entries)))
                }
            }
            for item in found {
                guard let picked = item.tool else {
                    let what = "\(tool.title) \(item.pattern)"
                    if item.from == "add" {
                        throw ToolCacheResolveError.notFound("tools.add \(what) matches no darwin/arm64 build GitHub publishes")
                    }
                    log(.warning, "tool cache build: GitHub's list asks for \(what), which has no darwin/arm64 build; left out")
                    plan.skipped.append(.init(what: what, reason: "no darwin/arm64 build"))
                    continue
                }
                if !plan.tools.contains(where: { $0.tool == picked.tool && $0.version == picked.version }) {
                    plan.tools.append(picked)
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

    func githubToolset(_ defaults: ToolCacheBuildSpec.Defaults) async throws -> (defaults: ToolCachePlan.Defaults, entries: [ToolsetEntry]) {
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
            return (info, [])
        }
        guard Self.isSHA(sha) else {
            throw ToolCacheResolveError.unusable("\(repository): the commit answer is not a SHA")
        }
        info.commit = sha
        let listing = try Self.url("\(Self.dotComAPI)/repos/\(repository)/contents/\(Self.toolsetFolder)?ref=\(sha)")
        let names = try await fetcher.json([ContentJSON].self, listing, token: apiToken).0.map(\.name)
        guard let newest = Self.newestToolset(names) else {
            throw ToolCacheResolveError.notFound("\(repository) has no macOS toolset file at \(sha.prefix(7))")
        }
        info.toolset = "\(Self.toolsetFolder)/\(newest)"
        let file = try Self.url("https://raw.githubusercontent.com/\(repository)/\(sha)/\(Self.toolsetFolder)/\(newest)")
        let body = try await fetcher.data(file, accept: "application/json").body
        info.toolsetSHA256 = ToolCacheBuildSpec.sha256Hex(body)
        let entries = try Self.toolsetEntries(body, name: newest, commit: sha, log: log)
        log(.info, "tool cache build: GitHub's list at \(repository)@\(sha.prefix(7)) (\(newest))")
        return (info, entries)
    }

    // Only toolset-<number>.json counts: the folder also holds files such as toolset-xcode-27.json.
    static func newestToolset(_ names: [String]) -> String? {
        names.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("toolset-"), name.hasSuffix(".json") else {
                return nil
            }
            let middle = name.dropFirst("toolset-".count).dropLast(".json".count)
            guard !middle.isEmpty, middle.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(middle) else {
                return nil
            }
            return (number, name)
        }.max { $0.0 < $1.0 }?.1
    }

    static func toolsetEntries(_ body: Data, name: String, commit: String, log: (LogLevel, String) -> Void) throws -> [ToolsetEntry] {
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
            guard let arch = item["arch"] as? [String: Any], let arm = arch[ToolCacheBuildSpec.architecture] as? [String: Any],
                  let versions = arm["versions"] as? [String] else {
                throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) has no arm64 list for \(title)")
            }
            if let platform = item["platform"] as? String, platform != "darwin" {
                throw ToolCacheResolveError.unusable("\(name) at \(commit.prefix(7)) names platform \(platform) for \(title)")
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

    // The highest version with a darwin/arm64 file, as Install-Toolset takes the first in the manifest's newest-first
    // order. The file must be a release asset of the tool's own repository.
    static func pick(_ pattern: String, from: String, tool: ToolCacheBuildSpec.Tool, manifest: [ManifestEntry]) -> ToolCachePlan.Tool? {
        var best: (numbers: [Int], entry: ManifestEntry, file: ManifestEntry.File)?
        for entry in manifest {
            guard let numbers = VersionPattern.numeric(entry.version), VersionPattern.matches(pattern, entry.version),
                  let file = entry.files.first(where: { $0.platform == "darwin" && $0.arch == ToolCacheBuildSpec.architecture }),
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

    private func rubyReleases(patterns: [String]) async throws -> [RubyRelease] {
        var found: [RubyRelease] = []
        for page in 1...Self.rubyPages {
            let url = try Self.url("\(Self.dotComAPI)/repos/ruby/ruby-builder/releases?per_page=100&page=\(page)")
            let response = try await fetcher.data(url, token: apiToken)
            guard let releases = try? Self.releaseDecoder().decode([ReleaseJSON].self, from: response.body) else {
                throw ToolCacheResolveError.unusable("ruby/ruby-builder's release list is not a list of releases")
            }
            found += Self.rubyBuilds(releases)
            if releases.isEmpty || patterns.allSatisfy({ pattern in found.contains { VersionPattern.matches(pattern, $0.version) } }) {
                break
            }
        }
        return found
    }

    // Tags ruby-X.Y.Z with no suffix, as GitHub's install-ruby.sh leaves out preview and rc builds.
    static func rubyBuilds(_ releases: [ReleaseJSON]) -> [RubyRelease] {
        releases.compactMap { release in
            guard release.draft != true, release.tag_name.hasPrefix("ruby-") else {
                return nil
            }
            let version = String(release.tag_name.dropFirst("ruby-".count))
            guard let numbers = VersionPattern.numeric(version), numbers.count == 3,
                  let asset = release.assets.first(where: { $0.name == "ruby-\(version)-darwin-\(ToolCacheBuildSpec.architecture).tar.gz" }) else {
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

    private func resolveAction(_ action: ToolCacheBuildSpec.ActionRef) async -> Result<ToolCachePlan.AddedAction, ActionSkip> {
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
                log(.info, "tool cache build: added \(action.text) (\(sha.prefix(7)), from \(host.label))")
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
