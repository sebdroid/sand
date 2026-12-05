import Foundation

// Where a command looks for its config when --config is not given: ./sand.yml, then config.yml in sand's config
// folder, which follows the XDG Base Directory Specification.
struct ConfigLookup: Sendable {
    static let help = "Config file. Without it, ./sand.yml if that exists, otherwise config.yml in $XDG_CONFIG_HOME/sand or ~/.config/sand."

    var currentDirectory: String = FileManager.default.currentDirectoryPath
    var accountHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    var environment: [String: String] = ProcessInfo.processInfo.environment

    // The specification falls back to $HOME/.config, the folder a shell's ~/.config names. homeDirectoryForCurrentUser
    // ignores $HOME, so it is only used when $HOME is not an absolute path.
    // A relative XDG_CONFIG_HOME is invalid under the specification and is ignored.
    var folder: String {
        if let base = environment["XDG_CONFIG_HOME"], base.hasPrefix("/") {
            return (base as NSString).appendingPathComponent("sand")
        }
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? accountHome
        return (home as NSString).appendingPathComponent(".config/sand")
    }

    var places: [String] {
        [
            (currentDirectory as NSString).appendingPathComponent("sand.yml"),
            (folder as NSString).appendingPathComponent("config.yml"),
        ]
    }
}

enum ConfigLocation: Equatable, Sendable {
    case given(String)
    case found(String)
    case notFound([String])

    static func lookup(_ given: String?, in lookup: ConfigLookup = ConfigLookup()) -> ConfigLocation {
        if let given {
            return .given(given)
        }
        let places = lookup.places
        guard let found = places.first(where: isFile) else {
            return .notFound(places)
        }
        return .found(found)
    }

    private static func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    var looked: String {
        switch self {
        case .given(let path), .found(let path):
            return path
        case .notFound(let places):
            return places.joined(separator: " or ")
        }
    }

    // The path to load, or the failure a command reports when the lookup found nothing.
    func path(exitCode: Int32 = CommandFailure(problems: []).exitCode) throws -> String {
        switch self {
        case .given(let path), .found(let path):
            return path
        case .notFound:
            throw CommandFailure(problems: ["config file not found: looked for \(looked)"], exitCode: exitCode)
        }
    }

    // The path a found config is carried by, so a reload's new process runs the same file without looking again.
    func restartArguments(_ arguments: [String]) -> [String] {
        guard case .found(let path) = self else {
            return arguments
        }
        return arguments + ["--config", path]
    }
}
