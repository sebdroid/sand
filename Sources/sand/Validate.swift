import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Validate: ParsableCommand {
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
    @Option(name: .long, help: "Check this Mac as serving only this runner type or runners entry. Repeat it to name more.")
    var only: [String] = []
    @OptionGroup
    var logLevel: LogLevelOptions

    func run() throws {
        let config: Config
        do {
            config = try Config.loadForCommand(path: self.config)
        } catch var failure as CommandFailure {
            failure.exitCode = EXIT_FAILURE
            throw failure
        }
        let detector = GuestOSDetector()
        let validator = ConfigValidator(detector: detector)
        let issues = validator.validate(config)
            + validator.validateOnly(only, config: config)
            + validator.validateMacOSGuests(config, detector: detector, only: only)
            + ConfigFileSafety.issues(for: config, at: Config.expandPath(self.config))
        let failed = issues.contains { $0.severity == .error }
        if issues.isEmpty {
            print("Config is valid.")
        } else {
            print("sand validate found issues:")
            for issue in issues {
                print("- [\(issue.severity.rawValue)] \(issue.message)")
            }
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
}
