import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Validate: ParsableCommand {
    @Option(name: .shortAndLong, help: ArgumentHelp(ConfigLookup.help))
    var config: String?
    @Option(name: .long, help: "Check this Mac as serving only this runner type or runners entry. Repeat it to name more.")
    var only: [String] = []
    @OptionGroup
    var logLevel: LogLevelOptions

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
        let validator = ConfigValidator(detector: detector)
        let issues = validator.validate(config)
            + validator.validateOnly(only, config: config)
            + validator.validateMacOSGuests(config, detector: detector, only: only)
            + ConfigFileSafety.issues(for: config, at: Config.expandPath(path))
        let failed = issues.contains { $0.severity == .error }
        print(Self.heading(issues: issues, location: location))
        for issue in issues {
            print("- [\(issue.severity.rawValue)] \(issue.message)")
        }
        if !failed, RouteTable.shown(for: config) {
            let table = RouteTable.lines(config, routes: config.routes(guest: detector.guest(for:)), only: only)
            if !table.isEmpty {
                print("")
                table.forEach { print($0) }
            }
        }
        if failed {
            throw ExitCode(1)
        }
    }

    // A config the lookup found is named, so nobody has to guess which of the two files was checked.
    static func heading(issues: [ConfigValidationIssue], location: ConfigLocation) -> String {
        guard case .found(let path) = location else {
            return issues.isEmpty ? "Config is valid." : "sand validate found issues:"
        }
        return issues.isEmpty ? "Config \(path) is valid." : "sand validate found issues in \(path):"
    }
}
