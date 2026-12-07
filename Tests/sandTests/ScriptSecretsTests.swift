import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders, .timeLimit(.minutes(5)))
struct ScriptSecretsTests {
    @Test func trailingLineEndsAreDroppedAndAnythingElseIsKept() throws {
        #expect(try ScriptSecretLoader.value(from: Array("token\n".utf8)) == "token")
        #expect(try ScriptSecretLoader.value(from: Array("token\r\n\n".utf8)) == "token")
        #expect(try ScriptSecretLoader.value(from: Array(" spaced token ".utf8)) == " spaced token ")
    }

    @Test func anEmptyValueOrOneWithALineBreakInsideIsRefused() {
        #expect(throws: ScriptSecretError.empty) { try ScriptSecretLoader.value(from: Array("\n".utf8)) }
        #expect(throws: ScriptSecretError.empty) { try ScriptSecretLoader.value(from: []) }
        #expect(throws: ScriptSecretError.lineBreak) { try ScriptSecretLoader.value(from: Array("one\ntwo\n".utf8)) }
        #expect(throws: ScriptSecretError.lineBreak) { try ScriptSecretLoader.value(from: Array("one\rtwo".utf8)) }
        #expect(throws: ScriptSecretError.lineBreak) { try ScriptSecretLoader.value(from: [0x61, 0, 0x62]) }
    }

    @Test func aFileIsReadAsItIs() async throws {
        let file = try writeTempFile(contents: "from-file\n")
        #expect(try await ScriptSecretLoader.load(.init(path: file.path)) == "from-file")
        let missing = file.deletingLastPathComponent().appendingPathComponent("missing").path
        await #expect(throws: ScriptSecretError.unreadableFile(path: missing, reason: "no such file or directory")) {
            try await ScriptSecretLoader.load(.init(path: missing))
        }
    }

    @Test func aCommandRunsWithoutAShell() async throws {
        #expect(try await ScriptSecretLoader.load(.init(command: ["/bin/echo", "$HOME", "*"])) == "$HOME *")
        await #expect(throws: ScriptSecretError.command(.exited(program: "/usr/bin/false", status: 1, stderrBytes: 0))) {
            try await ScriptSecretLoader.load(.init(command: ["/usr/bin/false"]))
        }
    }

    @Test func onlyServedEntriesThatKeepAVMAreLoadedAndAFailureNamesItsSecret() async throws {
        let file = try writeTempFile(contents: "b-value\n")
        let config = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - { name: pool, runnerType: agent, run: x, secrets: { B: { path: \(file.path) }, A: { command: [/bin/echo, a-value] } } }
          - { name: idle, runnerType: agent, run: x, warm: 0, secrets: { T: { command: [/usr/bin/false] } } }
          - { name: other, runnerType: agent, run: x, secrets: { T: { command: [/usr/bin/false] } } }
        """).path)

        let inputs = try await ScriptSecretLoader.loadAll(config: config, only: ["pool", "idle"])
        #expect(Array(inputs.keys) == ["pool"])
        #expect(inputs["pool"]?.secrets == [.init(name: "A", value: "a-value"), .init(name: "B", value: "b-value")])

        await #expect(throws: CommandFailure(problems: ["script other: secrets.T.command: /usr/bin/false exited with status 1 (it wrote nothing to standard error)"])) {
            try await ScriptSecretLoader.loadAll(config: config, only: [])
        }
    }

    // The guest runs the prelude with bash, as this does, so the values reach the command's environment.
    @Test func bashReadsTheSecretsIntoTheEnvironment() async throws {
        let input = ScriptInput(secrets: [.init(name: "A", value: " x y "), .init(name: "B", value: "z\\n")]).commandInput(vm: "pool-1", names: ["A", "B"])
        let handle = try SystemProcessRunner().start(
            executable: "/bin/bash",
            arguments: ["-c", input.prelude + "printf '%s|%s|%s|' \"$SAND_VM_NAME\" \"$(printenv A)\" \"$(printenv B)\"; cat"],
            environment: [:],
            outputLimit: nil,
            lines: nil,
            standardInput: input.standardInput
        )
        #expect(try await handle.waitAsync().stdout == "pool-1| x y |z\\n|")
    }

    @Test func aSecretThatDoesNotArriveFailsTheCommandWithItsName() async throws {
        let input = ScriptInput().commandInput(vm: "pool-1", names: ["A"])
        let handle = try SystemProcessRunner().start(
            executable: "/bin/bash", arguments: ["-c", input.prelude + "echo ran"], environment: [:], outputLimit: nil, lines: nil,
            standardInput: .data(Data())
        )
        let error = await #expect(throws: ProcessRunnerError.self) { try await handle.waitAsync() }
        #expect(String(describing: error).contains("sand: secret A did not arrive on standard input"))
    }

    @Test(arguments: ["first\nsecond", "first\rsecond", "first\0second"])
    func aValueThatIsNotOneLineFailsTheCommandWithItsNameAndIsNotSent(value: String) async throws {
        let input = CommandInput.exporting([.init(name: "A", value: "fine"), .init(name: "B", value: value)])
        #expect(input.standardInput == .data(Data()))
        #expect(!input.prelude.contains("first"))
        let handle = try SystemProcessRunner().start(
            executable: "/bin/bash", arguments: ["-c", input.prelude + "echo ran"], environment: [:], outputLimit: nil, lines: nil,
            standardInput: input.standardInput
        )
        let error = try #require(await #expect(throws: ProcessRunnerError.self) { try await handle.waitAsync() })
        guard case let .failed(exitCode, stdout, stderr, _) = error else {
            Issue.record("unexpected \(error)")
            return
        }
        #expect(exitCode == 1)
        #expect(stdout.isEmpty)
        #expect(stderr.contains("sand: secret B holds a line break or a NUL byte"))
    }

    @Test func doctorReadsEachSecretAndPrintsOnlyItsLength() async throws {
        let file = try writeTempFile(contents: "seven-b\n")
        let config = try Config.load(path: writeTempFile(contents: """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden } } }
        script:
          - { name: pool, runnerType: agent, run: x, secrets: { FILE: { path: \(file.path) }, BROKEN: { command: [/usr/bin/false] } } }
          - { name: skipped, runnerType: agent, run: x, secrets: { T: { command: [/usr/bin/false] } } }
        """).path)
        var lines: [String] = []

        let issues = await Doctor.checkScriptSecrets(config, validationIssues: [.init(severity: .error, message: "script skipped: run must not be empty.")]) { lines.append($0) }

        #expect(lines == [
            "- secret BROKEN of script pool from command (/usr/bin/false)",
            "- secret FILE of script pool from path (\(file.path)): 7 bytes",
        ])
        #expect(issues == [.init(severity: .error, message: "script pool: secrets.BROKEN.command: /usr/bin/false exited with status 1 (it wrote nothing to standard error)")])
        #expect(!lines.joined().contains("seven-b"))
    }

    @Test func thePreludeReadsEachSecretAndEveryValueEndsWithALineEnd() {
        let input = ScriptInput(secrets: [.init(name: "A", value: "1"), .init(name: "B", value: "it's")]).commandInput(vm: "pool-1", names: ["A", "B"])
        #expect(input.prelude.hasPrefix("export SAND_VM_NAME='pool-1'\n"))
        #expect(input.prelude.contains("IFS= read -r A || {"))
        #expect(input.standardInput == .data(Data("1\nit's\n".utf8)))
        #expect(ScriptInput.quoted("it's") == "'it'\\''s'")
    }
}
