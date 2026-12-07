import Foundation

extension Config {
    // One entry of the top-level toolCaches map, keyed by the cache's name. false, true, an empty entry and a map are
    // told apart, because false turns the built-in github off and an empty github is the built-in as it is.
    enum ToolCacheEntry: Decodable, Equatable, Sendable {
        case off
        case on
        case empty
        case defined(ToolCacheDefinition)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .empty
            } else if let flag = try? container.decode(Bool.self) {
                // YAML 1.1 also reads off, no, on and yes as booleans; only true and false are meant as such here.
                let text = (try? container.decode(String.self)) ?? ""
                guard ["true", "false"].contains(text.lowercased()) else {
                    throw DecodingError.dataCorruptedError(in: container, debugDescription: "expected a map, false or nothing, found \(text)")
                }
                self = flag ? .on : .off
            } else {
                let definition = try container.decode(ToolCacheDefinition.self)
                self = definition == ToolCacheDefinition() ? .empty : .defined(definition)
            }
        }

        var definition: ToolCacheDefinition? {
            if case .defined(let definition) = self {
                return definition
            }
            return nil
        }
    }

    // What one cache holds and gives jobs, as written. The name is the map's key.
    struct ToolCacheDefinition: Decodable, Equatable, Sendable {
        struct Tools: Decodable, Equatable, Sendable {
            var add: [String: [String]]?
            var remove: [String: [String]]?
        }

        struct Actions: Decodable, Equatable, Sendable {
            var add: [String]?
            var remove: [String]?
        }

        // A setup action run in the builder. with values are scalars, which YAML gives as text.
        struct Step: Decodable, Equatable, Sendable {
            var uses: String
            var with: [String: String]?
        }

        var from: String?
        var tools: Tools?
        var actions: Actions?
        var steps: [Step]?
        var script: String?
        var env: [String: String]?
        var commands: [String: String]?
        var refresh: String?
        var buildTimeout: String?
        var image: String?

        init(
            from: String? = nil,
            tools: Tools? = nil,
            actions: Actions? = nil,
            steps: [Step]? = nil,
            script: String? = nil,
            env: [String: String]? = nil,
            commands: [String: String]? = nil,
            refresh: String? = nil,
            buildTimeout: String? = nil,
            image: String? = nil
        ) {
            self.from = from
            self.tools = tools
            self.actions = actions
            self.steps = steps
            self.script = script
            self.env = env
            self.commands = commands
            self.refresh = refresh
            self.buildTimeout = buildTimeout
            self.image = image
        }

        // The keys that only a cache sand builds reads, in the order the README lists them.
        var builderKeysSet: [String] {
            [
                ("from", from != nil), ("tools", tools != nil), ("actions", actions != nil), ("steps", steps != nil),
                ("script", script != nil), ("refresh", refresh != nil), ("buildTimeout", buildTimeout != nil),
            ].filter(\.1).map(\.0)
        }
    }

    // The tool caches a VM takes, once a VM's list is resolved against the map: the cache's name, the definition with
    // the built-in github filled in, and the image a VM clones.
    struct ToolCache: Equatable, Sendable {
        let name: String
        let definition: ToolCacheDefinition
        let image: String
        // host.caches.dotComTokenPath, the one token file builds use.
        let dotComTokenPath: String?

        init(name: String, definition: ToolCacheDefinition = ToolCacheDefinition(), image: String, dotComTokenPath: String? = nil) {
            self.name = name
            self.definition = definition
            self.image = image
            self.dotComTokenPath = dotComTokenPath
        }

        // A cache with image set is made by hand and used as it is.
        var builds: Bool {
            definition.image == nil
        }

        // The image a VM of the platform clones. A built cache keeps one image per platform side by side in its folder,
        // and a hand-made image is a macOS disk, so Linux guests have none.
        func image(for platform: ToolCachePlatform) -> String? {
            if platform == .macOS {
                return image
            }
            guard builds else {
                return nil
            }
            return ((image as NSString).deletingLastPathComponent as NSString).appendingPathComponent(platform.imageName)
        }
    }

    // The toolCaches map with what the VMs' lists need to resolve against it: where built images go and the token file.
    struct ToolCacheCatalog: Equatable, Sendable {
        static let builtIn = "github"
        static let maxPerVM = 4
        static let defaultBuildTimeout = "90m"

        let entries: [String: ToolCacheEntry]
        let root: String
        let dotComTokenPath: String?

        init(entries: [String: ToolCacheEntry] = [:], root: String = Config.expandPath(HostConfig.Caches.defaultTools), dotComTokenPath: String? = nil) {
            self.entries = entries
            self.root = root
            self.dotComTokenPath = dotComTokenPath
        }

        var builtInOff: Bool {
            entries[Self.builtIn] == .off
        }

        // A runner type that lists no caches takes github, or none when github is off. A list replaces that as a whole.
        func names(_ written: [String]?) -> [String] {
            written ?? (builtInOff ? [] : [Self.builtIn])
        }

        // nil for a name the map does not define, and for github while it is off.
        func resolve(_ name: String) -> ToolCache? {
            let definition: ToolCacheDefinition
            switch entries[name] {
            case .defined(let written):
                definition = written
            case .empty, .on, nil:
                guard name == Self.builtIn, entries[name] != .on else {
                    return nil
                }
                definition = ToolCacheDefinition()
            case .off:
                return nil
            }
            let image = definition.image ?? (root as NSString).appendingPathComponent("\(name)/\(ToolCachePlatform.macOS.imageName)")
            return ToolCache(name: name, definition: definition, image: image, dotComTokenPath: dotComTokenPath)
        }

        // Unknown names are left out; validation names them.
        func resolve(list written: [String]?) -> [ToolCache] {
            var seen = Set<String>()
            return names(written).filter { seen.insert($0).inserted }.compactMap(resolve)
        }

        // Every cache a list could name, github first, then by name, which is also the order builds are tied in.
        var definedNames: [String] {
            let written = entries.filter { $0.value != .off }.keys.filter { $0 != Self.builtIn }.sorted()
            return (builtInOff ? [] : [Self.builtIn]) + written
        }
    }
}

// toolCaches as written: a map, or the earlier list form, which ConfigKeys refuses with its own line.
struct ToolCacheMap: Decodable, Equatable, Sendable {
    let entries: [String: Config.ToolCacheEntry]

    init(entries: [String: Config.ToolCacheEntry] = [:]) {
        self.entries = entries
    }

    private struct Anything: Decodable {
        init(from decoder: Decoder) throws {}
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if (try? container.decode([Anything].self)) != nil || container.decodeNil() {
            entries = [:]
        } else {
            entries = try container.decode([String: Config.ToolCacheEntry].self)
        }
    }
}
