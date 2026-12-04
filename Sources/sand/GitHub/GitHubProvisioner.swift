import Foundation

struct GitHubProvisionerConfig: Decodable, Sendable {
    let appId: Int
    let organization: String
    let repository: String?
    var privateKeyPath: String?
    var privateKeyCommand: [String]?
    let runnerName: String
    let extraLabels: [String]?
    let runnerGroup: String?
    let serverUrl: String?

    init(
        appId: Int,
        organization: String,
        repository: String?,
        privateKeyPath: String?,
        privateKeyCommand: [String]? = nil,
        runnerName: String,
        extraLabels: [String]?,
        runnerGroup: String? = nil,
        serverUrl: String? = nil
    ) {
        self.appId = appId
        self.organization = organization
        self.repository = repository
        self.privateKeyPath = privateKeyPath
        self.privateKeyCommand = privateKeyCommand
        self.runnerName = runnerName
        self.extraLabels = extraLabels
        self.runnerGroup = runnerGroup
        self.serverUrl = serverUrl
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.appId = try container.decode(Int.self, forKey: .appId)
        self.organization = try container.decode(String.self, forKey: .organization)
        self.repository = try container.decodeIfPresent(String.self, forKey: .repository)
        self.privateKeyPath = try container.decodeIfPresent(String.self, forKey: .privateKeyPath)
        self.privateKeyCommand = try Self.decodeCommand(container, forKey: .privateKeyCommand)
        self.runnerName = try container.decode(String.self, forKey: .runnerName)
        self.extraLabels = try container.decodeIfPresent([String].self, forKey: .extraLabels)
        self.runnerGroup = try container.decodeIfPresent(String.self, forKey: .runnerGroup)
        self.serverUrl = try container.decodeIfPresent(String.self, forKey: .serverUrl)
    }

    private static func decodeCommand(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) throws -> [String]? {
        do {
            return try container.decodeIfPresent([String].self, forKey: key)
        } catch let error as DecodingError {
            guard case .typeMismatch = error, (try? container.decode(String.self, forKey: key)) != nil else {
                throw error
            }
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "must be a list (the program, then each argument), for example [/usr/bin/security, find-generic-password, -s, sand-github-app, -w]. To use a shell, write [/bin/zsh, -c, \"...\"]."
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case appId
        case organization
        case repository
        case privateKeyPath
        case privateKeyCommand
        case runnerName
        case extraLabels
        case runnerGroup
        case serverUrl
    }

    var privateKeySource: GitHubAppKeySource? {
        switch (privateKeyPath, privateKeyCommand) {
        case let (path?, nil):
            return .file(path)
        case let (nil, command?):
            return .command(command)
        default:
            return nil
        }
    }
}

struct GitHubProvisioner: Sendable {
    static let tarballRemotePath = "actions-runner.tar.gz"

    static func uniqueRunnerName(base: String) -> String {
        "\(base)-\(String(format: "%05x", Int.random(in: 0..<0x100000)))"
    }

    func script(
        config: GitHubProvisionerConfig,
        host: GitHubHost,
        runnerName: String,
        runnerToken: String
    ) -> [String] {
        let labels = labelsString(extraLabels: config.extraLabels)
        let url = host.scopeURL(organization: config.organization, repository: config.repository)
        let runnerGroupArgument = config.runnerGroup.map { " --runnergroup \(Self.shellQuote($0))" } ?? ""
        return [
            "rm -rf ~/actions-runner && mkdir ~/actions-runner",
            "tar xzf ~/\(Self.tarballRemotePath) -C ~/actions-runner",
            "echo \"Runner extracted\"",
            "~/actions-runner/config.sh --url \(url) --name \(runnerName) --token \(runnerToken) --ephemeral --unattended --replace --labels \(labels)\(runnerGroupArgument)",
            "echo \"Runner configured, starting ~/actions-runner/run.sh\"",
            "~/actions-runner/run.sh"
        ]
    }

    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func labelsString(extraLabels: [String]?) -> String {
        var labels = ["sand"]
        if let extraLabels {
            labels.append(contentsOf: extraLabels)
        }
        return labels.joined(separator: ",")
    }
}
