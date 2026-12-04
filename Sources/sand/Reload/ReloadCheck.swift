import Foundation

// What sand run checks in a config before it serves it, the same at start and before a reload.
struct StartCheck {
    let warnings: [ConfigValidationIssue]
    let errors: [ConfigValidationIssue]
    let unknownOnly: [ConfigValidationIssue]
    let nothingToServe: String?

    init(_ config: Config, only: [String], validator: ConfigValidator) {
        let issues = validator.validate(config)
        warnings = issues.filter { $0.severity == .warning }
        errors = issues.filter { $0.severity == .error }
        unknownOnly = validator.validateOnly(only, config: config)
        nothingToServe = errors.isEmpty && unknownOnly.isEmpty ? Run.nothingToServe(config, only: only) : nil
    }

    // The texts sand validate prints.
    var problems: [String] {
        (errors + unknownOnly).map { "[\($0.severity.rawValue)] \($0.message)" } + (nothingToServe.map { ["[error] \($0)"] } ?? [])
    }
}

enum ReloadProblemKind: Sendable, Equatable {
    // Stays wrong until the file changes.
    case content
    // Can come right by itself: a tool, a key, the lock, or the program that checks the config.
    case environment
}

enum ReloadVerdict: Sendable {
    case valid(Config)
    case invalid(ReloadProblemKind, [String])

    var problems: [String] {
        if case .invalid(_, let problems) = self {
            return problems
        }
        return []
    }
}

// The checks a candidate config passes before sand drains for it: the start checks, then the parts of
// RunSetup.make that can throw.
struct ReloadCheck: Sendable {
    let only: [String]
    let guestDetector: GuestOSDetector
    let stateDirectory: URL
    let logger: Logger
    var missingCommands: @Sendable ([String]) -> [String] = { DependencyChecker.missingCommands($0) }

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) -> ReloadVerdict {
        let config: Config
        do {
            config = try Config.loadForCommand(snapshot)
        } catch {
            return .invalid(.content, Self.describe(error))
        }
        let start = StartCheck(config, only: only, validator: ConfigValidator(detector: guestDetector))
        guard start.problems.isEmpty else {
            return .invalid(Self.onlyKeyFileProblems(start, config: config) ? .environment : .content, start.problems)
        }
        let missing = missingCommands(["tart", "ssh", "scp"])
        guard missing.isEmpty else {
            return .invalid(.environment, [DependencyChecker.missingMessage(missing)])
        }
        let detector = guestDetector
        do {
            try RunSetup.preflight(config: config, only: only, guest: { detector.guest(for: $0) }, stateDirectory: stateDirectory, holdsStateLock: holdsStateLock, logger: logger)
        } catch {
            return .invalid(.environment, Self.describe(error))
        }
        return .valid(config)
    }

    // A key file that lands after the config that names it comes right without a change to the config.
    static func onlyKeyFileProblems(_ start: StartCheck, config: Config) -> Bool {
        let paths = config.runners.compactMap { $0.provisioner.github?.privateKeyPath } + config.github.compactMap(\.privateKeyPath)
        let keyProblems = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.compactMap(ConfigValidator.privateKeyProblem)
        return !start.errors.isEmpty && start.unknownOnly.isEmpty && start.errors.allSatisfy { error in
            keyProblems.contains { error.message.hasSuffix($0) }
        }
    }

    static func describe(_ error: Error) -> [String] {
        if let failure = error as? CommandFailure {
            return failure.problems
        }
        if let described = (error as? LocalizedError)?.errorDescription {
            return [described]
        }
        return [String(describing: error)]
    }
}
