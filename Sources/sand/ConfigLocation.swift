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
    // unread: the later places that also hold a file sand does not read, none of them the found file reached another way.
    case found(String, unread: [String])
    case notFound([String])

    static func lookup(_ given: String?, in lookup: ConfigLookup = ConfigLookup()) -> ConfigLocation {
        if let given {
            return .given(given)
        }
        let places = lookup.places
        let files = places.filter(isFile)
        guard let found = files.first else {
            return .notFound(places)
        }
        var seen: Set<String> = [identity(found)]
        return .found(found, unread: files.dropFirst().filter { seen.insert(identity($0)).inserted })
    }

    // Two paths name one file when they reach the same inode, through a link or a hard link. A path that cannot be read
    // stands for itself.
    private static func identity(_ path: String) -> String {
        var info = stat()
        return stat(path, &info) == 0 ? "\(info.st_dev):\(info.st_ino)" : path
    }

    private static func isFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    var looked: String {
        switch self {
        case .given(let path), .found(let path, _):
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
        case .given(let path), .found(let path, _):
            return path
        case .notFound:
            throw CommandFailure(problems: ["config file not found: looked for \(looked)"], exitCode: exitCode)
        }
    }

    // The path a found config is carried by, so a reload's new process runs the same file without looking again.
    func restartArguments(_ arguments: [String]) -> [String] {
        guard case .found(let path, _) = self else {
            return arguments
        }
        return arguments + ["--config", path]
    }

    // Said by run, validate and doctor when sand found its config by itself and a later place holds a file too, so
    // nobody edits a file sand does not read. A given path never has one, which keeps a reload's restart and the
    // validate that checks a reload's candidate out of it.
    var unreadWarning: String? {
        guard case .found(let path, let unread) = self, let last = unread.last else {
            return nil
        }
        if unread.count == 1 {
            return "\(last) is also a config file, but sand runs \(path); remove one of them."
        }
        return "\(unread.dropLast().joined(separator: ", ")) and \(last) are also config files, but sand runs \(path); keep only one of them."
    }

    var unreadIssues: [ConfigValidationIssue] {
        unreadWarning.map { [ConfigValidationIssue(severity: .warning, message: $0)] } ?? []
    }
}
