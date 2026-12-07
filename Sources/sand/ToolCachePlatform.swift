import Foundation

// What one cache image is made for. One macOS image serves every macOS guest the Mac runs, while GitHub builds Linux
// Python and Ruby per Ubuntu version, so each served Ubuntu version gets an image of its own.
enum ToolCachePlatform: Hashable, Sendable {
    case macOS
    // VERSION_ID from the guest's /etc/os-release, such as 24.04.
    case ubuntu(String)

    // What a guest's facts say about its platform.
    enum Lookup: Equatable, Sendable {
        case supported(ToolCachePlatform)
        // A Linux guest that is not Ubuntu, or whose VERSION_ID is not a version: its os-release ID and VERSION_ID.
        case unsupported(id: String, version: String)
    }

    var guest: GuestOS {
        switch self {
        case .macOS: .macos
        case .ubuntu: .linux
        }
    }

    // What the image and the files beside it are named after.
    var stem: String {
        switch self {
        case .macOS: "macos-\(ToolCacheBuildSpec.architecture)"
        case .ubuntu(let version): "linux-\(ToolCacheBuildSpec.architecture)-ubuntu\(version)"
        }
    }

    var imageName: String {
        "\(stem).img"
    }

    var title: String {
        switch self {
        case .macOS: "macOS"
        case .ubuntu(let version): "Ubuntu \(version)"
        }
    }

    // The builds GitHub publishes for it, as the skip lines name them.
    var buildName: String {
        switch self {
        case .macOS: "darwin/\(ToolCacheBuildSpec.architecture)"
        case .ubuntu(let version): "Ubuntu \(version) linux/\(ToolCacheBuildSpec.architecture)"
        }
    }

    // RUNNER_OS, as the runner sets it for a step.
    var runnerOS: String {
        switch self {
        case .macOS: "macOS"
        case .ubuntu: "Linux"
        }
    }

    // The runner release whose bundled Node runs a cache's steps.
    var runnerAsset: String {
        RunnerRoute.platform(guest)
    }

    // Where a guest finds the cache's volume, which ${volume} names.
    func mountPoint(for name: String) -> String {
        switch self {
        case .macOS: "/Volumes/\(ToolCacheGuest.volumeName(for: name))"
        case .ubuntu: ToolCacheGuest.linuxMountPoint(for: name)
        }
    }

    // RUNNER_TOOL_CACHE while the builder fills the volume. On Ubuntu the volume's folder is bound there, so Python's
    // RUNPATH and Ruby's prefix are the paths jobs see.
    func buildToolFolder(for name: String) -> String {
        switch self {
        case .macOS: "\(mountPoint(for: name))/hostedtoolcache"
        case .ubuntu: Self.linuxToolFolder
        }
    }

    // Where jobs find Python and Ruby, whose builds run only from GitHub's own tool folder.
    var jobToolFolder: String {
        switch self {
        case .macOS: "/Users/runner/hostedtoolcache"
        case .ubuntu: Self.linuxToolFolder
        }
    }

    static let linuxToolFolder = "/opt/hostedtoolcache"

    // GitHub's toolset files for it in actions/runner-images.
    var toolsetFolder: String {
        switch self {
        case .macOS: "images/macos/toolsets"
        case .ubuntu: "images/ubuntu/toolsets"
        }
    }

    // A toolset entry's platform and a manifest file's platform.
    var manifestPlatform: String {
        switch self {
        case .macOS: "darwin"
        case .ubuntu: "linux"
        }
    }

    // A manifest file's platform_version, which GitHub's darwin builds do not carry.
    var manifestVersion: String? {
        switch self {
        case .macOS: nil
        case .ubuntu(let version): version
        }
    }

    // ruby-builder's asset of one version, as GitHub's own image build downloads it.
    func rubyAsset(_ version: String) -> String {
        switch self {
        case .macOS: "ruby-\(version)-darwin-\(ToolCacheBuildSpec.architecture).tar.gz"
        case .ubuntu(let release): "ruby-\(version)-ubuntu-\(release)-\(ToolCacheBuildSpec.architecture).tar.gz"
        }
    }

    // VERSION_ID goes into file names, so only a version of two numbers is taken.
    static func isUbuntuVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.count <= 4 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}

// macOS first, then each Ubuntu by its version.
extension ToolCachePlatform: Comparable {
    static func < (a: ToolCachePlatform, b: ToolCachePlatform) -> Bool {
        switch (a, b) {
        case (.macOS, .ubuntu):
            true
        case let (.ubuntu(x), .ubuntu(y)):
            x.split(separator: ".").compactMap { Int($0) }.lexicographicallyPrecedes(y.split(separator: ".").compactMap { Int($0) })
        default:
            false
        }
    }
}

extension ImageFacts {
    // A macOS guest takes the macOS image whatever its version. A Linux guest's platform comes from the ID and
    // VERSION_ID its facts recorded, so it is nil until a boot of the image recorded them.
    func toolCachePlatform(guest: GuestOS) -> ToolCachePlatform.Lookup? {
        switch guest {
        case .macos:
            return .supported(.macOS)
        case .linux:
            let parts = (os ?? "").split(separator: " ", maxSplits: 1).map(String.init)
            guard let id = parts.first else {
                return nil
            }
            let version = parts.count > 1 ? parts[1] : ""
            guard id == "ubuntu", ToolCachePlatform.isUbuntuVersion(version) else {
                return .unsupported(id: id, version: version)
            }
            return .supported(.ubuntu(version))
        }
    }

    // The image a guest of these facts takes, as the guest step mounts it: on Linux only Ubuntu with passwordless sudo.
    func toolCacheImagePlatform(guest: GuestOS) -> ToolCachePlatform? {
        guard case .supported(let platform) = toolCachePlatform(guest: guest), guest == .macos || sudo == true else {
            return nil
        }
        return platform
    }
}

extension ToolCachePlatform {
    // Why a Linux guest of an image boots without tool caches.
    enum LinuxRefusal: Equatable, Sendable {
        // No boot of the image has recorded its system and whether sudo works yet.
        case unknown
        case notUbuntu(id: String, version: String)
        case noSudo

        // What sand says of image `source`, with `subject` (it boots, its VMs boot) as what boots without them.
        func reason(source: String, subject: String) -> String {
            switch self {
            case .unknown:
                "sand does not know yet which Linux image \(source) is; \(subject) without tool caches until a boot of it finds out"
            case let .notUbuntu(id, version):
                "Linux tool caches need an Ubuntu guest, and image \(source) is \([id, version].filter { !$0.isEmpty }.joined(separator: " ")); \(subject) without them"
            case .noSudo:
                "image \(source) has no passwordless sudo, which a Linux guest needs to mount tool caches; \(subject) without them"
            }
        }
    }

    // Why a Linux guest of an image with these facts boots without tool caches, or nil when it takes the image of its
    // Ubuntu version.
    static func linuxRefusal(_ facts: ImageFacts?) -> LinuxRefusal? {
        guard let facts, facts.sudo != nil, let lookup = facts.toolCachePlatform(guest: .linux) else {
            return .unknown
        }
        if case let .unsupported(id, version) = lookup {
            return .notUbuntu(id: id, version: version)
        }
        return facts.sudo == true ? nil : .noSudo
    }
}
