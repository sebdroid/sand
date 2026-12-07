import Foundation

// The App sand acts as, named the way the config names it. GitHub takes either name as the token's issuer,
// but sand cannot tell that an App ID and a client ID belong to the same App, so they are two Apps here.
enum GitHubApp: Sendable, Hashable, Codable, CustomStringConvertible {
    case appId(Int)
    case clientId(String)

    // A client ID wins when both are given, as the token's issuer.
    init?(appId: Int?, clientId: String?) {
        if let clientId {
            self = .clientId(clientId)
        } else if let appId {
            self = .appId(appId)
        } else {
            return nil
        }
    }

    var description: String {
        switch self {
        case let .appId(id):
            String(id)
        case let .clientId(id):
            id
        }
    }

    private enum CodingKeys: String, CodingKey {
        case appId, clientId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let clientId = try container.decodeIfPresent(String.self, forKey: .clientId) {
            self = .clientId(clientId)
        } else {
            self = .appId(try container.decode(Int.self, forKey: .appId))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .appId(id):
            try container.encode(id, forKey: .appId)
        case let .clientId(id):
            try container.encode(id, forKey: .clientId)
        }
    }
}
