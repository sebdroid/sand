import Foundation

struct GitHubProvisionerConfig: Equatable, Sendable {
    enum Registration: String, ConfigEnum, Sendable {
        case jit
        case token
    }

    let appId: Int?
    let clientId: String?
    let organization: String
    let repository: String?
    let privateKeyPath: String?
    let privateKeyCommand: [String]?
    let runnerName: String
    let labels: RunnerLabels
    let runnerGroup: String?
    let serverUrl: String?
    let registration: Registration?

    var resolvedRegistration: Registration {
        registration ?? .jit
    }

    var app: GitHubApp? {
        GitHubApp(appId: appId, clientId: clientId)
    }

    init(
        appId: Int? = nil,
        clientId: String? = nil,
        organization: String,
        repository: String?,
        privateKeyPath: String?,
        privateKeyCommand: [String]? = nil,
        runnerName: String,
        labels: RunnerLabels = RunnerLabels(),
        runnerGroup: String? = nil,
        serverUrl: String? = nil,
        registration: Registration? = nil
    ) {
        self.appId = appId
        self.clientId = clientId
        self.organization = organization
        self.repository = repository
        self.privateKeyPath = privateKeyPath
        self.privateKeyCommand = privateKeyCommand
        self.runnerName = runnerName
        self.labels = labels
        self.runnerGroup = runnerGroup
        self.serverUrl = serverUrl
        self.registration = registration
    }

    var privateKeySource: GitHubAppKeySource? {
        GitHubAppKeySource(path: privateKeyPath, command: privateKeyCommand)
    }
}

struct GitHubProvisioner: Sendable {
    static let tarballRemotePath = "actions-runner.tar.gz"

    static func uniqueRunnerName(base: String) -> String {
        "\(base)-\(String(format: "%05x", Int.random(in: 0..<0x100000)))"
    }

    // VMLifecycle knows the runner's session by this command's first word, so nothing goes in front of it.
    static let runCommand = "~/actions-runner/run.sh"
    static let configuredCommand = "echo \"Runner configured, starting ~/actions-runner/run.sh\""
    static let jitConfigVariable = "ACTIONS_RUNNER_INPUT_JITCONFIG"
    static let tokenVariable = "ACTIONS_RUNNER_INPUT_TOKEN"

    // config.sh registers the runner from inside the VM, so its exit is GitHub's answer to the registration. It is
    // given every label, as a just-in-time registration is, so that a label the config removes stays off; it refuses
    // --no-default-labels without --labels, and sand validate refuses a route left with no label.
    func configureCommand(config: GitHubProvisionerConfig, host: GitHubHost, runnerName: String, labels: [String]) -> String {
        let url = host.scopeURL(organization: config.organization, repository: config.repository)
        let runnerGroupArgument = config.runnerGroup.map { " --runnergroup \(Self.shellQuote($0))" } ?? ""
        let labelsArgument = Self.shellQuote(labels.joined(separator: ","))
        return "~/actions-runner/config.sh --url \(url) --name \(runnerName) --ephemeral --unattended --replace --no-default-labels --labels \(labelsArgument)\(runnerGroupArgument)"
    }

    // The runner reads an argument it was not given from the variable ACTIONS_RUNNER_INPUT_<name>.
    static func tokenInput(_ registrationToken: String) -> CommandInput {
        .exporting([.init(name: tokenVariable, value: registrationToken)])
    }

    static func jitConfigInput(_ encodedJITConfig: String) -> CommandInput {
        .exporting([.init(name: jitConfigVariable, value: encodedJITConfig)])
    }

    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    var extractCommands: [String] {
        [
            "rm -rf ~/actions-runner && mkdir ~/actions-runner",
            "tar xzf ~/\(Self.tarballRemotePath) -C ~/actions-runner",
            "echo \"Runner extracted\""
        ]
    }
}
