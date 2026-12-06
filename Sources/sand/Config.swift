import Foundation
import Yams

struct Config: Decodable, Sendable {
    struct VM: Decodable, Equatable, Sendable {
        let source: VMSource
        let hardware: Hardware?
        let mounts: [DirectoryMount]
        let cache: LegacyRunnerCache?
        let run: RunOptions
        let diskSizeGb: Int?
        let ssh: SSH
        let guest: String?
        let toolCache: ToolCache?
        let runnerCache: RunnerCacheMode
        // host.caches.runner, filled in when the config is loaded, since the folder is one per Mac.
        let runnerCacheFolder: String

        init(
            source: VMSource,
            hardware: Hardware?,
            mounts: [DirectoryMount],
            cache: LegacyRunnerCache? = nil,
            runnerCache: RunnerCacheMode = .linked,
            runnerCacheFolder: String = Config.expandPath(HostConfig.Caches.defaultRunner),
            run: RunOptions,
            diskSizeGb: Int?,
            ssh: SSH,
            guest: String? = nil,
            toolCache: ToolCache? = nil
        ) {
            self.source = source
            self.hardware = hardware
            self.mounts = mounts
            self.cache = cache
            self.run = run
            self.diskSizeGb = diskSizeGb
            self.ssh = ssh
            self.guest = guest
            self.toolCache = toolCache
            self.runnerCache = runnerCache
            self.runnerCacheFolder = runnerCacheFolder
        }

        var guestOverride: GuestOS? {
            guest.flatMap(GuestOS.init(configValue:))
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.source = try container.decode(VMSource.self, forKey: .source)
            self.hardware = try container.decodeIfPresent(Hardware.self, forKey: .hardware)
            self.mounts = try container.decodeIfPresent([DirectoryMount].self, forKey: .mounts) ?? []
            self.cache = try container.decodeIfPresent(LegacyRunnerCache.self, forKey: .cache)
            self.run = try container.decodeIfPresent(RunOptions.self, forKey: .run) ?? .default
            self.diskSizeGb = try container.decodeIfPresent(Int.self, forKey: .diskSizeGb)
            self.ssh = try container.decodeIfPresent(SSH.self, forKey: .ssh) ?? .standard
            self.guest = try container.decodeIfPresent(String.self, forKey: .guest)
            self.toolCache = try container.decodeIfPresent(ToolCache.self, forKey: .toolCache)
            self.runnerCache = try container.decodeIfPresent(RunnerCacheMode.self, forKey: .runnerCache) ?? .linked
            self.runnerCacheFolder = Config.expandPath(HostConfig.Caches.defaultRunner)
        }

        func with(runnerCacheFolder: String) -> VM {
            VM(
                source: source, hardware: hardware, mounts: mounts, cache: cache, runnerCache: runnerCache, runnerCacheFolder: runnerCacheFolder,
                run: run, diskSizeGb: diskSizeGb, ssh: ssh, guest: guest, toolCache: toolCache
            )
        }

        private enum CodingKeys: String, CodingKey {
            case source
            case hardware
            case mounts
            case cache
            case run
            case diskSizeGb
            case ssh
            case guest
            case toolCache
            case runnerCache
        }
    }

    // A vm map whose keys may all be left out. Each key is replaced as a whole when overlaid,
    // so the merge is one level deep.
    struct PartialVM: Decodable, Equatable, Sendable {
        let source: VMSource?
        let hardware: Hardware?
        let mounts: [DirectoryMount]?
        let cache: LegacyRunnerCache?
        let run: RunOptions?
        let diskSizeGb: Int?
        let ssh: SSH?
        let guest: String?
        let toolCache: ToolCache?
        let runnerCache: RunnerCacheMode?
        let runnerCacheFolder: String?

        init(
            source: VMSource? = nil,
            hardware: Hardware? = nil,
            mounts: [DirectoryMount]? = nil,
            cache: LegacyRunnerCache? = nil,
            runnerCache: RunnerCacheMode? = nil,
            runnerCacheFolder: String? = nil,
            run: RunOptions? = nil,
            diskSizeGb: Int? = nil,
            ssh: SSH? = nil,
            guest: String? = nil,
            toolCache: ToolCache? = nil
        ) {
            self.source = source
            self.hardware = hardware
            self.mounts = mounts
            self.cache = cache
            self.run = run
            self.diskSizeGb = diskSizeGb
            self.ssh = ssh
            self.guest = guest
            self.toolCache = toolCache
            self.runnerCache = runnerCache
            self.runnerCacheFolder = runnerCacheFolder
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                source: try container.decodeIfPresent(VMSource.self, forKey: .source),
                hardware: try container.decodeIfPresent(Hardware.self, forKey: .hardware),
                mounts: try container.decodeIfPresent([DirectoryMount].self, forKey: .mounts),
                cache: try container.decodeIfPresent(LegacyRunnerCache.self, forKey: .cache),
                runnerCache: try container.decodeIfPresent(RunnerCacheMode.self, forKey: .runnerCache),
                run: try container.decodeIfPresent(RunOptions.self, forKey: .run),
                diskSizeGb: try container.decodeIfPresent(Int.self, forKey: .diskSizeGb),
                ssh: try container.decodeIfPresent(SSH.self, forKey: .ssh),
                guest: try container.decodeIfPresent(String.self, forKey: .guest),
                toolCache: try container.decodeIfPresent(ToolCache.self, forKey: .toolCache)
            )
        }

        private enum CodingKeys: String, CodingKey {
            case source, hardware, mounts, cache, run, diskSizeGb, ssh, guest, toolCache, runnerCache
        }

        func overlaid(on base: PartialVM?) -> PartialVM {
            guard let base else {
                return self
            }
            return PartialVM(
                source: source ?? base.source,
                hardware: hardware ?? base.hardware,
                mounts: mounts ?? base.mounts,
                cache: cache ?? base.cache,
                runnerCache: runnerCache ?? base.runnerCache,
                runnerCacheFolder: runnerCacheFolder ?? base.runnerCacheFolder,
                run: run ?? base.run,
                diskSizeGb: diskSizeGb ?? base.diskSizeGb,
                ssh: ssh ?? base.ssh,
                guest: guest ?? base.guest,
                toolCache: toolCache ?? base.toolCache
            )
        }

        var resolved: VM? {
            guard let source else {
                return nil
            }
            return VM(
                source: source,
                hardware: hardware,
                mounts: mounts ?? [],
                cache: cache,
                runnerCache: runnerCache ?? .linked,
                runnerCacheFolder: runnerCacheFolder ?? Config.expandPath(HostConfig.Caches.defaultRunner),
                run: run ?? .default,
                diskSizeGb: diskSizeGb,
                ssh: ssh ?? .standard,
                guest: guest,
                toolCache: toolCache
            )
        }
    }

    struct VMSource: Decodable, Equatable, Sendable {
        enum SourceType: String, ConfigEnum, Sendable {
            case oci
            case local
        }

        enum Refresh: Equatable, Sendable {
            case never
            case always
            case every(ConfigDuration)

            init?(_ text: String) {
                switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "never":
                    self = .never
                case "always":
                    self = .always
                default:
                    guard let interval = ConfigDuration(text) else {
                        return nil
                    }
                    self = .every(interval)
                }
            }

            func moreFrequent(_ other: Refresh) -> Refresh {
                switch (self, other) {
                case (.always, _), (_, .always):
                    return .always
                case let (.every(lhs), .every(rhs)):
                    return .every(min(lhs, rhs))
                case (.every, .never):
                    return self
                case (.never, _):
                    return other
                }
            }
        }

        let type: SourceType
        let image: String?
        let name: String?
        let refresh: String?

        init(type: SourceType, image: String?, name: String?, refresh: String? = nil) {
            self.type = type
            self.image = image
            self.name = name
            self.refresh = refresh
        }

        var resolvedSource: String {
            switch type {
            case .oci:
                return image ?? ""
            case .local:
                return name ?? ""
            }
        }

        static let defaultRefresh = "1h"

        var refreshPolicy: Refresh? {
            Refresh(refresh ?? Self.defaultRefresh)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try container.decode(SourceType.self, forKey: .type)
            self.image = try container.decodeIfPresent(String.self, forKey: .image)
            self.name = try container.decodeIfPresent(String.self, forKey: .name)
            self.refresh = try container.decodeIfPresent(String.self, forKey: .refresh)

            switch type {
            case .oci:
                if (image ?? "").isEmpty {
                    throw DecodingError.dataCorruptedError(forKey: .image, in: container, debugDescription: "OCI source requires image")
                }
            case .local:
                if (name ?? "").isEmpty {
                    throw DecodingError.dataCorruptedError(forKey: .name, in: container, debugDescription: "Local source requires name")
                }
            }
        }

        private enum CodingKeys: String, CodingKey {
            case type
            case image
            case name
            case refresh
        }
    }

    struct Hardware: Decodable, Equatable, Sendable {
        let ramGb: Int?
        let cpuCores: Int?
        let display: Display?
        let audio: Bool?
    }

    struct Display: Decodable, Equatable, Sendable {
        enum Unit: String, ConfigEnum, Sendable {
            case pt
            case px
        }

        let width: Int
        let height: Int
        let unit: Unit?
        let refit: Bool?
    }

    struct DirectoryMount: Decodable, Equatable, Sendable {
        enum Mode: String, ConfigEnum, Sendable {
            case ro
            case rw
        }

        let hostPath: String
        let name: String?
        let mode: Mode?

        init(hostPath: String, name: String?, mode: Mode?) {
            self.hostPath = hostPath
            self.name = name
            self.mode = mode
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.hostPath = try container.decode(String.self, forKey: .host)
            self.name = try container.decodeIfPresent(String.self, forKey: .name)
            self.mode = try container.decodeIfPresent(Mode.self, forKey: .mode)
        }

        private enum CodingKeys: String, CodingKey {
            case host
            case name
            case mode
        }
    }

    // vm.cache from before host.caches: host is read as host.caches.runner for one release, and name is ignored.
    struct LegacyRunnerCache: Decodable, Equatable, Sendable {
        let host: String?
        let name: String?

        init(host: String?, name: String? = nil) {
            self.host = host
            self.name = name
        }
    }

    // A disk image of tools and action archives. Each macOS VM gets its own copy-on-write clone of it. With build on,
    // sand makes and refreshes the image itself from the rest of the block.
    struct ToolCache: Decodable, Equatable, Sendable {
        struct Tools: Decodable, Sendable, Equatable {
            var add: [String: [String]]?
            var remove: [String: [String]]?
        }

        struct Actions: Decodable, Sendable, Equatable {
            var add: [String]?
            var remove: [String]?
            var dotComTokenPath: String?
        }

        static let defaultImagePath = "~/.cache/sand/tool-cache/macos-arm64.img"

        let image: String?
        let enabled: Bool?
        let build: Bool?
        let defaults: String?
        let tools: Tools?
        let actions: Actions?
        let script: String?
        let refresh: String?

        init(
            image: String?,
            enabled: Bool? = nil,
            build: Bool? = nil,
            defaults: String? = nil,
            tools: Tools? = nil,
            actions: Actions? = nil,
            script: String? = nil,
            refresh: String? = nil
        ) {
            self.image = image
            self.enabled = enabled
            self.build = build
            self.defaults = defaults
            self.tools = tools
            self.actions = actions
            self.script = script
            self.refresh = refresh
        }

        var isEnabled: Bool {
            enabled ?? (image != nil)
        }

        // The image a VM clones, or nil when the cache is off for it.
        var activeImage: String? {
            isEnabled ? image : nil
        }

        // Only once expanded: an explicit image keeps the first half's behaviour unless build is set.
        var builds: Bool {
            activeImage != nil && build == true
        }

        // The builder keys that build: false leaves unused, in the order the README lists them.
        var builderKeysSet: [String] {
            var keys: [String] = []
            if defaults != nil { keys.append("defaults") }
            if tools != nil { keys.append("tools") }
            if actions != nil { keys.append("actions") }
            if script != nil { keys.append("script") }
            if refresh != nil { keys.append("refresh") }
            return keys
        }

        // build defaults to true only when image is left out, so a config that names its own image does what it did.
        func expanded() -> ToolCache {
            var image = self.image.map(Config.expandPath)
            var build = self.build
            if image == nil, enabled == true, build != false {
                image = Config.expandPath(Self.defaultImagePath)
                build = true
            }
            var actions = self.actions
            actions?.dotComTokenPath = self.actions?.dotComTokenPath.map(Config.expandPath)
            return ToolCache(image: image, enabled: enabled, build: build, defaults: defaults, tools: tools, actions: actions, script: script, refresh: refresh)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.image = try container.decodeIfPresent(String.self, forKey: .image)
            self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            self.build = try container.decodeIfPresent(Bool.self, forKey: .build)
            self.defaults = try container.decodeIfPresent(String.self, forKey: .defaults)
            self.tools = try container.decodeIfPresent(Tools.self, forKey: .tools)
            self.actions = try container.decodeIfPresent(Actions.self, forKey: .actions)
            self.script = try container.decodeIfPresent(String.self, forKey: .script)
            self.refresh = try container.decodeIfPresent(String.self, forKey: .refresh)
        }

        private enum CodingKeys: String, CodingKey {
            case image
            case enabled
            case build
            case defaults
            case tools
            case actions
            case script
            case refresh
        }
    }

    struct RunOptions: Decodable, Equatable, Sendable {
        let noGraphics: Bool
        let noClipboard: Bool
        let nested: Bool
        let rootDiskOpts: String?
        let softnet: Bool
        let softnetAllow: [String]
        let softnetBlock: [String]
        let softnetBlockHost: Bool?

        static let `default` = RunOptions(noGraphics: true, noClipboard: false, nested: false)

        init(
            noGraphics: Bool,
            noClipboard: Bool,
            nested: Bool,
            rootDiskOpts: String? = nil,
            softnet: Bool = false,
            softnetAllow: [String] = [],
            softnetBlock: [String] = [],
            softnetBlockHost: Bool? = nil
        ) {
            self.noGraphics = noGraphics
            self.noClipboard = noClipboard
            self.nested = nested
            self.rootDiskOpts = rootDiskOpts
            self.softnet = softnet
            self.softnetAllow = softnetAllow
            self.softnetBlock = softnetBlock
            self.softnetBlockHost = softnetBlockHost
        }

        var blocksHost: Bool {
            softnetBlockHost ?? softnet
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.noGraphics = try container.decodeIfPresent(Bool.self, forKey: .noGraphics) ?? true
            self.noClipboard = try container.decodeIfPresent(Bool.self, forKey: .noClipboard) ?? false
            self.nested = try container.decodeIfPresent(Bool.self, forKey: .nested) ?? false
            self.rootDiskOpts = try container.decodeIfPresent(String.self, forKey: .rootDiskOpts)
            self.softnet = try container.decodeIfPresent(Bool.self, forKey: .softnet) ?? false
            self.softnetAllow = try container.decodeIfPresent([String].self, forKey: .softnetAllow) ?? []
            self.softnetBlock = try container.decodeIfPresent([String].self, forKey: .softnetBlock) ?? []
            self.softnetBlockHost = try container.decodeIfPresent(Bool.self, forKey: .softnetBlockHost)
        }

        private enum CodingKeys: String, CodingKey {
            case noGraphics
            case noClipboard
            case nested
            case rootDiskOpts
            case softnet
            case softnetAllow
            case softnetBlock
            case softnetBlockHost
        }
    }

    struct SSH: Decodable, Equatable, Sendable {
        enum Verify: String, ConfigEnum, Sendable {
            case auto
            case required
            case off
        }

        // The mode for every vm.ssh that does not set verify.
        static let defaultVerify: Verify = .auto
        static let defaultAgentTimeout = "2m"
        static let defaultConnectMaxRetries = 120

        let user: String
        let password: String
        let port: Int
        let connectMaxRetries: Int?
        let verify: Verify?
        let agentTimeout: String?
        static let standard = SSH(user: "admin", password: "admin", port: 22)

        init(user: String, password: String, port: Int, connectMaxRetries: Int? = nil, verify: Verify? = nil, agentTimeout: String? = nil) {
            self.user = user
            self.password = password
            self.port = port
            self.connectMaxRetries = connectMaxRetries
            self.verify = verify
            self.agentTimeout = agentTimeout
        }

        var resolvedConnectMaxRetries: Int {
            connectMaxRetries ?? Self.defaultConnectMaxRetries
        }

        var resolvedVerify: Verify {
            verify ?? Self.defaultVerify
        }

        var resolvedAgentTimeout: TimeInterval {
            TimeInterval(ConfigDuration(agentTimeout ?? Self.defaultAgentTimeout)?.seconds ?? 120)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.user = try container.decodeIfPresent(String.self, forKey: .user) ?? "admin"
            self.password = try container.decodeIfPresent(String.self, forKey: .password) ?? "admin"
            self.port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 22
            self.connectMaxRetries = try container.decodeIfPresent(Int.self, forKey: .connectMaxRetries)
            self.verify = try container.decodeIfPresent(Verify.self, forKey: .verify)
            // A bare number reads as seconds, the unit the other SSH timings use.
            if let seconds = try? container.decodeIfPresent(Int.self, forKey: .agentTimeout) {
                self.agentTimeout = "\(seconds)s"
            } else {
                self.agentTimeout = try container.decodeIfPresent(String.self, forKey: .agentTimeout)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case user
            case password
            case port
            case connectMaxRetries
            case verify
            case agentTimeout
        }
    }

    struct HealthCheck: Decodable, Equatable, Sendable {
        static let defaultCommand = "echo healthcheck"
        static let standard = HealthCheck(command: defaultCommand)
        private static let defaultInterval: TimeInterval = 30
        private static let defaultDelay: TimeInterval = 60

        let command: String
        let interval: TimeInterval
        let delay: TimeInterval

        init(
            command: String,
            interval: TimeInterval = Self.defaultInterval,
            delay: TimeInterval = Self.defaultDelay
        ) {
            self.command = command
            self.interval = interval
            self.delay = delay
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.command = try container.decode(String.self, forKey: .command)
            self.interval = try container.decodeIfPresent(TimeInterval.self, forKey: .interval) ?? Self.defaultInterval
            self.delay = try container.decodeIfPresent(TimeInterval.self, forKey: .delay) ?? Self.defaultDelay
        }

        private enum CodingKeys: String, CodingKey {
            case command
            case interval
            case delay
        }
    }

    struct Provisioner: Decodable, Equatable, Sendable {
        enum ProvisionerType: String, ConfigEnum, Sendable {
            case script
            case github
        }

        // A runners entry sets only run. A script entry also sets the rest, and its command reads its secrets from
        // standard input, which is a pipe of its own rather than sand's.
        struct Script: Decodable, Equatable, Sendable {
            let run: String
            let secretNames: [String]
            let drain: String?
            let pipesInput: Bool

            init(run: String, secretNames: [String] = [], drain: String? = nil, pipesInput: Bool = false) {
                self.run = run
                self.secretNames = secretNames
                self.drain = drain
                self.pipesInput = pipesInput
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                self.init(run: try container.decode(String.self, forKey: .run))
            }

            private enum CodingKeys: String, CodingKey {
                case run
            }
        }

        typealias GitHub = GitHubProvisionerConfig

        let type: ProvisionerType
        let script: Script?
        let github: GitHub?

        init(type: ProvisionerType, script: Script?, github: GitHub?) {
            self.type = type
            self.script = script
            self.github = github
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = try container.decode(ProvisionerType.self, forKey: .type)
            switch type {
            case .script:
                let script = try container.decode(Script.self, forKey: .config)
                self.init(type: type, script: script, github: nil)
            case .github:
                let github = try container.decode(GitHub.self, forKey: .config)
                self.init(type: type, script: nil, github: github)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case type
            case config
        }
    }

    struct RunnerConfig: Decodable, Equatable, Sendable {
        let name: String
        let vm: VM
        let provisioner: Provisioner
        let preRun: String?
        let postRun: String?
        let stopAfter: Int?
        let healthCheck: HealthCheck?
        let warm: Int?
        let maxRunners: Int?
        let idleTimeout: String?
        let parkAfter: String?
        let parkFor: String?

        init(
            name: String,
            vm: VM,
            provisioner: Provisioner,
            preRun: String?,
            postRun: String?,
            stopAfter: Int?,
            healthCheck: HealthCheck?,
            warm: Int? = nil,
            maxRunners: Int? = nil,
            idleTimeout: String? = nil,
            parkAfter: String? = nil,
            parkFor: String? = nil
        ) {
            self.name = name
            self.vm = vm
            self.provisioner = provisioner
            self.preRun = preRun
            self.postRun = postRun
            self.stopAfter = stopAfter
            self.healthCheck = healthCheck
            self.warm = warm
            self.maxRunners = maxRunners
            self.idleTimeout = idleTimeout
            self.parkAfter = parkAfter
            self.parkFor = parkFor
        }

        var resolvedWarm: Int {
            warm ?? 1
        }

        // A runners entry does not read defaults, which resolve only into runner types.
        var park: ParkRule? {
            ParkRule(after: parkAfter, for: parkFor)
        }

        var resolvedMaxRunners: Int {
            maxRunners ?? 1
        }

        var isOnDemand: Bool {
            resolvedMaxRunners > resolvedWarm
        }
    }

    let runners: [RunnerConfig]
    let defaults: Defaults?
    let runnerTypes: [RunnerType]
    let github: [GitHubServer]
    let script: [ScriptEntry]
    let pollInterval: String?
    let host: HostConfig?
    // The keys sand does not know, from ConfigKeys.
    let keyIssues: [ConfigValidationIssue]

    init(
        runners: [RunnerConfig],
        defaults: Defaults? = nil,
        runnerTypes: [RunnerType] = [],
        github: [GitHubServer] = [],
        script: [ScriptEntry] = [],
        pollInterval: String? = nil,
        host: HostConfig? = nil,
        keyIssues: [ConfigValidationIssue] = []
    ) {
        self.runners = runners
        self.defaults = defaults
        self.runnerTypes = runnerTypes
        self.github = github
        self.script = script
        self.pollInterval = pollInterval
        self.host = host
        self.keyIssues = keyIssues
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            runners: try container.decodeIfPresent([RunnerConfig].self, forKey: .runners) ?? [],
            defaults: try container.decodeIfPresent(Defaults.self, forKey: .defaults),
            runnerTypes: try container.decodeIfPresent([RunnerType].self, forKey: .runnerTypes) ?? [],
            github: try container.decodeIfPresent([GitHubServer].self, forKey: .github) ?? [],
            script: try container.decodeIfPresent([ScriptEntry].self, forKey: .script) ?? [],
            pollInterval: try container.decodeIfPresent(String.self, forKey: .pollInterval),
            host: try container.decodeIfPresent(HostConfig.self, forKey: .host)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case runners
        case defaults
        case runnerTypes
        case github
        case script
        case pollInterval
        case host
    }

    static func load(path: String) throws -> Config {
        try load(data: Data(contentsOf: URL(fileURLWithPath: expandPath(path))))
    }

    static func load(data: Data) throws -> Config {
        guard let contents = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let decoder = YAMLDecoder()
        let decoded = try decoder.decode(Config.self, from: contents)
        return decoded.expanded(keyIssues: ConfigKeys.issues(yaml: contents))
    }

    static func githubHostName(serverUrl: String?) -> String? {
        guard let host = try? GitHubHost(serverUrl: serverUrl) else {
            return nil
        }
        return URLComponents(string: host.webURL)?.host
    }

    // host.caches.runner, or for one release the vm.cache.host the VMs give, which validation requires to be one path.
    var runnerCacheFolderSetting: (key: String, path: String)? {
        if let runner = host?.caches?.runner {
            return ("host.caches.runner", runner)
        }
        return legacyRunnerCacheHosts.first.map { ("vm.cache.host", $0) }
    }

    // Only VMs that install a runner count: a script runner's vm.cache was always ignored, and a defaults block counts
    // through the types that inherit it.
    var legacyRunnerCacheHosts: [String] {
        let installing = runnerTypeIndicesInstallingRunner
        let types = resolvedRunnerTypes.enumerated().filter { installing.contains($0.offset) }.map { $0.element.vm?.cache }
        let vms = runners.filter { $0.provisioner.type == .github }.map(\.vm.cache) + types
        var seen = Set<String>()
        return vms.compactMap { $0?.host }.filter { seen.insert($0).inserted }
    }

    private func expanded(keyIssues: [ConfigValidationIssue]) -> Config {
        var host = host
        if let runner = host?.caches?.runner {
            host?.caches?.runner = Config.expandPath(runner)
        }
        let runnerCacheFolder = Config.expandPath(
            host?.caches?.runner ?? legacyRunnerCacheHosts.first ?? HostConfig.Caches.defaultRunner
        )
        let expandVM = { (vm: VM) in self.expandVM(vm).with(runnerCacheFolder: runnerCacheFolder) }
        let expandPartialVM = { (vm: PartialVM) in self.expandPartialVM(vm, runnerCacheFolder: runnerCacheFolder) }
        let expandedRunners = runners.map { runner in
            RunnerConfig(
                name: runner.name,
                vm: expandVM(runner.vm),
                provisioner: runner.provisioner.expanded(),
                preRun: runner.preRun,
                postRun: runner.postRun,
                stopAfter: runner.stopAfter,
                healthCheck: runner.healthCheck,
                warm: runner.warm,
                maxRunners: runner.maxRunners,
                idleTimeout: runner.idleTimeout,
                parkAfter: runner.parkAfter,
                parkFor: runner.parkFor
            )
        }
        let expandedDefaults = defaults.map { defaults in
            Defaults(
                vm: defaults.vm.map(expandPartialVM),
                preRun: defaults.preRun,
                postRun: defaults.postRun,
                healthCheck: defaults.healthCheck,
                extraLabels: defaults.extraLabels,
                idleTimeout: defaults.idleTimeout,
                parkAfter: defaults.parkAfter,
                parkFor: defaults.parkFor
            )
        }
        let expandedTypes = runnerTypes.map { type in
            RunnerType(
                name: type.name,
                vm: type.vm.map(expandPartialVM),
                preRun: type.preRun,
                postRun: type.postRun,
                healthCheck: type.healthCheck,
                extraLabels: type.extraLabels,
                maxRunners: type.maxRunners,
                idleTimeout: type.idleTimeout,
                stopAfter: type.stopAfter,
                parkAfter: type.parkAfter,
                parkFor: type.parkFor
            )
        }
        let expandedGitHub = github.map { server in
            var expanded = server
            expanded.privateKeyPath = server.privateKeyPath.map(Config.expandPath)
            expanded.privateKeyCommand = server.privateKeyCommand.map(Config.expandProgram)
            return expanded
        }
        return Config(
            runners: expandedRunners,
            defaults: expandedDefaults,
            runnerTypes: expandedTypes,
            github: expandedGitHub,
            script: script.map { $0.expanded() },
            pollInterval: pollInterval,
            host: host,
            keyIssues: keyIssues
        )
    }

    private func expandPartialVM(_ vm: PartialVM, runnerCacheFolder: String) -> PartialVM {
        PartialVM(
            source: vm.source,
            hardware: vm.hardware,
            mounts: vm.mounts.map(expandMounts),
            cache: vm.cache.map(expandCache),
            runnerCache: vm.runnerCache,
            runnerCacheFolder: runnerCacheFolder,
            run: vm.run,
            diskSizeGb: vm.diskSizeGb,
            ssh: vm.ssh,
            guest: vm.guest,
            toolCache: vm.toolCache.map(expandToolCache)
        )
    }

    private func expandMounts(_ mounts: [DirectoryMount]) -> [DirectoryMount] {
        mounts.map { DirectoryMount(hostPath: Config.expandPath($0.hostPath), name: $0.name, mode: $0.mode) }
    }

    private func expandCache(_ cache: LegacyRunnerCache) -> LegacyRunnerCache {
        LegacyRunnerCache(host: cache.host.map(Config.expandPath), name: cache.name)
    }

    private func expandToolCache(_ toolCache: ToolCache) -> ToolCache {
        toolCache.expanded()
    }

    private func expandVM(_ vm: VM) -> VM {
        VM(
            source: vm.source,
            hardware: vm.hardware,
            mounts: expandMounts(vm.mounts),
            cache: vm.cache.map(expandCache),
            runnerCache: vm.runnerCache,
            runnerCacheFolder: vm.runnerCacheFolder,
            run: vm.run,
            diskSizeGb: vm.diskSizeGb,
            ssh: vm.ssh,
            guest: vm.guest,
            toolCache: vm.toolCache.map(expandToolCache)
        )
    }

    static func expandPath(_ path: String) -> String {
        if path.hasPrefix("~") {
            return (path as NSString).expandingTildeInPath
        }
        return path
    }

    // Only the program: the arguments go to it exactly as written.
    static func expandProgram(_ command: [String]) -> [String] {
        guard let program = command.first else {
            return command
        }
        return [expandPath(program)] + command.dropFirst()
    }

    static func resolveMountName(hostPath: String, name: String?) -> String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty {
            return trimmedName
        }
        let trimmedHost = hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            return ""
        }
        let last = URL(fileURLWithPath: trimmedHost).lastPathComponent
        return last.isEmpty ? trimmedHost : last
    }
}

extension Config.Provisioner {
    func expanded() -> Config.Provisioner {
        switch type {
        case .script:
            return self
        case .github:
            guard let github else {
                return self
            }
            var expanded = github
            expanded.privateKeyPath = github.privateKeyPath.map(Config.expandPath)
            expanded.privateKeyCommand = github.privateKeyCommand.map(Config.expandProgram)
            return Config.Provisioner(type: type, script: nil, github: expanded)
        }
    }
}

// vm.runnerCache: the strings linked and copy, or the YAML boolean false.
enum RunnerCacheMode: String, Sendable, Equatable, CaseIterable, Decodable {
    case linked
    case copy
    case off

    var configText: String {
        self == .off ? "false" : rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try? container.decode(String.self)
        if let text, text != Self.off.rawValue, let mode = Self(rawValue: text) {
            self = mode
        } else if let text, text.lowercased() == "false", (try? container.decode(Bool.self)) == false {
            // YAML 1.1 also reads off and no as false, which would read as "no shared cache" rather than a download.
            self = .off
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "expected linked, copy or false, found \(text ?? "a value that is not text")")
        }
    }
}
