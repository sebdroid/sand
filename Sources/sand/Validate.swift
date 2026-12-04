import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Validate: ParsableCommand {
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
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
        let issues = ConfigValidator().validate(config)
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
