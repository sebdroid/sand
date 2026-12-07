import CryptoKit
import Foundation

// What one tool cache asks sand to build, normalized so that two definitions that ask for the same thing compare equal.
struct ToolCacheBuildSpec: Sendable, Equatable {
    // Bumped whenever the build steps change what lands on the image, which rebuilds every image once.
    static let builderRevision = 6
    static let layoutVersion = 1
    static let architecture = "arm64"
    static let defaultRefresh = "7d"

    enum Tool: String, CaseIterable, Sendable, Codable, Comparable {
        case node
        case go
        case python
        case ruby

        // The tool's folder in the tool cache, as GitHub's builds name it.
        var folder: String {
            switch self {
            case .node: "node"
            case .go: "go"
            case .python: "Python"
            case .ruby: "Ruby"
            }
        }

        var title: String {
            switch self {
            case .node: "Node"
            case .go: "Go"
            case .python: "Python"
            case .ruby: "Ruby"
            }
        }

        static func < (lhs: Tool, rhs: Tool) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }

        // Config keys are matched without regard to case.
        static func named(_ key: String) -> Tool? {
            Tool(rawValue: key.trimmingCharacters(in: .whitespaces).lowercased())
        }
    }

    enum Defaults: Sendable, Equatable {
        case github
        case pinned(String)
        case none

        init?(_ text: String) {
            let value = text.trimmingCharacters(in: .whitespaces)
            switch value {
            case "github":
                self = .github
            case "none":
                self = .none
            default:
                let commit = value.hasPrefix("github@") ? String(value.dropFirst("github@".count)) : ""
                guard (7...40).contains(commit.count), commit.allSatisfy({ $0.isHexDigit && ($0.isNumber || $0.isLowercase) }) else {
                    return nil
                }
                self = .pinned(commit)
            }
        }

        var text: String {
            switch self {
            case .github: "github"
            case .pinned(let commit): "github@\(commit)"
            case .none: "none"
            }
        }
    }

    enum Refresh: Sendable, Equatable {
        case never
        case every(ConfigDuration)

        init?(_ text: String) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if value == "never" {
                self = .never
            } else if let duration = ConfigDuration(value) {
                self = .every(duration)
            } else {
                return nil
            }
        }

        var seconds: Int? {
            if case .every(let duration) = self {
                return duration.seconds
            }
            return nil
        }
    }

    // owner/repo[/path]@ref. The archive is per repository, so the path only says which action of it is meant.
    struct ActionRef: Sendable, Equatable, Hashable, Comparable {
        let owner: String
        let repo: String
        let path: String?
        let ref: String

        init?(_ text: String) {
            let value = text.trimmingCharacters(in: .whitespaces)
            guard let at = value.lastIndex(of: "@") else {
                return nil
            }
            let name = value[..<at]
            let ref = String(value[value.index(after: at)...])
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, Self.isOwner(parts[0]), Self.isRepo(parts[1]), !ref.isEmpty,
                  !ref.contains(where: { $0.isWhitespace }), parts.dropFirst(2).allSatisfy({ !$0.isEmpty }) else {
                return nil
            }
            owner = parts[0]
            repo = parts[1]
            path = parts.count > 2 ? parts.dropFirst(2).joined(separator: "/") : nil
            self.ref = ref
        }

        var repository: String {
            "\(owner)/\(repo)"
        }

        // The runner's folder name in the action archive cache.
        var folder: String {
            "\(owner)_\(repo)"
        }

        var text: String {
            repository + (path.map { "/\($0)" } ?? "") + "@\(ref)"
        }

        static func < (lhs: ActionRef, rhs: ActionRef) -> Bool {
            lhs.text < rhs.text
        }

        static func isOwner(_ text: String) -> Bool {
            !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }

        static func isRepo(_ text: String) -> Bool {
            !text.isEmpty && text != "." && text != ".." && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }

        // owner/repo, as actions.remove takes it.
        static func isRepository(_ text: String) -> Bool {
            let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            return parts.count == 2 && isOwner(parts[0]) && isRepo(parts[1])
        }
    }

    // A setup action the builder runs, with its inputs as written.
    struct Step: Sendable, Equatable {
        let action: ActionRef
        let with: [String: String]
    }

    let name: String
    let platform: ToolCachePlatform
    let image: String
    let defaults: Defaults
    let add: [Tool: [String]]
    let remove: [Tool: [String]]
    let actionsAdd: [ActionRef]
    // owner_repo folder names, lowercased, since the runner's folders are matched without regard to case.
    let actionsRemove: [String]
    let steps: [Step]
    let script: String?
    let refresh: Refresh
    let dotComTokenPath: String?
    // Seen by the steps and the script while building, so in the fingerprint of a cache that has either.
    let env: [String: String]
    // Given to jobs only, and never in the fingerprint.
    let commands: [String: String]
    // Counted in the builder's running time from the empty image to the rename; not in the fingerprint, so a change
    // applies to the next build.
    let buildTimeout: TimeInterval

    // nil for a hand-made image. Parts the validator refuses are left out, since such a config never runs. github
    // starts from GitHub's list and every other cache starts empty.
    init?(_ toolCache: Config.ToolCache?, platform: ToolCachePlatform = .macOS) {
        guard let toolCache, toolCache.builds, let image = toolCache.image(for: platform) else {
            return nil
        }
        let definition = toolCache.definition
        name = toolCache.name
        self.platform = platform
        self.image = image
        defaults = definition.from.flatMap(Defaults.init) ?? (toolCache.name == Config.ToolCacheCatalog.builtIn ? .github : .none)
        add = Self.patterns(definition.tools?.add)
        remove = Self.patterns(definition.tools?.remove)
        actionsAdd = Array(Set((definition.actions?.add ?? []).compactMap(ActionRef.init))).sorted()
        actionsRemove = Array(Set((definition.actions?.remove ?? []).filter(ActionRef.isRepository).map {
            $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "_").lowercased()
        })).sorted()
        steps = (definition.steps ?? []).compactMap { step in ActionRef(step.uses).map { Step(action: $0, with: step.with ?? [:]) } }
        script = definition.script.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        refresh = definition.refresh.flatMap(Refresh.init) ?? Refresh(Self.defaultRefresh)!
        dotComTokenPath = toolCache.dotComTokenPath
        env = definition.env ?? [:]
        commands = definition.commands ?? [:]
        let timeout = definition.buildTimeout.flatMap(ConfigDuration.init) ?? ConfigDuration(Config.ToolCacheCatalog.defaultBuildTimeout)
        buildTimeout = TimeInterval(timeout?.seconds ?? 5_400)
    }

    private static func patterns(_ lists: [String: [String]]?) -> [Tool: [String]] {
        var result: [Tool: [String]] = [:]
        for (key, list) in lists ?? [:] {
            guard let tool = Tool.named(key) else {
                continue
            }
            let valid = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { VersionPattern.problem($0) == nil }
            result[tool] = Array(Set((result[tool] ?? []) + valid)).sorted()
        }
        return result.filter { !$0.value.isEmpty }
    }

    // A duration as the config writes it: 90m, 3h, 7d.
    static func durationText(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        if whole >= 86_400, whole % 86_400 == 0 {
            return "\(whole / 86_400)d"
        }
        if whole >= 3_600, whole % 3_600 == 0 {
            return "\(whole / 3_600)h"
        }
        return whole % 60 == 0 ? "\(whole / 60)m" : DoctorJobs.describe(.seconds(whole))
    }

    var scriptSHA256: String? {
        script.map { Self.sha256Hex(Data($0.utf8)) }
    }

    // The builder runs every version it installs, which the newest served macOS can, while what steps or a script build
    // has no minimum sand can know, so a cache of only those is built on the oldest served macOS, which every newer runs.
    var buildsOnNewest: Bool {
        defaults != .none || !add.isEmpty || (script == nil && steps.isEmpty)
    }

    var hasStepsOrScript: Bool {
        script != nil || !steps.isEmpty
    }

    // What runs the operator's code in the builder, in words.
    var operatorSteps: String {
        steps.isEmpty ? "the script" : script == nil ? "the steps" : "the steps and the script"
    }

    // Why a build of this cache stopped before the builder that ran its steps or script ended starts again from an
    // empty image, or nil for a cache with neither.
    var halfWritten: String? {
        switch (steps.isEmpty, script == nil) {
        case (false, false):
            return "\(name) has steps and a script, and sand cannot know what they had half written"
        case (false, true):
            return "\(name) has steps, and sand cannot know what they had half written"
        case (true, false):
            return "\(name) has a script, and sand cannot know what it had half written"
        case (true, true):
            return nil
        }
    }

    // A hash of what decides the image's contents, with no network: the same config builds the same list.
    var fingerprint: String {
        struct Canonical: Encodable {
            let layout: Int
            let platform: String
            let architecture: String
            let builderRevision: Int
            let defaults: String
            let add: [String: [String]]
            let remove: [String: [String]]
            let actionsAdd: [String]
            let actionsRemove: [String]
            let script: String?
            let steps: [String]?
            let env: [String: String]?
        }
        let canonical = Canonical(
            layout: Self.layoutVersion,
            platform: platform.stem,
            architecture: Self.architecture,
            builderRevision: Self.builderRevision,
            defaults: defaults.text,
            add: Dictionary(uniqueKeysWithValues: add.map { ($0.key.rawValue, $0.value) }),
            remove: Dictionary(uniqueKeysWithValues: remove.map { ($0.key.rawValue, $0.value) }),
            actionsAdd: actionsAdd.map(\.text),
            actionsRemove: actionsRemove,
            script: scriptSHA256,
            steps: steps.isEmpty ? nil : steps.map { step in
                step.action.text + " " + String(decoding: Self.canonicalJSON(step.with), as: UTF8.self)
            },
            env: hasStepsOrScript && !env.isEmpty ? env : nil
        )
        return Self.sha256Hex(Self.canonicalJSON(canonical))
    }

    static func canonicalJSON<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data()
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Names for one image

    // Spelled from the real path of the image's folder, so another spelling of the same file gets the same name.
    static func id(image: String) -> String {
        let url = URL(fileURLWithPath: image)
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        return String(sha256Hex(Data((folder + "/" + url.lastPathComponent).utf8)).prefix(12))
    }

    static let builderPrefix = "sand-tool-cache-"

    static func builderVM(image: String) -> String {
        builderPrefix + id(image: image)
    }

    // A cache with steps or a script is sealed in a second builder, which runs in the place its first builder took.
    static let sealerSuffix = "-seal"

    static func sealerVM(builder: String) -> String {
        builder + sealerSuffix
    }

    // The builder whose place a VM of this name runs in: a sealing builder's first builder, or the VM itself.
    static func placeName(of vm: String) -> String {
        vm.hasPrefix(builderPrefix) && vm.hasSuffix(sealerSuffix) ? String(vm.dropLast(sealerSuffix.count)) : vm
    }
}

// The files sand keeps next to an image: what an image path must not collide with, and how each is spelled.
struct ToolCacheFiles: Sendable, Equatable {
    let image: String

    var folder: URL {
        URL(fileURLWithPath: image).deletingLastPathComponent()
    }

    var name: String {
        URL(fileURLWithPath: image).lastPathComponent
    }

    // The name without its extension, and the extension with its dot, or "" without one.
    var stem: String {
        let url = URL(fileURLWithPath: image)
        return url.pathExtension.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    }

    var dotExtension: String {
        let pathExtension = URL(fileURLWithPath: image).pathExtension
        return pathExtension.isEmpty ? "" : ".\(pathExtension)"
    }

    var lockFile: String {
        image + ".lock.json"
    }

    var buildRecord: String {
        folder.appendingPathComponent("\(stem).build.json").path
    }

    var template: String {
        folder.appendingPathComponent("\(stem).empty\(dotExtension)").path
    }

    // One folder per cache, which its platforms share.
    var downloads: URL {
        folder.appendingPathComponent("downloads", isDirectory: true)
    }

    // Where an earlier sand kept this image's downloads.
    var oldDownloads: URL {
        folder.appendingPathComponent("\(stem).downloads", isDirectory: true)
    }

    func newImage(_ token: String) -> String {
        folder.appendingPathComponent("\(stem).new-\(token)\(dotExtension)").path
    }

    func share(_ token: String) -> URL {
        folder.appendingPathComponent("\(stem).share-\(token)", isDirectory: true)
    }

    func isNewImage(_ name: String) -> Bool {
        name.hasPrefix("\(stem).new-") && name.hasSuffix(dotExtension)
    }

    func isShare(_ name: String) -> Bool {
        name.hasPrefix("\(stem).share-")
    }

    // A name that one of sand's own files next to an image could take.
    static func reservedSuffix(of image: String) -> String? {
        let name = URL(fileURLWithPath: image).lastPathComponent
        for suffix in [".lock.json", ".build.json"] where name.hasSuffix(suffix) {
            return suffix
        }
        for part in [".empty.", ".new-", ".share-", ".downloads"] where name.contains(part) {
            return part
        }
        return nil
    }
}

// Version patterns as GitHub's toolset files write them: * is any run of characters, ? is one.
enum VersionPattern {
    static func problem(_ pattern: String) -> String? {
        if pattern.isEmpty {
            return "must not be empty"
        }
        if pattern.lowercased().hasSuffix("t") {
            return "names a free-threaded build, which sand does not install"
        }
        guard pattern.allSatisfy({ $0.isASCII && ($0.isNumber || ".*?".contains($0)) }) else {
            return "may only use digits, '.', '*' and '?'"
        }
        return nil
    }

    static func matches(_ pattern: String, _ version: String) -> Bool {
        let p = Array(pattern)
        let v = Array(version)
        var memo: [Int: Bool] = [:]
        func match(_ i: Int, _ j: Int) -> Bool {
            let key = i * (v.count + 1) + j
            if let known = memo[key] {
                return known
            }
            let result: Bool
            if i == p.count {
                result = j == v.count
            } else if p[i] == "*" {
                result = match(i + 1, j) || (j < v.count && match(i, j + 1))
            } else if j < v.count, p[i] == "?" || p[i] == v[j] {
                result = match(i + 1, j + 1)
            } else {
                result = false
            }
            memo[key] = result
            return result
        }
        return match(0, 0)
    }

    // Two to four whole numbers joined by dots, as PowerShell's [version] reads them, so prereleases are left out.
    static func numeric(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else {
            return nil
        }
        let numbers = parts.map { part -> Int? in
            part.allSatisfy({ $0.isASCII && $0.isNumber }) ? Int(part) : nil
        }
        guard numbers.allSatisfy({ $0 != nil }) else {
            return nil
        }
        return numbers.map { $0! }
    }

    static func isNewer(_ lhs: [Int], than rhs: [Int]) -> Bool {
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b {
                return a > b
            }
        }
        return false
    }
}
