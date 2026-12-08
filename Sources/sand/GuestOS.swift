import Foundation
import Synchronization

enum GuestOS: String, Codable, Sendable, CaseIterable {
    case macos
    case linux

    init?(configValue: String) {
        self.init(rawValue: configValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// Reads the config.json Tart keeps next to every pulled image and local VM. The layout is
// Tart's, not a documented interface, so anything unexpected means unknown.
struct GuestOSDetector: Sendable {
    static let maxConfigBytes = 1 << 20

    let tartHome: URL

    init(tartHome: URL) {
        self.tartHome = tartHome
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let home = environment["TART_HOME"], !home.isEmpty {
            tartHome = URL(fileURLWithPath: home, isDirectory: true)
        } else {
            tartHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tart", isDirectory: true)
        }
    }

    func guest(for vm: Config.VM) -> GuestOS? {
        vm.guestOverride ?? guest(for: vm.source)
    }

    func guest(for source: Config.VMSource) -> GuestOS? {
        configURL(for: source).flatMap(Self.guest(configAt:))
    }

    // A VM in Tart's list, read the way a local source is.
    func guest(vmNamed name: String) -> GuestOS? {
        guest(for: Config.VMSource(type: .local, image: nil, name: name))
    }

    // What `tart set --memory` gives the clone when ramGb is set, and otherwise the size the clone keeps from its image.
    func memoryMb(for vm: Config.VM) -> MemorySize {
        if let ramGb = vm.hardware?.ramGb {
            return .known(HostFacts.mb(gb: ramGb), from: .ramGb)
        }
        guard let url = configURL(for: vm.source) else {
            return .unreadable(vm.source.resolvedSource)
        }
        if Self.isMissing(url) {
            return vm.source.type == .oci ? .notPulled : .unreadable(url.path)
        }
        return Self.memoryMb(configAt: url).map { .known($0, from: .image) } ?? .unreadable(url.path)
    }

    // An OCI image Tart keeps no config.json for, the case memoryMb calls notPulled: only its pull can tell sand the
    // guest. A local VM or an image name that does not resolve is never waiting for a pull.
    func notPulled(_ vm: Config.VM) -> Bool {
        guard vm.source.type == .oci, let url = configURL(for: vm.source) else {
            return false
        }
        return Self.isMissing(url)
    }

    private static func isMissing(_ url: URL) -> Bool {
        !FileManager.default.fileExists(atPath: url.resolvingSymlinksInPath().path)
    }

    // What `tart set --cpu` gives the clone when cpuCores is set, and otherwise the count the clone keeps from its image.
    func cpuCount(for vm: Config.VM) -> Int? {
        if let cores = vm.hardware?.cpuCores {
            return max(0, cores)
        }
        return configURL(for: vm.source).flatMap(Self.cpuCount(configAt:))
    }

    func cpuCount(vmNamed name: String) -> Int? {
        configURL(for: Config.VMSource(type: .local, image: nil, name: name)).flatMap(Self.cpuCount(configAt:))
    }

    // Tart writes cpuCount as a whole number.
    static func cpuCount(configAt url: URL) -> Int? {
        guard let number = config(at: url)?["cpuCount"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let count = Int(exactly: number), count > 0, count <= 4096 else {
            return nil
        }
        return count
    }

    // The size a VM in Tart's list runs with.
    func memoryMb(vmNamed name: String) -> Int? {
        configURL(for: Config.VMSource(type: .local, image: nil, name: name)).flatMap(Self.memoryMb(configAt:))
    }

    func configURL(for source: Config.VMSource) -> URL? {
        let components: [String]
        switch source.type {
        case .oci:
            guard let image = source.image, let path = Self.ociCachePath(image) else {
                return nil
            }
            components = ["cache", "OCIs"] + path
        case .local:
            guard let name = source.name, Self.isPlainComponent(name) else {
                return nil
            }
            components = ["vms", name]
        }
        return (components + ["config.json"]).reduce(tartHome) { $0.appendingPathComponent($1) }
    }

    // Mirrors Tart's RemoteName: host (':' encoded), namespace, then the tag (default latest) or digest.
    static func ociCachePath(_ image: String) -> [String]? {
        let name = Tart.normalizeOCI(image.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let slash = name.firstIndex(of: "/") else {
            return nil
        }
        let host = name[..<slash].replacingOccurrences(of: ":", with: "%3A")
        var repository = String(name[name.index(after: slash)...])
        let reference: String
        if let at = repository.firstIndex(of: "@") {
            reference = String(repository[repository.index(after: at)...])
            repository = String(repository[..<at])
        } else if let colon = repository.lastIndex(of: ":"), !repository[colon...].contains("/") {
            reference = String(repository[repository.index(after: colon)...])
            repository = String(repository[..<colon])
        } else {
            reference = "latest"
        }
        let namespace = repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let path = [host] + namespace + [reference]
        return path.allSatisfy(isPlainComponent) ? path : nil
    }

    static func config(at url: URL) -> [String: Any]? {
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size <= maxConfigBytes,
              let data = try? Data(contentsOf: resolved) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func guest(configAt url: URL) -> GuestOS? {
        guard let config = config(at: url) else {
            return nil
        }
        switch config["os"] {
        case nil:
            return .macos
        case let os as String where os == "darwin":
            return .macos
        case let os as String where os == "linux":
            return .linux
        default:
            return nil
        }
    }

    // Read again whenever the file changes, since a pull or an image refresh can give the image another size.
    static func memoryMb(configAt url: URL) -> Int? {
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = MemoryStamp(modified: values?.contentModificationDate, size: values?.fileSize)
        if let cached = memoryCache.withLock({ $0[resolved.path] }), cached.stamp == stamp {
            return cached.mb
        }
        let mb = config(at: resolved).flatMap { memoryMb(bytes: $0["memorySize"]) }
        memoryCache.withLock { $0[resolved.path] = (stamp, mb) }
        return mb
    }

    // Tart writes memorySize as a whole number of bytes.
    static func memoryMb(bytes value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let bytes = UInt64(exactly: number), bytes > 0 else {
            return nil
        }
        return Int(bytes / 1_048_576 + (bytes % 1_048_576 == 0 ? 0 : 1))
    }

    private struct MemoryStamp: Equatable {
        let modified: Date?
        let size: Int?
    }

    private static let memoryCache = Mutex<[String: (stamp: MemoryStamp, mb: Int?)]>([:])

    private static func isPlainComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("/")
    }
}

// The OCI images sand run holds ready, listed by Tart or pulled by sand itself, whose config.json sand never found where
// it looks. Such an image never waits for a pull to learn its guest, so its routes keep the OS label a guest sand
// cannot tell gets.
final class ReadyImages: Sendable {
    private let images = Mutex<Set<String>>([])

    func set(_ images: Set<String>) {
        self.images.withLock { $0 = images }
    }

    func notPulled(_ vm: Config.VM, detector: GuestOSDetector) -> Bool {
        let key = Tart.normalizeOCI(vm.source.resolvedSource)
        return detector.notPulled(vm) && !images.withLock { $0.contains(key) }
    }
}

enum MemorySize: Sendable, Equatable {
    enum Origin: Sendable, Equatable {
        case ramGb
        case image
    }

    case known(Int, from: Origin)
    case notPulled
    case unreadable(String)

    var mb: Int? {
        if case let .known(mb, _) = self {
            return mb
        }
        return nil
    }

    var countedMb: Int? {
        mb.map(MemoryLimit.counted)
    }
}
