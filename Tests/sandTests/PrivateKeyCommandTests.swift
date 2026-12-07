import Darwin
import Foundation
import Testing
@testable import sand

private func runCommand(_ command: [String], runner: PrivateKeyCommand = PrivateKeyCommand()) async throws(GitHubAppKeyError) -> String {
    let program = try PrivateKeyCommand.resolve(command[0])
    let output = try await runner.run(program: program, arguments: Array(command.dropFirst()))
    return String(decoding: output, as: UTF8.self)
}

private func loadError(_ command: [String], runner: PrivateKeyCommand = PrivateKeyCommand()) async -> GitHubAppKeyError? {
    do {
        _ = try await GitHubAppKeyLoader.loadCommand(command, runner: runner)
        return nil
    } catch {
        return error
    }
}

private func catting(_ contents: String) throws -> [String] {
    ["/bin/cat", try writeTempFile(contents: contents, suffix: ".out").path]
}

private func waitUntilGone(_ pid: pid_t, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await waitUntil("process \(pid) to be gone", every: .milliseconds(10), sourceLocation: sourceLocation) { kill(pid, 0) != 0 }
}

// Counted from when the command has started, so a slow spawn on a busy machine is not counted, and well inside the
// suite's time limit.
private let stoppedWithin: Duration = .seconds(90)

private func timedFromStart<T: Sendable>(
    until started: @escaping @Sendable () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ command: @escaping @Sendable () async -> T
) async throws -> (result: T, took: Duration) {
    let task = Task { await command() }
    try await waitUntil("the command to start", every: .milliseconds(10), sourceLocation: sourceLocation, started)
    let begun = ContinuousClock.now
    let result = await task.value
    return (result, ContinuousClock.now - begun)
}

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(2))) struct PrivateKeyCommandTests {
    @Test func keyFromACommandSignsATokenThatVerifies() async throws {
        let key = try generateRSAKey()
        let command = try catting(key.pem)
        let config = try ConfigYAML.load(ConfigYAML.githubWarm(key: "privateKeyCommand: \(ConfigYAML.list(command))"))
        let keys = try await loadAppKeys(config)
        let token = try GitHubAuth(app: .appId(1), key: #require(keys.holder(for: config.github[0].privateKeySource))).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func pemWithSurroundingWhitespaceCRLFAndNoFinalNewlineIsAccepted() async throws {
        let key = try generateRSAKey()
        let noisy = "\n\n  " + key.pem.trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: "\r\n") + "  "
        let loaded = try await GitHubAppKeyLoader.loadCommand(try catting(noisy))
        let token = try GitHubAuth(app: .appId(1), key: GitHubAppKeyHolder(source: .command([]), key: loaded)).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func hexOutputIsDecoded() async throws {
        let key = try generateRSAKey()
        let hex = Data(key.pem.utf8).map { String(format: "%02x", $0) }.joined()
        let loaded = try await GitHubAppKeyLoader.loadCommand(try catting(hex + "\n"))
        let token = try GitHubAuth(app: .appId(1), key: GitHubAppKeyHolder(source: .command([]), key: loaded)).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func base64OutputIsDecoded() async throws {
        let key = try generateRSAKey()
        let loaded = try await GitHubAppKeyLoader.loadCommand(try catting(Data(key.pem.utf8).base64EncodedString() + "\n"))
        let token = try GitHubAuth(app: .appId(1), key: GitHubAppKeyHolder(source: .command([]), key: loaded)).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func outputThatIsNotAKeyIsRejectedWithoutShowingIt() async throws {
        let error = await loadError(try catting("sentinel-4b1d\n"))
        #expect(error == .notAKey(subject: "the output of /bin/cat", reason: "no PEM BEGIN line found"))
        #expect(error?.description.contains("sentinel") == false)
        let hexOfNotPEM = await loadError(try catting("deadbeef\n"))
        #expect(hexOfNotPEM == .notAKey(subject: "the output of /bin/cat", reason: "no PEM BEGIN line found"))
        let encrypted = "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\n\nAAAA\n-----END RSA PRIVATE KEY-----\n"
        let encryptedError = await loadError(try catting(encrypted))
        #expect(encryptedError == .notAKey(subject: "the output of /bin/cat", reason: "PEM headers are not supported; the key may be encrypted"))
    }

    @Test func nonzeroExitReportsStatusAndStderrSizeOnly() async {
        let error = await loadError(["/bin/sh", "-c", "echo sentinel-out; echo sentinel-err >&2; exit 3", "secret-argument"])
        #expect(error == .exited(program: "/bin/sh", status: 3, stderrBytes: 13))
        #expect(error?.description == "/bin/sh exited with status 3 (it wrote 13 bytes to standard error, not shown)")
        #expect(error?.description.contains("sentinel") == false)
        #expect(error?.description.contains("secret-argument") == false)
    }

    @Test func signalIsReported() async {
        let error = await loadError(["/bin/sh", "-c", "kill -9 $$"])
        #expect(error == .signaled(program: "/bin/sh", signal: 9))
        #expect(error?.description == "/bin/sh was stopped by signal 9")
    }

    @Test func missingProgramIsFoundBeforeAnythingRuns() async throws {
        let bare = await loadError(["sand-no-such-program-4b1d"])
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        #expect(bare == .programNotFound(name: "sand-no-such-program-4b1d", searchPath: path))
        #expect(bare?.description == "program not found: sand-no-such-program-4b1d (searched PATH \(path))")
        let absolute = await loadError(["/nonexistent/sand-key-tool"])
        #expect(absolute?.description == "program not found: /nonexistent/sand-key-tool")
        #expect(try PrivateKeyCommand.resolve("sh", path: "/nonexistent:/bin") == "/bin/sh")
    }

    @Test func fileWithoutExecutePermissionIsReported() async throws {
        let script = try writeTempFile(contents: "#!/bin/sh\necho hi\n", suffix: ".sh")
        let error = await loadError([script.path])
        #expect(error?.description == "\(script.path) is not executable")
    }

    @Test func emptyOrBlankOutputIsReported() async {
        #expect(await loadError(["/usr/bin/true"]) == .emptyOutput(program: "/usr/bin/true"))
        #expect(await loadError(["/bin/sh", "-c", "printf '  \\n\\n'"])?.description == "/bin/sh printed nothing on standard output")
    }

    @Test func outputOverTheLimitStopsTheCommand() async {
        let error = await loadError(["/usr/bin/yes"])
        #expect(error == .outputTooLarge(program: "/usr/bin/yes", limit: 65_536))
        #expect(error?.description == "/usr/bin/yes printed more than 65536 bytes on standard output and was stopped")
    }

    @Test func timeLimitStopsTheWholeProcessGroup() async throws {
        let pidFile = try writeTempFile(contents: "", suffix: ".pid")
        let runner = PrivateKeyCommand(timeLimit: 2, killGrace: 1)
        let (error, took) = try await timedFromStart(until: { (try? Data(contentsOf: pidFile))?.isEmpty == false }) {
            await loadError(["/bin/sh", "-c", "/bin/sleep 600 & echo $! > \"$1\"; wait", "sh", pidFile.path], runner: runner)
        }
        #expect(error == .timedOut(program: "/bin/sh", seconds: 2))
        #expect(error?.description == "/bin/sh did not finish within 2s and was stopped")
        #expect(took < stoppedWithin)
        let pid = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntilGone(pid)
    }

    @Test func commandThatIgnoresSIGTERMIsKilledAfterTheGrace() async throws {
        let trapped = try TemporaryFolders.make("trap").appendingPathComponent("set").path
        let runner = PrivateKeyCommand(timeLimit: 1, killGrace: 0.3)
        let (error, took) = try await timedFromStart(until: { FileManager.default.fileExists(atPath: trapped) }) {
            await loadError(["/bin/sh", "-c", "trap '' TERM; : > \"$1\"; /bin/sleep 300", "sh", trapped], runner: runner)
        }
        #expect(error == .timedOut(program: "/bin/sh", seconds: 1))
        #expect(took < stoppedWithin)
        #expect(PrivateKeyCommand.defaultTimeLimit == 60)
        #expect(GitHubAppKeyError.timedOut(program: "/usr/local/bin/aws", seconds: 60).description == "/usr/local/bin/aws did not finish within 60s and was stopped")
    }

    @Test func processesLeftRunningAfterASuccessfulLoadAreStopped() async throws {
        let key = try generateRSAKey()
        let pem = try writeTempFile(contents: key.pem, suffix: ".pem")
        let pidFile = try writeTempFile(contents: "", suffix: ".pid")
        let command = ["/bin/sh", "-c", "/bin/cat \"$1\"; /bin/sleep 300 > /dev/null 2>&1 & echo $! > \"$2\"", "sh", pem.path, pidFile.path]
        _ = try await GitHubAppKeyLoader.loadCommand(command)
        let pid = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await waitUntilGone(pid)
    }

    @Test func cancellingStopsTheCommand() async throws {
        let marker = try TemporaryFolders.make("cancel").appendingPathComponent("started").path
        let task = Task {
            try await runCommand(["/bin/sh", "-c", ": > \"$1\"; exec /bin/sleep 600", "sh", marker], runner: PrivateKeyCommand(killGrace: 1))
        }
        try await waitUntil("the command to start", every: .milliseconds(10)) { FileManager.default.fileExists(atPath: marker) }
        let begun = ContinuousClock.now
        task.cancel()
        let result = await task.result
        #expect(ContinuousClock.now - begun < stoppedWithin)
        #expect(throws: GitHubAppKeyError.cancelled(program: "/bin/sh")) { try result.get() }
    }

    @Test func standardInputIsDevNull() async throws {
        #expect(try await runCommand(["/bin/sh", "-c", "[ /dev/fd/0 -ef /dev/null ] && printf null"]) == "null")
    }

    @Test func workingDirectoryIsHome() async throws {
        // resolvingSymlinksInPath drops a leading /private, which pwd -P keeps.
        let resolved = try #require(realpath(PrivateKeyCommand.homeDirectory(), nil))
        defer { free(resolved) }
        #expect(try await runCommand(["/bin/pwd", "-P"]) == String(cString: resolved) + "\n")
    }

    // /bin/test checks its own descriptors; a shell probe can find a copy of fd 2 that the shell itself saved.
    @Test func onlyStandardDescriptorsArePassed() async throws {
        let opened = open("/dev/null", O_RDONLY)
        try #require(opened > 2)
        defer { close(opened) }
        let fd = fcntl(opened, F_DUPFD, 200)
        try #require(fd >= 200)
        defer { close(fd) }
        #expect(try await runCommand(["/bin/test", "-e", "/dev/fd/2"]) == "")
        await #expect(throws: GitHubAppKeyError.exited(program: "/bin/test", status: 1, stderrBytes: 0)) {
            try await runCommand(["/bin/test", "-e", "/dev/fd/\(fd)"])
        }
    }

    @Test func argumentsArriveExactlyAsWritten() async throws {
        let output = try await runCommand(["/bin/sh", "-c", "printf '%s|%s|%s' \"$1\" \"$2\" \"$3\"", "sh", "op://Infra/GitHub App/private key", "$HOME", "~/x"])
        #expect(output == "op://Infra/GitHub App/private key|$HOME|~/x")
    }

    @Test func entriesWithTheSameCommandRunItOnce() async throws {
        let key = try generateRSAKey()
        let pem = try writeTempFile(contents: key.pem, suffix: ".pem")
        let counter = try writeTempFile(contents: "", suffix: ".count")
        let command = ["/bin/sh", "-c", "echo run >> \"$1\"; /bin/cat \"$2\"", "sh", counter.path, pem.path]
        let config = try ConfigYAML.load(ConfigYAML.githubPair(key: "privateKeyCommand: \(ConfigYAML.list(command))"))
        let keys = try await loadAppKeys(config)
        #expect(try String(contentsOf: counter, encoding: .utf8) == "run\n")
        let first = try #require(keys.holder(for: config.github[0].privateKeySource))
        let second = try #require(keys.holder(for: config.github[1].privateKeySource))
        #expect(first === second)
    }

    @Test func sharedCommandFailureNamesEveryEntry() async throws {
        let key = "privateKeyCommand: \(ConfigYAML.list(["/bin/sh", "-c", "echo nope >&2; exit 44"]))"
        let config = try ConfigYAML.load("""
            runnerTypes:
              - { name: box, vm: \(ConfigYAML.golden) }
            github:
              - { name: one, appId: 1, \(key), organizations: [a] }
              - { name: two, appId: 1, \(key), organizations: [b] }
              - { name: three, appId: 1, \(key), organizations: [c] }
            """)
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await loadAppKeys(config)
        }
        #expect(failure?.description == "github one: privateKeyCommand: /bin/sh exited with status 44 (it wrote 5 bytes to standard error, not shown) (also used by github two, github three)")
    }
}
