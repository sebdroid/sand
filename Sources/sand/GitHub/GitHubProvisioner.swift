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
    let extraLabels: [String]?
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
        extraLabels: [String]?,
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
        self.extraLabels = extraLabels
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
    private static let osLabels = ["osx": "macOS", "linux": "Linux"]
    private static let architectureLabels = ["x64": "X64", "arm64": "ARM64", "arm": "ARM"]

    static func uniqueRunnerName(base: String) -> String {
        "\(base)-\(String(format: "%05x", Int.random(in: 0..<0x100000)))"
    }

    // VMLifecycle knows the runner's session by this command's first word, so nothing goes in front of it.
    static let runCommand = "~/actions-runner/run.sh"
    static let configuredCommand = "echo \"Runner configured, starting ~/actions-runner/run.sh\""
    static let jitConfigVariable = "ACTIONS_RUNNER_INPUT_JITCONFIG"
    static let tokenVariable = "ACTIONS_RUNNER_INPUT_TOKEN"

    // config.sh registers the runner from inside the VM, so its exit is GitHub's answer to the registration.
    func configureCommand(config: GitHubProvisionerConfig, host: GitHubHost, runnerName: String) -> String {
        let labels = labelsString(extraLabels: config.extraLabels)
        let url = host.scopeURL(organization: config.organization, repository: config.repository)
        let runnerGroupArgument = config.runnerGroup.map { " --runnergroup \(Self.shellQuote($0))" } ?? ""
        return "~/actions-runner/config.sh --url \(url) --name \(runnerName) --ephemeral --unattended --replace --labels \(labels)\(runnerGroupArgument)"
    }

    // The runner reads an argument it was not given from the variable ACTIONS_RUNNER_INPUT_<name>.
    static func tokenInput(_ registrationToken: String) -> CommandInput {
        .exporting([.init(name: tokenVariable, value: registrationToken)])
    }

    static func jitConfigInput(_ encodedJITConfig: String) -> CommandInput {
        .exporting([.init(name: jitConfigVariable, value: encodedJITConfig)])
    }

    // config.sh adds self-hosted, OS and architecture itself and splits --labels on commas, dropping empty and
    // case-insensitive duplicate labels. A just-in-time runner skips config.sh, so sand sends the same set.
    static func labels(platform: String, extraLabels: [String]?) -> [String] {
        let parts = platform.split(separator: "-", maxSplits: 1).map(String.init)
        let os = parts.first.flatMap { osLabels[$0] }
        let architecture = parts.last.flatMap { architectureLabels[$0] }
        let extras = (extraLabels ?? []).flatMap { $0.split(separator: ",").map(String.init) }
        var seen = Set<String>()
        return (["self-hosted"] + [os, architecture].compactMap { $0 } + ["sand"] + extras).filter { seen.insert($0.lowercased()).inserted }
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

    private func labelsString(extraLabels: [String]?) -> String {
        var labels = ["sand"]
        if let extraLabels {
            labels.append(contentsOf: extraLabels)
        }
        return labels.joined(separator: ",")
    }
}
