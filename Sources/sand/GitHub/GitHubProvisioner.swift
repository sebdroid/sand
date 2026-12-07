import Foundation

struct GitHubProvisionerConfig: Decodable, Equatable, Sendable {
    enum Registration: String, ConfigEnum, Sendable {
        case jit
        case token
    }

    let appId: Int?
    let clientId: String?
    let organization: String
    let repository: String?
    var privateKeyPath: String?
    var privateKeyCommand: [String]?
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

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            appId: try container.decodeIfPresent(Int.self, forKey: .appId),
            clientId: try container.decodeIfPresent(String.self, forKey: .clientId),
            organization: try container.decode(String.self, forKey: .organization),
            repository: try container.decodeIfPresent(String.self, forKey: .repository),
            privateKeyPath: try container.decodeIfPresent(String.self, forKey: .privateKeyPath),
            privateKeyCommand: try GitHubAppKeySource.decodeCommand(container, forKey: .privateKeyCommand),
            runnerName: try container.decode(String.self, forKey: .runnerName),
            extraLabels: try container.decodeIfPresent([String].self, forKey: .extraLabels),
            runnerGroup: try container.decodeIfPresent(String.self, forKey: .runnerGroup),
            serverUrl: try container.decodeIfPresent(String.self, forKey: .serverUrl),
            registration: try container.decodeIfPresent(Registration.self, forKey: .registration)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case appId, clientId, organization, repository, privateKeyPath, privateKeyCommand
        case runnerName, extraLabels, runnerGroup, serverUrl, registration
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

    func script(
        config: GitHubProvisionerConfig,
        host: GitHubHost,
        runnerName: String,
        runnerToken: String,
        assembled: Bool = false
    ) -> [String] {
        (assembled ? [] : extractCommands)
            + configureCommands(config: config, host: host, runnerName: runnerName, runnerToken: runnerToken)
            + [Self.tokenRunCommand]
    }

    static let tokenRunCommand = "~/actions-runner/run.sh"

    // config.sh registers the runner from inside the VM, so its exit is GitHub's answer to the registration.
    func configureCommands(config: GitHubProvisionerConfig, host: GitHubHost, runnerName: String, runnerToken: String) -> [String] {
        let labels = labelsString(extraLabels: config.extraLabels)
        let url = host.scopeURL(organization: config.organization, repository: config.repository)
        let runnerGroupArgument = config.runnerGroup.map { " --runnergroup \(Self.shellQuote($0))" } ?? ""
        return [
            "~/actions-runner/config.sh --url \(url) --name \(runnerName) --token \(runnerToken) --ephemeral --unattended --replace --labels \(labels)\(runnerGroupArgument)",
            "echo \"Runner configured, starting ~/actions-runner/run.sh\""
        ]
    }

    func jitScript(encodedJITConfig: String, assembled: Bool = false) -> [String] {
        (assembled ? [] : extractCommands) + [runCommand(encodedJITConfig: encodedJITConfig)]
    }

    func runCommand(encodedJITConfig: String) -> String {
        "~/actions-runner/run.sh --jitconfig \(Self.shellQuote(encodedJITConfig))"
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
