import Foundation

// What sand run checks in a config before it serves it, the same at start and before a reload.
struct StartCheck {
    let warnings: [ConfigValidationIssue]
    let errors: [ConfigValidationIssue]
    let unknownOnly: [ConfigValidationIssue]
    let nothingToServe: String?

    init(_ config: Config, only: [String], validator: ConfigValidator) {
        let issues = validator.validate(config) + validator.validateMacOSGuests(config, only: only)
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
    // Can come right by itself: a tool, a key file or command, the lock, or the program that checks the config.
    case environment
}

enum ReloadVerdict: Sendable {
    // The keys and secrets are the ones the check loaded, which a change that needs no reload puts in place of the
    // running ones.
    case valid(Config, keys: GitHubAppKeys = GitHubAppKeys(), secrets: ScriptInputs = ScriptInputs())
    case invalid(ReloadProblemKind, [String])

    var problems: [String] {
        if case .invalid(_, let problems) = self {
            return problems
        }
        return []
    }
}

// The checks a candidate config passes before sand drains for it: the start checks and no unknown key, then the
// parts of RunSetup.make that can throw.
struct ReloadCheck: Sendable {
    let only: [String]
    let guestDetector: GuestOSDetector
    let stateDirectory: URL
    let logger: Logger
    var missingCommands: @Sendable ([String]) -> [String] = { DependencyChecker.missingCommands($0) }

    func check(_ snapshot: ConfigSnapshot, holdsStateLock: Bool) async -> ReloadVerdict {
        let config: Config
        switch Self.fileChecks(snapshot, only: only, validator: ConfigValidator(detector: guestDetector)) {
        case .valid(let checked, _, _):
            config = checked
        case let invalid:
            return invalid
        }
        let missing = missingCommands(["tart", "ssh", "scp"])
        guard missing.isEmpty else {
            return .invalid(.environment, [DependencyChecker.missingMessage(missing)])
        }
        let detector = guestDetector
        let loaded: (keys: GitHubAppKeys, secrets: ScriptInputs)
        do {
            loaded = try await RunSetup.preflight(config: config, only: only, guest: { detector.guest(for: $0) }, stateDirectory: stateDirectory, holdsStateLock: holdsStateLock, logger: logger)
        } catch {
            return .invalid(.environment, Self.describe(error))
        }
        return .valid(config, keys: loaded.keys, secrets: loaded.secrets)
    }

    // The checks of the file itself: it loads, the validator, --only and nothing to serve pass, and it has no key sand
    // does not know. A start only warns about such a key, so a mistyped one falls back to its default unnoticed.
    static func fileChecks(_ snapshot: ConfigSnapshot, only: [String], validator: ConfigValidator) -> ReloadVerdict {
        let config: Config
        do {
            config = try Config.loadForCommand(snapshot)
        } catch {
            return .invalid(.content, describe(error))
        }
        let start = StartCheck(config, only: only, validator: validator)
        let unknownKeys = config.keyIssues.filter { $0.severity == .warning }.map {
            unknownKeyProblem("[\($0.severity.rawValue)] \($0.message)")
        }
        let problems = start.problems + unknownKeys
        guard problems.isEmpty else {
            return .invalid(unknownKeys.isEmpty && onlyKeyFileProblems(start, config: config) ? .environment : .content, problems)
        }
        return .valid(config)
    }

    static func unknownKeyProblem(_ line: String, program: String? = nil) -> String {
        let who = program.map { "\($0), the program sand restarts with," } ?? "sand"
        return "\(line) (a reload refuses a config with a key \(who) does not know)"
    }

    // A key or secret file that lands after the config that names it comes right without a change to the config.
    static func onlyKeyFileProblems(_ start: StartCheck, config: Config) -> Bool {
        let paths = config.runners.compactMap { $0.provisioner.github?.privateKeyPath } + config.github.compactMap(\.privateKeyPath)
        let secretFiles = config.script.flatMap { entry in entry.secrets.compactMap { name, secret in secret.path.map { (name, $0) } } }
        let keyProblems = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.compactMap(ConfigValidator.privateKeyProblem)
            + secretFiles.compactMap { name, path in ConfigValidator.secretFileProblem(path.trimmingCharacters(in: .whitespacesAndNewlines), name: name) }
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
