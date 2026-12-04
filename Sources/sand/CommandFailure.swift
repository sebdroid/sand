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

extension CommandFailure {
    init?(configErrorsIn issues: [ConfigValidationIssue], path: String) {
        let errors = issues.filter { $0.severity == .error }
        guard !errors.isEmpty else {
            return nil
        }
        self.init(problems: errors.map { "\(Config.expandPath(path)): \($0.message)" })
    }
}

extension ConfigValidator {
    // Throws the config's errors as one CommandFailure, and returns its warnings.
    func validateForCommand(_ config: Config, path: String) throws -> [ConfigValidationIssue] {
        let issues = validate(config)
        if let failure = CommandFailure(configErrorsIn: issues, path: path) {
            throw failure
        }
        return issues.filter { $0.severity == .warning }
    }
}
