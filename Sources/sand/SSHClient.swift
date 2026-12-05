import Foundation

enum SSHClientError: LocalizedError, CustomStringConvertible {
    case askpassHelperUnavailable

    var description: String {
        "could not find the path of the sand executable to use as the ssh askpass helper"
    }

    var errorDescription: String? {
        description
    }
}

struct SSHClient {
    let processRunner: ProcessRunning
    let host: String
    let config: Config.SSH
    var askpassPath: String? = SSHAskpass.helperPath
    var identity: SSHIdentity? = nil

    static let connectionOptions = [
        "-F", "none",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
        "-o", "ClearAllForwardings=yes",
        "-o", "SendEnv=LANG LC_*",
        "-o", "PreferredAuthentications=password",
        "-o", "NumberOfPasswordPrompts=1",
        "-o", "PubkeyAuthentication=no",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-o", "LogLevel=ERROR",
        "-o", "ConnectTimeout=10",
        "-o", "ServerAliveInterval=30",
        "-o", "ServerAliveCountMax=6"
    ]

    /// Today's options with host key checking turned on against the VM's own known-hosts file. The alias keeps the pin
    /// when the VM's address changes, and only the pinned key type is offered.
    static func pinnedOptions(_ identity: SSHIdentity) -> [String] {
        connectionOptions.flatMap { option -> [String] in
            switch option {
            case "StrictHostKeyChecking=no":
                return ["StrictHostKeyChecking=yes"]
            case "UserKnownHostsFile=/dev/null":
                return [
                    "UserKnownHostsFile=\(configValue(identity.knownHosts))",
                    "-o", "GlobalKnownHostsFile=/dev/null",
                    "-o", "HostKeyAlias=\(identity.hostKeyAlias)",
                    "-o", "HostKeyAlgorithms=ssh-ed25519",
                    "-o", "UpdateHostKeys=no",
                    "-o", "CheckHostIP=no",
                ]
            default:
                return [option]
            }
        }
    }

    // ssh expands % tokens in file options and splits them on whitespace unless quoted.
    static func configValue(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "%", with: "%%")
        return escaped.contains(where: \.isWhitespace) ? "\"\(escaped)\"" : escaped
    }

    static let outputLimit = 1 << 20

    var options: [String] {
        identity.map(Self.pinnedOptions) ?? Self.connectionOptions
    }

    func exec(command: String) async throws -> ProcessResult? {
        return try await processRunner.run(
            executable: "ssh",
            arguments: sshArguments(command: command),
            environment: askpassEnvironment(),
            outputLimit: Self.outputLimit,
            wait: true
        )
    }

    func start(command: String) throws -> ProcessHandle {
        try start(command: command, lines: nil)
    }

    func start(command: String, lines: OutputLines?) throws -> ProcessHandle {
        try processRunner.start(
            executable: "ssh",
            arguments: sshArguments(command: command),
            environment: askpassEnvironment(),
            outputLimit: Self.outputLimit,
            lines: lines
        )
    }

    func copy(localPath: String, remotePath: String) async throws -> ProcessResult? {
        return try await processRunner.run(
            executable: "scp",
            arguments: options + [
                "-P", String(config.port),
                localPath,
                "\(config.user)@\(host):\(remotePath)"
            ],
            environment: askpassEnvironment(),
            outputLimit: Self.outputLimit,
            wait: true
        )
    }

    func checkConnection() async throws {
        _ = try await exec(command: "true")
    }

    private func askpassEnvironment() throws -> [String: String] {
        guard let askpassPath else {
            throw SSHClientError.askpassHelperUnavailable
        }
        return SSHAskpass.environment(password: config.password, helperPath: askpassPath)
    }

    private func sshArguments(command: String) -> [String] {
        let escaped = command.replacingOccurrences(of: "'", with: "'\"'\"'")
        return options + [
            "-p", String(config.port),
            "\(config.user)@\(host)",
            "/bin/bash -lc '\(escaped)'"
        ]
    }
}
