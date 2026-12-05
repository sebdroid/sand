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

    static let outputLimit = 1 << 20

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
            arguments: Self.connectionOptions + [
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
        return Self.connectionOptions + [
            "-p", String(config.port),
            "\(config.user)@\(host)",
            "/bin/bash -lc '\(escaped)'"
        ]
    }
}
