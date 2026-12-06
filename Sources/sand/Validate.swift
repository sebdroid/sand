import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Validate: ParsableCommand {
    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @Option(name: .long, help: "Check this Mac as serving only this runner type, runners entry or script entry. Repeat it to name more.")
    var only: [String] = []
    @Option(name: .long, help: "Check memory as for a Mac with this many GB, instead of this Mac. macOS and other apps are then counted at 2.5 GB.")
    var hostMemoryGb: Int?
    @Option(name: .long, help: "Check cores as for a Mac with this many cores, instead of this Mac.")
    var hostCores: Int?
    @OptionGroup
    var logLevel: LogLevelOptions

    func validate() throws {
        if let hostMemoryGb, hostMemoryGb < 1 {
            throw ValidationError("--host-memory-gb must be 1 or more.")
        }
        if let hostCores, hostCores < 1 {
            throw ValidationError("--host-cores must be 1 or more.")
        }
    }

    func run() throws {
        try run(lookup: ConfigLookup())
    }

    func run(lookup: ConfigLookup) throws {
        let location = ConfigLocation.lookup(self.config, in: lookup)
        let path: String
        let config: Config
        do {
            path = try location.path()
            config = try Config.loadForCommand(path: path)
        } catch var failure as CommandFailure {
            failure.exitCode = EXIT_FAILURE
            throw failure
        }
        let detector = GuestOSDetector()
        let issues = issues(config, path: path, detector: detector)
        let failed = issues.contains { $0.severity == .error }
        print(Self.heading(issues: issues, location: location))
        for issue in issues {
            print("- [\(issue.severity.rawValue)] \(issue.message)")
        }
        Self.notes(config).forEach { print("- [info] \($0)") }
        if !failed, RouteTable.shown(for: config) {
            let table = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), only: only, memory: RouteTable.memory(config, detector: detector))
            if !table.isEmpty {
                print("")
                table.forEach { print($0) }
            }
        }
        if !failed {
            let notes = unbuildable(config, detector: detector).filter { !$0.isWarning }.map { "- [info] \($0.text)" }
                + suspensionLines(config, detector: detector).map { "- [info] \($0)" }
            for block in [RouteTable.runnerCacheLines(config, only: only), RouteTable.toolCacheLines(config, only: only, guest: detector.guest(for:)) + notes] where !block.isEmpty {
                print("")
                block.forEach { print($0) }
            }
        }
        if failed {
            throw ExitCode(1)
        }
    }

    // This Mac's memory in use outside sand's guests, or for another Mac what an idle one held in testing.
    func issues(
        _ config: Config, path: String, detector: GuestOSDetector, reading: HostReading = SystemHostReading(), diskReading: DiskReading = SystemDiskReading(),
        stateDirectory: URL = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    ) -> [ConfigValidationIssue] {
        let validator = ConfigValidator(detector: detector)
        var host = HostFacts.thisMac
        if let hostMemoryGb {
            host = HostFacts(physicalMb: HostFacts.mb(gb: hostMemoryGb), cores: host.cores)
        }
        if let hostCores {
            host.cores = hostCores
        }
        let outside = hostMemoryGb == nil ? reading.pages().map { OutsideUse.mb(pages: $0, processes: reading.vmProcesses(tartHome: detector.tartHome)) } : MemoryLimit.typicalOutsideMb
        return validator.validate(config)
            + validator.validateOnly(only, config: config)
            + validator.validateMacOSGuests(config, only: only)
            + validator.validateMemory(config, detector: detector, host: host, only: only, outsideMb: outside, outsideAssumed: hostMemoryGb != nil)
            + ConfigValidator.diskIssues(config, only: only, detector: detector, reading: diskReading)
            + ConfigFileSafety.issues(for: config, at: Config.expandPath(path))
            + unbuildable(config, detector: detector, stateDirectory: stateDirectory).filter(\.isWarning).map { .init(severity: .warning, message: $0.text) }
    }

    // Worked out from the images, their lock files and the facts files, with no network, as sand run and sand doctor do.
    func unbuildable(
        _ config: Config, detector: GuestOSDetector, stateDirectory: URL = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    ) -> [ToolCacheBuilds.Unbuildable] {
        ToolCacheBuilds.unbuildable(
            config: config, only: only, guest: detector.guest(for:), facts: ImageFactsStore.standard(stateDirectory: stateDirectory), detector: detector, now: Date()
        )
    }

    func suspensionLines(
        _ config: Config, detector: GuestOSDetector, stateDirectory: URL = OnDemandStateStore.defaultDirectory(home: FileManager.default.homeDirectoryForCurrentUser)
    ) -> [String] {
        ToolCacheSuspension.statusLines(config: config, guest: detector.guest(for:), store: .standard(root: ToolCacheGuard.root(stateDirectory: stateDirectory)))
    }

    static func notes(_ config: Config) -> [String] {
        config.typesKeptForScripts.map { type, entries in
            "runnerType \(type) is kept for script \(entries.count == 1 ? "entry" : "entries") \(ConfigValidator.prose(entries)); a github entry offers it only when its offers lists it."
        }
    }

    // A config the lookup found is named, so nobody has to guess which of the two files was checked.
    static func heading(issues: [ConfigValidationIssue], location: ConfigLocation) -> String {
        let path: String? = if case .found(let path) = location { path } else { nil }
        let config = path.map { "Config \($0)" } ?? "Config"
        if issues.isEmpty {
            return "\(config) is valid."
        }
        if let warnings = ConfigValidationIssue.warningsPhrase(ifValid: issues) {
            return "\(config) is valid, \(warnings):"
        }
        return path.map { "sand validate found issues in \($0):" } ?? "sand validate found issues:"
    }
}
