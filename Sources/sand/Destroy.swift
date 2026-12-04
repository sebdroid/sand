import ArgumentParser
import Foundation

@available(macOS 15.0, *)
struct Destroy: AsyncParsableCommand {
    @Option(name: .shortAndLong)
    var config: String = Config.defaultPath
    @OptionGroup
    var logLevel: LogLevelOptions

    func run() async throws {
        let level = logLevel.resolvedLevel()
        let logSink = try logLevel.makeLogFileSink()
        let logger = Logger(label: "sand.destroy", minimumLevel: level, sink: logSink)
        try DependencyChecker.requireCommands(["tart"])
        let config = try Config.loadForCommand(path: config)
        try ConfigValidator().validateForCommand(config, path: self.config, logger: logger)
        let tart = Tart(processRunner: SystemProcessRunner(), logger: Logger(label: "tart.destroy", minimumLevel: level, sink: logSink))
        let destroyer = VMDestroyer(tart: tart, logger: logger)
        var firstError: Error?
        for runner in config.runners {
            do {
                try await destroyer.destroy(name: runner.name)
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
    }
}
