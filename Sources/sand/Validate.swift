import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Validate: ParsableCommand {
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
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
        let issues = validator.validate(config) + validator.validateMacOSGuests(config, detector: detector)
        if issues.isEmpty {
            print("Config is valid.")
            return
        }
        print("sand validate found issues:")
        for issue in issues {
            print("- [\(issue.severity.rawValue)] \(issue.message)")
        }
        if issues.contains(where: { $0.severity == .error }) {
            throw ExitCode(1)
        }
    }
}
