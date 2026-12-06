import Foundation

// The top-level host section: what sand may take from this Mac. Each resource is a map of its limits, or unlimited.
struct HostConfig: Sendable, Equatable, Decodable {
    struct Memory: Sendable, Equatable, Decodable {
        var use: String?
        var reserve: String?
        var liveCheck: String?

        init(use: String? = nil, reserve: String? = nil, liveCheck: String? = nil) {
            self.use = use
            self.reserve = reserve
            self.liveCheck = liveCheck
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            use = try container.decodeHostText(.use)
            reserve = try container.decodeHostText(.reserve)
            liveCheck = try container.decodeHostText(.liveCheck)
        }

        private enum CodingKeys: String, CodingKey {
            case use, reserve, liveCheck
        }
    }

    struct Disk: Sendable, Equatable, Decodable {
        var use: String?
        var reserve: String?

        init(use: String? = nil, reserve: String? = nil) {
            self.use = use
            self.reserve = reserve
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            use = try container.decodeHostText(.use)
            reserve = try container.decodeHostText(.reserve)
        }

        private enum CodingKeys: String, CodingKey {
            case use, reserve
        }
    }

    struct Cores: Sendable, Equatable, Decodable {
        var use: String?
        var reserve: String?

        init(use: String? = nil, reserve: String? = nil) {
            self.use = use
            self.reserve = reserve
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            use = try container.decodeHostText(.use)
            reserve = try container.decodeHostText(.reserve)
        }

        private enum CodingKeys: String, CodingKey {
            case use, reserve
        }
    }

    // Where sand keeps its caches on this Mac, once for every VM.
    struct Caches: Sendable, Equatable, Decodable {
        static let defaultRunner = "~/.cache/sand/actions-runner"
        static let defaultTools = "~/.cache/sand/tool-cache"

        var runner: String?
        var tools: String?
        // A github.com token file, used on the Mac to fetch action archives.
        var dotComTokenPath: String?

        init(runner: String? = nil, tools: String? = nil, dotComTokenPath: String? = nil) {
            self.runner = runner
            self.tools = tools
            self.dotComTokenPath = dotComTokenPath
        }
    }

    var memory: HostResource<Memory>?
    var cores: HostResource<Cores>?
    var disk: HostResource<Disk>?
    var caches: Caches?

    init(memory: HostResource<Memory>? = nil, cores: HostResource<Cores>? = nil, disk: HostResource<Disk>? = nil, caches: Caches? = nil) {
        self.memory = memory
        self.cores = cores
        self.disk = disk
        self.caches = caches
    }
}

enum HostResource<Limits: Sendable & Equatable & Decodable>: Sendable, Equatable, Decodable {
    case unlimited
    case limited(Limits)
    // Text other than unlimited, which the validator refuses.
    case invalid(String)

    static var unlimitedText: String {
        "unlimited"
    }

    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decodeHostText() {
            self = text.trimmingCharacters(in: .whitespaces).lowercased() == Self.unlimitedText ? .unlimited : .invalid(text)
            return
        }
        self = .limited(try Limits(from: decoder))
    }

    var limits: Limits? {
        if case let .limited(limits) = self {
            return limits
        }
        return nil
    }
}

extension SingleValueDecodingContainer {
    // A YAML scalar as written, whether it reads as text, a number or a boolean.
    func decodeHostText() throws -> String {
        if let text = try? decode(String.self) {
            return text
        }
        if let number = try? decode(Int.self) {
            return String(number)
        }
        if let number = try? decode(Double.self) {
            return String(number)
        }
        return String(try decode(Bool.self))
    }
}

extension KeyedDecodingContainer {
    func decodeHostText(_ key: Key) throws -> String? {
        guard contains(key), !(try decodeNil(forKey: key)) else {
            return nil
        }
        return try superDecoder(forKey: key).singleValueContainer().decodeHostText()
    }
}
