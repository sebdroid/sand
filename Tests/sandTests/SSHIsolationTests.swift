import Testing
@testable import sand

struct SSHIsolationTests {
    private static let isolation = [
        "-F", "none",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
        "-o", "ClearAllForwardings=yes",
        "-o", "SendEnv=LANG LC_*"
    ]

    private func makeClient() -> (SSHClient, SSHProcessRunner) {
        let runner = SSHProcessRunner()
        let ssh = SSHClient(
            processRunner: runner,
            host: "10.0.0.1",
            config: .init(user: "admin", password: "pw", port: 2222)
        )
        return (ssh, runner)
    }

    @Test func execIgnoresHostConfigAndDisablesForwarding() async throws {
        let (ssh, runner) = makeClient()
        _ = try await ssh.exec(command: "true")
        let call = try #require(runner.runCalls.first)
        #expect(call.executable == "sshpass")
        #expect(Array(call.arguments.dropFirst(3).prefix(Self.isolation.count)) == Self.isolation)
        let destination = try #require(call.arguments.firstIndex(of: "admin@10.0.0.1"))
        let lastIsolation = try #require(call.arguments.firstIndex(of: "ClearAllForwardings=yes"))
        #expect(lastIsolation < destination)
    }

    @Test func copyIgnoresHostConfigAndDisablesForwarding() async throws {
        let (ssh, runner) = makeClient()
        _ = try await ssh.copy(localPath: "/tmp/a", remotePath: "/tmp/b")
        let expected = SSHProcessRunner.Call(
            executable: "sshpass",
            arguments: ["-p", "pw", "scp"] + Self.isolation + [
                "-o", "PreferredAuthentications=password",
                "-o", "PubkeyAuthentication=no",
                "-o", "IdentitiesOnly=yes",
                "-o", "StrictHostKeyChecking=no",
                "-o", "UserKnownHostsFile=/dev/null",
                "-o", "LogLevel=ERROR",
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=30",
                "-o", "ServerAliveCountMax=6",
                "-P", "2222",
                "/tmp/a",
                "admin@10.0.0.1:/tmp/b"
            ],
            wait: true
        )
        #expect(runner.runCalls == [expected])
    }

    @Test func startNeverEnablesForwarding() throws {
        let (ssh, runner) = makeClient()
        _ = try ssh.start(command: "true")
        let arguments = try #require(runner.startCalls.first).arguments
        #expect(arguments.filter { $0 == "-F" }.count == 1)
        for forbidden in ["ForwardAgent=yes", "ForwardX11=yes", "-A", "-X", "-Y"] {
            #expect(!arguments.contains(forbidden))
        }
    }
}
