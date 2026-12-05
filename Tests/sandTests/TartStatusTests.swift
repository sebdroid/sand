import Testing
@testable import sand

private struct FixedListOutput: ProcessRunning {
    let stdout: String

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        ProcessResult(stdout: stdout, stderr: "", exitCode: 0)
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        ProcessHandle(waitAsync: { ProcessResult(stdout: "", stderr: "", exitCode: 0) }, terminate: {})
    }
}

@Suite(.removesTemporaryFolders)
struct TartStatusTests {
    private func status(of name: String, listOutput: String) async throws -> Tart.VMStatus {
        let tart = Tart(processRunner: FixedListOutput(stdout: listOutput), logger: Logger(label: "test", minimumLevel: .critical))
        return try await tart.status(name: name)
    }

    @Test(arguments: ["", "not json", "{\"Name\":\"vm-1\"}", "[{\"Running\":true}]"])
    func unparseableListOutputThrows(output: String) async {
        await #expect(throws: TartError.invalidListOutput) {
            try await status(of: "vm-1", listOutput: output)
        }
    }

    @Test func aListWithoutTheVMIsMissing() async throws {
        #expect(try await status(of: "vm-1", listOutput: "[]") == .missing)
        #expect(try await status(of: "vm-1", listOutput: #"[{"Name":"other","Running":true}]"#) == .missing)
    }

    @Test func aListedVMIsRunningOrStopped() async throws {
        #expect(try await status(of: "vm-1", listOutput: #"[{"Name":"vm-1","Running":true}]"#) == .running)
        #expect(try await status(of: "vm-1", listOutput: #"[{"Name":"vm-1","Running":false}]"#) == .stopped)
    }
}
