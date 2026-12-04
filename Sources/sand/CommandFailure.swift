import Darwin
import Foundation

struct CommandFailure: Error, Equatable {
    let problems: [String]
    var exitCode: Int32 = EX_CONFIG
}

extension Config {
    static func loadForCommand(path: String) throws -> Config {
        let expandedPath = expandPath(path)
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw CommandFailure(problems: ["config file not found: \(expandedPath)"])
        }
        do {
            return try load(path: expandedPath)
        } catch let error as DecodingError {
            throw CommandFailure(problems: ["\(expandedPath): \(describeLoadError(error))"])
        } catch {
            throw CommandFailure(problems: ["cannot read \(expandedPath): \(fileErrorReason(error))"])
        }
    }
}

extension ConfigValidator {
    func validateForCommand(_ config: Config, path: String, logger: Logger) throws {
        let issues = validate(config)
        let errors = issues.filter { $0.severity == .error }
        guard errors.isEmpty else {
            throw CommandFailure(problems: errors.map { "\(Config.expandPath(path)): \($0.message)" })
        }
        for warning in issues where warning.severity == .warning {
            logger.warning("\(warning.message)")
        }
    }
}
