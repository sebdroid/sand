import Foundation
import Yams

// A setup action as its action.yml declares it: its inputs, and how the runner starts it.
struct ToolCacheActionFile: Sendable, Equatable {
    struct Input: Sendable, Equatable {
        let name: String
        let defaultValue: String?
        let required: Bool
    }

    let inputs: [Input]
    let using: String
    let main: String?
    let pre: String?
    let post: String?
    let preIf: String?
    let postIf: String?

    static func parse(_ text: String) throws -> ToolCacheActionFile {
        let root: Node?
        do {
            root = try Yams.compose(yaml: text)
        } catch {
            throw ArchiveFailure(reason: "its action file is not YAML (\(error.localizedDescription))")
        }
        guard let root, let runs = root["runs"], let using = runs["using"]?.string else {
            throw ArchiveFailure(reason: "its action file has no runs.using")
        }
        var inputs: [Input] = []
        for (key, value) in root["inputs"]?.mapping ?? [:] {
            guard let name = key.string else {
                continue
            }
            inputs.append(Input(name: name, defaultValue: value["default"]?.string, required: value["required"]?.string?.lowercased() == "true"))
        }
        return ToolCacheActionFile(
            inputs: inputs, using: using.trimmingCharacters(in: .whitespaces).lowercased(), main: runs["main"]?.string, pre: runs["pre"]?.string,
            post: runs["post"]?.string, preIf: runs["pre-if"]?.string, postIf: runs["post-if"]?.string
        )
    }

    // The action file of the action at `path` in a repository's tarball, which holds one folder.
    static func read(archive: URL, path: String?) throws -> String {
        let below = (path ?? "").split(separator: "/").map(String.init)
        let names = ["action.yml", "action.yaml"]
        let (paths, contents) = try TarFiles.read(archive: archive) { file in
            let parts = file.split(separator: "/").map(String.init)
            return parts.count == below.count + 2 && Array(parts.dropFirst().dropLast()) == below && names.contains(parts.last ?? "")
        }
        let tops = Set(paths.compactMap { $0.split(separator: "/").first.map(String.init) }.filter { $0 != "pax_global_header" })
        guard tops.count == 1, let top = tops.first else {
            throw ArchiveFailure(reason: "its tarball does not hold one folder")
        }
        let folder = ([top] + below).joined(separator: "/")
        for name in names {
            if let data = contents["\(folder)/\(name)"] {
                return String(decoding: data, as: UTF8.self)
            }
        }
        throw ArchiveFailure(reason: "it has no action.yml or action.yaml\(below.isEmpty ? "" : " in \(below.joined(separator: "/"))")")
    }
}

// What sand found out about one step on the Mac, before any place is taken: whether it can run, and the value of
// each input after defaults. The token itself is never held here; an input that gets it is only named.
struct ToolCacheStepCheck: Sendable, Equatable {
    struct Input: Sendable, Equatable, Codable {
        var value: String
        var forced: Bool? = nil
        var token: Bool? = nil
    }

    static let conditions: Set<String> = ["always()", "success()", "failure()", "!cancelled()", "cancelled()"]
    static let forcedOff: Set<String> = ["cache", "package-manager-cache"]
    static let tokenDefaults: Set<String> = ["${{ github.token }}", "${{ github.server_url == 'https://github.com' && github.token || '' }}"]
    static let jobStatus = "${{ job.status }}"

    let inputs: [String: Input]
    // Lines for the build log: an expression default left empty, a with key the action does not declare.
    let notes: [String]

    struct Refusal: Error, Equatable, LocalizedError {
        let message: String

        var errorDescription: String? {
            message
        }
    }

    // The runner's node versions are folder names such as node20 and node24 under externals. Text read from action.yml
    // is printed by StepText.
    static func check(
        cache: String, number: Int, uses: String, action: ToolCacheActionFile, with: [String: String], bundled: [String], runner: String, hasToken: Bool
    ) throws -> ToolCacheStepCheck {
        let prefix = "toolCaches.\(cache) step \(number): \(uses)"
        switch action.using {
        case "composite":
            throw Refusal(message: "\(prefix) is a composite action; sand runs only JavaScript actions in a cache build, so put its steps in script")
        case "docker":
            throw Refusal(message: "\(prefix) is a container action; sand runs no containers in a cache build")
        case let using where using.hasPrefix("node"):
            guard bundled.contains(using) else {
                throw Refusal(message: "\(prefix) runs on \(using), and runner \(runner) bundles only \(bundled.isEmpty ? "no Node" : bundled.sorted().joined(separator: ", "))")
            }
        default:
            throw Refusal(message: "\(prefix) runs on \(StepText.escaped(action.using)), which sand cannot run in a cache build; only JavaScript actions run there")
        }
        guard let main = action.main, !main.isEmpty else {
            throw Refusal(message: "\(prefix) names no runs.main to start")
        }
        for (key, condition) in [("pre-if", action.preIf), ("post-if", action.postIf)] {
            if let condition, !conditions.contains(normalized(condition)) {
                throw Refusal(message: "\(prefix) has \(key): \(StepText.escaped(condition)); sand understands only always(), success(), failure(), !cancelled() and cancelled() there")
            }
        }
        var inputs: [String: Input] = [:]
        var notes: [String] = []
        let given = Dictionary(with.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        for input in action.inputs {
            let declared = input.defaultValue
            var entry: Input
            if let value = given[input.name.lowercased()] {
                entry = Input(value: value)
            } else if let declared, declared.contains("${{") {
                let expression = normalized(declared)
                if tokenDefaults.contains(expression) {
                    entry = hasToken ? Input(value: "", token: true) : Input(value: "")
                } else if expression == jobStatus {
                    entry = Input(value: "success")
                } else {
                    entry = Input(value: "")
                    notes.append("\(prefix) input \(StepText.escaped(input.name)) defaults to \(StepText.escaped(declared)), which sand does not evaluate; it is left empty")
                }
            } else if forcedOff.contains(input.name.lowercased()), declared?.trimmingCharacters(in: .whitespaces).lowercased() == "true" {
                entry = Input(value: "false", forced: true)
            } else {
                entry = Input(value: declared ?? "")
            }
            if input.required, entry.value.isEmpty, entry.token != true {
                if let declared, tokenDefaults.contains(normalized(declared)) {
                    throw Refusal(message: "\(prefix) input \(StepText.escaped(input.name)) is required and defaults to the github.com token, and sand has none; set host.caches.dotComTokenPath to a token file")
                }
                throw Refusal(message: "\(prefix) input \(StepText.escaped(input.name)) is required and has no value; write it under with")
            }
            inputs[input.name] = entry
        }
        let declaredNames = Set(action.inputs.map { $0.name.lowercased() })
        let unknown = with.keys.filter { !declaredNames.contains($0.lowercased()) }.sorted()
        for name in unknown {
            inputs[name] = Input(value: with[name] ?? "")
        }
        if !unknown.isEmpty {
            let valid = action.inputs.map { "'\(StepText.escaped($0.name))'" }.joined(separator: ", ")
            notes.append("\(prefix): Unexpected input(s) \(unknown.map { "'\(StepText.escaped($0))'" }.joined(separator: ", ")), valid inputs are [\(valid)]")
        }
        return ToolCacheStepCheck(inputs: inputs, notes: notes)
    }

    // ${{ a  ==  b }} and ${{a == b}} are the same expression.
    static func normalized(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if value.hasPrefix("${{"), !value.hasPrefix("${{ ") {
            value = "${{ " + value.dropFirst(3)
        }
        if value.hasSuffix("}}"), !value.hasSuffix(" }}") {
            value = value.dropLast(2) + " }}"
        }
        return value
    }
}

// Inputs a cache build refuses whatever the action: credentials, and the inputs that set up a package registry with
// credentials. A cache's contents reach every job that takes it.
enum ToolCacheStepInputRules {
    static let credentialParts = ["token", "password", "passphrase", "secret", "private-key", "credential"]
    static let registryInputs: Set<String> = ["source-url", "registry-url", "server-id", "mvn-server-credentials"]

    static func issues(cache: String, number: Int, uses: String, with: [String: String]) -> [String] {
        let prefix = "toolCaches.\(cache) step \(number): \(uses) input"
        return with.keys.sorted().compactMap { input in
            let lower = input.lowercased()
            if registryInputs.contains(lower) {
                return "\(prefix) \(input) sets up a package registry with credentials; a cache build has none to give it, so leave this to the job's own setup step"
            }
            if credentialParts.contains(where: lower.contains) {
                return "\(prefix) \(input) holds a credential; a cache's contents reach every job that takes it, so leave this to the job's own setup step"
            }
            return nil
        }
    }
}

// What the driver reads from the share. It never holds the token: an input that gets it is only named, and the
// driver reads the token from a file sand writes over SSH standard input onto the builder's own disk.
struct ToolCacheDriverInput: Codable, Sendable, Equatable {
    struct Step: Codable, Sendable, Equatable {
        let number: Int
        let uses: String
        let repository: String
        let ref: String
        let archive: String
        let path: String
        let node: String
        let main: String
        let pre: String?
        let post: String?
        let preIf: String
        let postIf: String
        let inputs: [String: String]
        let tokenInputs: [String]
    }

    let os: String
    // RUNNER_TOOL_CACHE for the steps; without it, the volume's hostedtoolcache.
    var toolCache: String? = nil
    let env: [String: String]
    let steps: [Step]

    init(os: String, toolCache: String? = nil, env: [String: String], steps: [Step]) {
        self.os = os
        self.toolCache = toolCache
        self.env = env
        self.steps = steps
    }
}

// The runner of the builder's platform, whose bundled Node runs the steps, as the runner itself would start them.
// The builder never sees the runner tree that job VMs link to: only the one node binary each step needs goes into the
// build's own share.
struct ToolCacheRunnerTree: Sendable {
    let version: String
    // externals/<name>/bin/node, by <name>: node20, node24.
    let bundled: [String]
    let copyNode: @Sendable (_ node: String, _ destination: URL) throws -> Void

    static func isNodeBinary(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 4, parts[0] == "externals", parts[1].hasPrefix("node"), parts[2] == "bin", parts[3] == "node" else {
            return nil
        }
        return parts[1]
    }

    // The verified runner archive in host.caches.runner, as VMs get it, read from its unpacked tree when one is there
    // and streamed from the archive otherwise.
    static func verified(folder: String, for builder: ToolCachePlatform) async throws -> ToolCacheRunnerTree {
        let platform = builder.runnerAsset
        let tarball: (path: String, version: String, digest: String)
        do {
            let release = try await GitHubRunnerVersionResolver().latestRelease()
            let asset = RunnerAsset(platform: platform, version: release.version)
            guard let digest = release.digests[asset.name] else {
                throw RunnerCacheError.missingDigest(asset.name)
            }
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let path = try await RunnerCache().verifiedTarball(directory: folder, asset: asset, digest: digest)
            tarball = (path, release.version, digest)
        } catch {
            guard let cached = RunnerCache.newestVerifiedTarball(directory: folder, platform: platform) else {
                throw error
            }
            tarball = cached
        }
        let externals = URL(fileURLWithPath: folder)
            .appendingPathComponent(RunnerCache.treeName(platform: platform, version: tarball.version, digest: tarball.digest))
            .appendingPathComponent("externals")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: externals.path) {
            let bundled = names.filter { isNodeBinary("externals/\($0)/bin/node") != nil && FileManager.default.isExecutableFile(atPath: externals.appendingPathComponent("\($0)/bin/node").path) }
            return ToolCacheRunnerTree(version: tarball.version, bundled: bundled.sorted()) { node, destination in
                let source = externals.appendingPathComponent("\(node)/bin/node").path
                try? FileManager.default.removeItem(at: destination)
                if ToolCacheDisk.systemClone(source: source, destination: destination.path) != 0 {
                    try FileManager.default.copyItem(atPath: source, toPath: destination.path)
                }
            }
        }
        let archive = URL(fileURLWithPath: tarball.path)
        let bundled = try TarFiles.read(archive: archive) { _ in false }.paths.compactMap(isNodeBinary)
        return ToolCacheRunnerTree(version: tarball.version, bundled: Array(Set(bundled)).sorted()) { node, destination in
            try TarFiles.extract(archive: archive, path: "externals/\(node)/bin/node", to: destination)
        }
    }
}

// Everything sand found out about a cache's steps on the Mac before the build takes a place.
struct ToolCachePreparedSteps: Sendable {
    struct Step: Sendable {
        let resolved: ToolCachePlan.Step
        let repository: String
        let ref: String
        let action: ToolCacheActionFile
        let check: ToolCacheStepCheck
        let archiveSHA256: String
    }

    let steps: [Step]
    let runner: ToolCacheRunnerTree

    var takesToken: Bool {
        steps.contains { $0.check.inputs.values.contains { $0.token == true } }
    }

    // The driver's Node is that of the first step; every step runs on its own.
    var driverNode: String {
        steps.first?.action.using ?? ""
    }

    func driverInput(env: [String: String], platform: ToolCachePlatform, cache: String) -> ToolCacheDriverInput {
        ToolCacheDriverInput(os: platform.runnerOS, toolCache: platform.buildToolFolder(for: cache), env: env, steps: steps.map { step in
            let inputs = step.check.inputs.filter { $0.value.token != true }.mapValues(\.value)
            let tokenInputs = step.check.inputs.filter { $0.value.token == true }.keys.sorted()
            return ToolCacheDriverInput.Step(
                number: step.resolved.number, uses: step.resolved.uses, repository: step.repository,
                ref: step.ref, archive: "actions/\(step.resolved.folder)-\(step.resolved.sha).tar.gz", path: step.resolved.path ?? "",
                node: step.action.using, main: step.action.main ?? "", pre: step.action.pre, post: step.action.post,
                preIf: step.action.preIf ?? "always()", postIf: step.action.postIf ?? "always()", inputs: inputs, tokenInputs: tokenInputs
            )
        })
    }
}
