import CryptoKit
import Foundation

// The config file's bytes as they were read once, so that what is checked, hashed and served is the same content.
struct ConfigSnapshot: Sendable, Equatable {
    let path: String
    let data: Data
    let sha256: String

    init(path: String, data: Data) {
        self.path = path
        self.data = data
        sha256 = ConfigFile.sha256(data)
    }

    var shortSHA: String {
        String(sha256.prefix(8))
    }
}

enum ConfigRead: Sendable, Equatable {
    case missing
    case unreadable(String)
    case present(ConfigSnapshot)
}

enum ConfigFile {
    static func read(path: String) -> ConfigRead {
        let expanded = Config.expandPath(path)
        guard FileManager.default.fileExists(atPath: expanded) else {
            return .missing
        }
        do {
            return .present(ConfigSnapshot(path: expanded, data: try Data(contentsOf: URL(fileURLWithPath: expanded))))
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable(fileErrorReason(error))
        }
    }

    static func readForCommand(path: String) throws -> ConfigSnapshot {
        let expanded = Config.expandPath(path)
        switch read(path: expanded) {
        case .missing:
            throw CommandFailure(problems: ["config file not found: \(expanded)"])
        case .unreadable(let reason):
            throw CommandFailure(problems: ["cannot read \(expanded): \(reason)"])
        case .present(let snapshot):
            return snapshot
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
