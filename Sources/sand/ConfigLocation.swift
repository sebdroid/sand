import Foundation

// Where a command looks for its config when --config is not given: ./sand.yml, then config.yml in sand's config
// folder, which follows the XDG Base Directory Specification, then sand.yml in the home folder.
struct ConfigLookup: Sendable {
    static let help = "Config file. Without it, ./sand.yml if that exists, otherwise config.yml in $XDG_CONFIG_HOME/sand or ~/.config/sand, otherwise ~/sand.yml."

    var currentDirectory: String = FileManager.default.currentDirectoryPath
    var accountHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    var environment: [String: String] = ProcessInfo.processInfo.environment

    // The folder a shell's ~ names. homeDirectoryForCurrentUser ignores $HOME, so it is only used when $HOME is not an
    // absolute path.
    var home: String {
        environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? accountHome
    }

    // The specification falls back to $HOME/.config. A relative XDG_CONFIG_HOME is invalid under it and is ignored.
    var folder: String {
        if let base = environment["XDG_CONFIG_HOME"], base.hasPrefix("/") {
            return (base as NSString).appendingPathComponent("sand")
        }
        return (home as NSString).appendingPathComponent(".config/sand")
    }

    // A place that is the same file as an earlier one, as when the current folder is the home, is listed once. The
    // folders are compared with their links resolved, since the current folder comes back resolved and $HOME may not.
    var places: [String] {
        var seen: Set<String> = []
        return [(currentDirectory, "sand.yml"), (folder, "config.yml"), (home, "sand.yml")].compactMap { folder, name in
            let resolved = URL(fileURLWithPath: folder).resolvingSymlinksInPath().appendingPathComponent(name).path
            return seen.insert(resolved).inserted ? (folder as NSString).appendingPathComponent(name) : nil
        }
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
            return Self.list(places)
        }
    }

    private static func list(_ places: [String]) -> String {
        guard let last = places.last, places.count > 1 else {
            return places.first ?? ""
        }
        return "\(places.dropLast().joined(separator: ", ")) or \(last)"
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
