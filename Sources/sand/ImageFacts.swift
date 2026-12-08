import Foundation
import Synchronization

// What sand has learned about one image from booting VMs of it, kept across runs in
// ~/.local/state/sand/images/<key>.json.
struct ImageFacts: Codable, Equatable, Sendable {
    struct RunnerCache: Codable, Equatable, Sendable {
        enum Mount: String, Codable, Sendable {
            case ownTag = "own-tag"
            case defaultTag = "default-tag"
            case copy
        }

        var mount: Mount
        var code: Int32
        var message: String
        var since: Date
        var sandVersion: String
        var failures: Int
        // Boots in a row on the default tag whose shared folder never appeared, counted while mount is default-tag.
        var defaultTagFailures: Int?
    }

    // How a cache image's volume fared in a VM of this image: ok, or why it did not mount. A failure holds for the
    // cache image and this Mac's macOS as they were then.
    struct ToolCacheMount: Codable, Equatable, Sendable {
        var result: String
        var image: ToolCacheDisk.Stamp
        var hostOSBuild: String
    }

    var runnerCache: RunnerCache?
    var macOS: String?
    var os: String?
    var sudo: Bool?
    // ok, or what keeps the guest's own disk from growing while a cache disk is attached.
    var grow: String?
    // By cache image path.
    var toolCacheMount: [String: ToolCacheMount]?

    init(runnerCache: RunnerCache? = nil, macOS: String? = nil, os: String? = nil, sudo: Bool? = nil, grow: String? = nil, toolCacheMount: [String: ToolCacheMount]? = nil) {
        self.runnerCache = runnerCache
        self.macOS = macOS
        self.os = os
        self.sudo = sudo
        self.grow = grow
        self.toolCacheMount = toolCacheMount
    }

    // A macOS guest prints its product version, a Linux guest the ID and VERSION_ID of /etc/os-release.
    static let versionCommand = "if v=$(sw_vers -productVersion 2> /dev/null); then printf \"version=%s\\n\" \"$v\"; else (. /etc/os-release && printf \"version=%s %s\\n\" \"$ID\" \"$VERSION_ID\"); fi"

    // Run on every boot, before the runner step.
    static let stepCommand = [
        "printf \"os=%s\\n\" \"$(uname)\"",
        versionCommand,
        "if sudo -n true 2> /dev/null; then echo sudo=yes; else echo sudo=no; fi",
    ].joined(separator: "; ")

    // The version line of a command's output: the last one, since a login profile may print before it. nil when empty.
    static func version(in output: String) -> String? {
        let line = output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("version=") }
        let value = line.map { $0.dropFirst("version=".count).trimmingCharacters(in: .whitespaces) }
        return value?.isEmpty == false ? value : nil
    }

    // What the image runs for a route of this guest; nil when the facts do not say, or say another guest's.
    func system(for guest: GuestOS) -> String? {
        guest == .macos ? macOS : os
    }

    var knowsSystem: Bool {
        macOS != nil || os != nil
    }

    // The system check prints its sudo line whatever the guest says of its system, so a guest that names none, such as a
    // Linux without /etc/os-release, still counts as read.
    var systemChecked: Bool {
        knowsSystem || sudo != nil
    }

    // A macOS guest gives its product version, a Linux guest the ID and VERSION_ID of /etc/os-release.
    mutating func read(stepOutput: String) {
        var values: [String: String] = [:]
        for line in stepOutput.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else {
                continue
            }
            values[String(line[..<equals])] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        if let version = values["version"], !version.isEmpty {
            if values["os"] == "Darwin" {
                macOS = version
            } else {
                os = version
            }
        }
        switch values["sudo"] {
        case "yes": sudo = true
        case "no": sudo = false
        default: break
        }
    }

    static let ownTagRetry: TimeInterval = 7 * 24 * 3_600

    // Why the implicit github stays off the image: with a cache disk attached, sand grows the guest's disk, which needs
    // passwordless sudo and a container nothing follows. nil while the facts allow it or are not known.
    var implicitGithubRefusal: String? {
        guard let sudo else {
            return nil
        }
        return sudo ? grow.flatMap { ToolCacheGuest.Grow.describesImage($0) ? $0 : nil } : "no passwordless sudo"
    }

    // Why the cache image did not mount in a VM of this image, while that still holds.
    func toolCacheMountFailure(image: String, stamp: ToolCacheDisk.Stamp, hostOSBuild: String) -> String? {
        guard let mount = toolCacheMount?[image], mount.result != "ok", mount.image == stamp, mount.hostOSBuild == hostOSBuild else {
            return nil
        }
        return mount.result
    }

    // A way the own tag was given up for holds until sand's version changes or a week has passed since; a new image
    // has another key, so it starts from the own tag too.
    func ownTagGivenUp(now: Date, sandVersion: String) -> RunnerCache? {
        guard let runnerCache, runnerCache.mount != .ownTag, runnerCache.sandVersion == sandVersion,
              now.timeIntervalSince(runnerCache.since) < Self.ownTagRetry else {
            return nil
        }
        return runnerCache
    }
}

struct ImageFactsStore: Sendable {
    let directory: URL
    let sandVersion: String
    var now: @Sendable () -> Date = { Date() }

    static func standard(stateDirectory: URL) -> ImageFactsStore {
        ImageFactsStore(directory: stateDirectory.appendingPathComponent("images", isDirectory: true), sandVersion: runningSandVersion)
    }

    // sand has no release number of its own, so a build is told apart by its executable.
    static let runningSandVersion: String = {
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int else {
            return "unknown"
        }
        return "build-\(Int(modified.timeIntervalSince1970))-\(size)"
    }()

    // The image's manifest digest, read from the tag folder Tart links to it, or for a local VM or an image without one,
    // its name and the time its config.json was written.
    static func key(for source: Config.VMSource, detector: GuestOSDetector) -> String? {
        guard let config = detector.configURL(for: source) else {
            return nil
        }
        let folder = config.deletingLastPathComponent().resolvingSymlinksInPath().lastPathComponent
        if source.type == .oci, folder.hasPrefix("sha256:") {
            return safe(folder)
        }
        guard let modified = (try? config.resolvingSymlinksInPath().resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return nil
        }
        return safe("\(source.resolvedSource)-\(Int(modified.timeIntervalSince1970))")
    }

    private static func safe(_ key: String) -> String {
        String(key.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "_" }.prefix(200))
    }

    func load(_ key: String) -> ImageFacts? {
        guard let data = try? Data(contentsOf: file(key)) else {
            return nil
        }
        return try? Self.decoder.decode(ImageFacts.self, from: data)
    }

    // Every VM of a run updates the same files, so a change reads and writes under one lock.
    func update(_ key: String, _ change: (inout ImageFacts) -> Void) -> ImageFacts {
        Self.lock.withLock { _ in
            var facts = load(key) ?? ImageFacts()
            change(&facts)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Self.encoder.encode(facts).write(to: file(key), options: .atomic)
            } catch {}
            return facts
        }
    }

    // The own tag's outcome on one boot. Only a failure the image causes is kept, and only once two boots in a row
    // failed the same way; any other outcome starts the count again. Returns the facts' runner cache part.
    @discardableResult
    func recordOwnTag(_ key: String, code: Int32, message: String, storedAs mount: ImageFacts.RunnerCache.Mount?) -> ImageFacts.RunnerCache? {
        let now = now()
        return update(key) { facts in
            guard let mount else {
                facts.runnerCache = .init(mount: .ownTag, code: code, message: message, since: now, sandVersion: sandVersion, failures: 0)
                return
            }
            let previous = facts.runnerCache
            let failures = previous?.mount == .ownTag && previous?.code == code ? (previous?.failures ?? 0) + 1 : 1
            facts.runnerCache = .init(mount: failures >= 2 ? mount : .ownTag, code: code, message: message, since: now, sandVersion: sandVersion, failures: failures)
        }.runnerCache
    }

    // A boot on the default tag. When its shared folder did not appear on two boots in a row, the image gets the copy
    // until it changes, so later boots do not wait for a folder that does not come; any other outcome starts the count
    // again. Returns the facts' runner cache part.
    @discardableResult
    func recordDefaultTag(_ key: String, folderMissing: Bool, code: Int32, message: String) -> ImageFacts.RunnerCache? {
        let now = now()
        return update(key) { facts in
            guard var runnerCache = facts.runnerCache, runnerCache.mount == .defaultTag else {
                return
            }
            guard folderMissing else {
                runnerCache.defaultTagFailures = nil
                facts.runnerCache = runnerCache
                return
            }
            let failures = (runnerCache.defaultTagFailures ?? 0) + 1
            if failures >= 2 {
                facts.runnerCache = .init(mount: .copy, code: code, message: message, since: now, sandVersion: sandVersion, failures: failures)
            } else {
                runnerCache.defaultTagFailures = failures
                facts.runnerCache = runnerCache
            }
        }.runnerCache
    }

    private func file(_ key: String) -> URL {
        directory.appendingPathComponent("\(key).json")
    }

    // The system the last VM of a source said it runs, kept by source rather than by image, so that a route keeps its
    // version label through a pull that brings a new copy until a VM of that copy says its own.
    struct LastSystem: Codable, Equatable, Sendable {
        var macOS: String?
        var os: String?

        var facts: ImageFacts {
            ImageFacts(macOS: macOS, os: os)
        }
    }

    private func lastSystemFile(_ source: Config.VMSource) -> URL {
        directory.appendingPathComponent("last-system", isDirectory: true).appendingPathComponent("\(Self.safe("\(source.type.rawValue)-\(source.resolvedSource)")).json")
    }

    func recordSystem(source: Config.VMSource, facts: ImageFacts) {
        guard facts.knowsSystem else {
            return
        }
        let file = lastSystemFile(source)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(LastSystem(macOS: facts.macOS, os: facts.os)).write(to: file, options: .atomic)
        } catch {}
    }

    func lastSystem(for source: Config.VMSource) -> LastSystem? {
        guard let data = try? Data(contentsOf: lastSystemFile(source)) else {
            return nil
        }
        return try? Self.decoder.decode(LastSystem.self, from: data)
    }

    // A route's version label from the facts of the image as it is now, or else from what the last copy of the same
    // source ran. A guest sand cannot tell counts as macOS here, as it does for the route's OS label.
    func routeVersion(_ vm: Config.VM, guest: GuestOS?, detector: GuestOSDetector) -> RouteVersion {
        let os = guest ?? .macos
        if let facts = Self.key(for: vm.source, detector: detector).flatMap(load), facts.systemChecked {
            return .known(facts.system(for: os).flatMap { VersionLabel.label(os: os, system: $0) })
        }
        guard let last = lastSystem(for: vm.source), let label = last.facts.system(for: os).flatMap({ VersionLabel.label(os: os, system: $0) }) else {
            return .unknown
        }
        return .lastKnown(label)
    }

    // What sand knows now of each route's version; with no store, no route carries or waits for one.
    static func versionReader(_ store: ImageFactsStore?, detector: GuestOSDetector) -> RouteVersionReader {
        guard let store else {
            return { _, _ in .known(nil) }
        }
        return { store.routeVersion($0, guest: $1, detector: detector) }
    }

    private static let lock = Mutex(())

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

// Which unpacked runner each VM booted with, in ~/.local/state/sand/runner-trees/<vm>.json, so a tree is not removed
// while a VM still links into it, across a reload or a restart. Tart's list does not show a VM's shared folders.
//
// A VM's file is written only once its clone exists, because a file whose VM Tart does not list is taken as left
// over. Until then the tree is reserved in memory, which covers the time from choosing the tree to the clone.
struct RunnerTreeFiles: Sendable {
    struct Record: Codable, Equatable {
        let tree: String
    }

    let directory: URL
    // The names of the VMs Tart lists, or nil when they cannot be read.
    let listVMs: @Sendable () async -> Set<String>?
    private let reserved = Reservations()

    init(directory: URL, listVMs: @escaping @Sendable () async -> Set<String>?) {
        self.directory = directory
        self.listVMs = listVMs
    }

    static func standard(stateDirectory: URL, tart: Tart) -> RunnerTreeFiles {
        RunnerTreeFiles(directory: stateDirectory.appendingPathComponent("runner-trees", isDirectory: true)) {
            (try? await tart.list()).map { Set($0.map(\.name)) }
        }
    }

    func reserve(vm: String, tree: String) {
        reserved.trees.withLock { $0[vm] = tree }
    }

    func release(vm: String) {
        reserved.trees.withLock { $0[vm] = nil }
    }

    // Called once the VM's clone exists: the reserved tree moves to the VM's file.
    func record(vm: String) {
        guard let tree = reserved.trees.withLock({ $0[vm] }) else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(Record(tree: tree)).write(to: file(vm), options: .atomic)
        } catch {}
        release(vm: vm)
    }

    func remove(vm: String) {
        try? FileManager.default.removeItem(at: file(vm))
    }

    // The trees reserved by VMs that are being cloned and those named by a VM that still exists. A file whose VM is
    // gone is removed; when Tart cannot be asked, every named tree is kept. The reservations are read before the files
    // and the files before Tart's list, so a VM moving from one to the next in between is still seen.
    func inUse() async -> Set<String> {
        var trees = Set(reserved.trees.withLock { $0.values })
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".json") }
        guard !files.isEmpty else {
            return trees
        }
        let listed = await listVMs()
        for file in files {
            let vm = String(file.dropLast(".json".count))
            if let listed, !listed.contains(vm) {
                remove(vm: vm)
                continue
            }
            if let data = try? Data(contentsOf: directory.appendingPathComponent(file)), let record = try? JSONDecoder().decode(Record.self, from: data) {
                trees.insert(record.tree)
            }
        }
        return trees
    }

    private func file(_ vm: String) -> URL {
        directory.appendingPathComponent("\(vm).json")
    }

    private final class Reservations: Sendable {
        let trees = Mutex<[String: String]>([:])
    }
}
