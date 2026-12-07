import Foundation
import Testing
@testable import sand

/// A guest home whose `~/actions-runner/run.sh` and `config.sh` write down the arguments they got and the runner's
/// input variables, so that a remote command sand would send over ssh can run here under bash as sshd would run it.
struct GuestStandIn {
    struct Seen: Equatable {
        let arguments: [String]
        let jitConfig: String?
        let token: String?
    }

    let home: URL

    init() throws {
        home = try TemporaryFolders.make("guest-home")
        let runner = home.appendingPathComponent("actions-runner")
        try FileManager.default.createDirectory(at: runner, withIntermediateDirectories: true)
        for script in ["run.sh", "config.sh"] {
            let path = runner.appendingPathComponent(script).path
            let text = """
            #!/bin/bash
            out="$HOME/seen-\(script)"
            : > "$out.arguments"
            for argument in "$@"; do printf '%s\\0' "$argument" >> "$out.arguments"; done
            if [ -n "${ACTIONS_RUNNER_INPUT_JITCONFIG+set}" ]; then printf '%s' "$ACTIONS_RUNNER_INPUT_JITCONFIG" > "$out.jitconfig"; fi
            if [ -n "${ACTIONS_RUNNER_INPUT_TOKEN+set}" ]; then printf '%s' "$ACTIONS_RUNNER_INPUT_TOKEN" > "$out.token"; fi

            """
            try Data(text.utf8).writeUnsynced(to: URL(fileURLWithPath: path))
            guard chmod(path, 0o755) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    /// Runs the last ssh argument as the guest user's shell runs it, without reading the Mac's login profiles.
    func run(sshArguments: [String], standardInput: Data?) async throws -> ProcessResult {
        let remote = try #require(sshArguments.last)
        let login = "/bin/bash -lc "
        try #require(remote.hasPrefix(login))
        let handle = try SystemProcessRunner().start(
            executable: "/bin/sh",
            arguments: ["-c", "/bin/bash -c " + remote.dropFirst(login.count)],
            environment: ["HOME": home.path],
            outputLimit: nil,
            lines: nil,
            standardInput: .data(standardInput ?? Data())
        )
        return try await handle.waitAsync()
    }

    func seen(_ script: String) -> Seen? {
        let out = home.appendingPathComponent("seen-\(script)")
        guard let arguments = try? Data(contentsOf: out.appendingPathExtension("arguments")) else {
            return nil
        }
        return Seen(
            arguments: arguments.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) },
            jitConfig: try? String(contentsOf: out.appendingPathExtension("jitconfig"), encoding: .utf8),
            token: try? String(contentsOf: out.appendingPathExtension("token"), encoding: .utf8)
        )
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path)
    }
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct OnDemandRegistrationInputTests {
    @Test func theJITConfigReachesTheRunnerOnStandardInputAndInNoArgument() async throws {
        let f = try await OnDemandFixture()
        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }
        f.listener.end(exitCode: 0)
        await task.value

        let listen = try #require(f.host.startedSSHArguments.last { $0.last?.contains("actions-runner/run.sh") == true })
        #expect(!f.host.startedSSHArguments.contains { $0.contains { $0.contains("jit-config-secret") } })
        let input = f.host.standardInputs.last { $0.remote == listen.last }?.data
        #expect(input == Data("jit-config-secret\n".utf8))

        let guest = try GuestStandIn()
        _ = try await guest.run(sshArguments: listen, standardInput: input)
        #expect(guest.seen("run.sh") == .init(arguments: [], jitConfig: "jit-config-secret", token: nil))
    }
}
