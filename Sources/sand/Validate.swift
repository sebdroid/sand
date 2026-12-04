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
        let expandedPath = Config.expandPath(config)
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw ValidationError("Config file not found at \(expandedPath).")
        }
        let config: Config
        do {
            config = try Config.load(path: expandedPath)
        } catch {
            throw ValidationError("Failed to load config at \(expandedPath): \(Config.describeLoadError(error))")
        }
        let detector = GuestOSDetector()
        let validator = ConfigValidator(detector: detector)
        let issues = validator.validate(config)
            + validator.validateOnly(only, config: config)
            + validator.validateMacOSGuests(config, detector: detector, only: only)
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
