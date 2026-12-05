import Testing
@testable import sand

final class MockProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let wait: Bool
    }

    var calls: [Call] = []
    var results: [ProcessResult?] = []
    var startCalls: [Call] = []
    var startResults: [Result<ProcessResult, Error>] = []

    func run(executable: String, arguments: [String], wait: Bool) async throws -> ProcessResult? {
        calls.append(Call(executable: executable, arguments: arguments, wait: wait))
        if results.isEmpty {
            return ProcessResult(stdout: "", stderr: "", exitCode: 0)
        }
        return results.removeFirst()
    }

    func start(executable: String, arguments: [String]) throws -> ProcessHandle {
        startCalls.append(Call(executable: executable, arguments: arguments, wait: false))
        let result = startResults.isEmpty ? .success(ProcessResult(stdout: "", stderr: "", exitCode: 0)) : startResults.removeFirst()
        return ProcessHandle(
            waitAsync: {
                try result.get()
            },
            terminate: {}
        )
    }
}

func makeTart(_ runner: ProcessRunning) -> Tart {
    Tart(processRunner: runner, logger: Logger(label: "tart.test", minimumLevel: .info))
}

@Suite(.removesTemporaryFolders)
struct TartTests {
    @Test func cloneArgs() async throws {
        let runner = MockProcessRunner()
        let tart = makeTart(runner)
        try await tart.clone(source: "source", name: "ephemeral")
        #expect(runner.calls.first == .init(executable: "tart", arguments: ["clone", "source", "ephemeral"], wait: true))
    }

    @Test func runArgs() async throws {
        let runner = MockProcessRunner()
        let tart = makeTart(runner)
        try tart.run(name: "ephemeral")
        #expect(runner.startCalls.first == .init(executable: "tart", arguments: ["run", "ephemeral", "--no-graphics"], wait: false))
    }

    @Test func runArgsWithOptions() async throws {
        let runner = MockProcessRunner()
        let tart = makeTart(runner)
        let options = Tart.RunOptions(
            directoryMounts: [
                Tart.DirectoryMount(hostPath: "/tmp/dir", name: "dir", readOnly: true)
            ],
            noAudio: true,
            noGraphics: false,
            noClipboard: true,
            nested: true,
            rootDiskOpts: "caching=cached,sync=none"
        )
        try tart.run(name: "ephemeral", options: options)
        #expect(runner.startCalls.first == .init(
            executable: "tart",
            arguments: ["run", "ephemeral", "--no-audio", "--no-clipboard", "--nested", "--root-disk-opts=caching=cached,sync=none", "--dir", "dir:/tmp/dir:ro"],
            wait: false
        ))
    }

    @Test func setArgs() async throws {
        let runner = MockProcessRunner()
        let tart = makeTart(runner)
        let display = Tart.Display(width: 1920, height: 1080, unit: "px")
        try await tart.set(name: "ephemeral", cpuCores: 4, memoryMb: 4096, display: display, displayRefit: true, diskSizeGb: 80)
        #expect(runner.calls.first == .init(
            executable: "tart",
            arguments: ["set", "ephemeral", "--cpu", "4", "--memory", "4096", "--display", "1920x1080px", "--display-refit", "--disk-size", "80"],
            wait: true
        ))
    }

    @Test func ipArgs() async throws {
        let runner = MockProcessRunner()
        runner.results = [ProcessResult(stdout: "10.0.0.1\n", stderr: "", exitCode: 0)]
        let tart = makeTart(runner)
        let ip = try await tart.ip(name: "ephemeral", wait: 60)
        #expect(ip == "10.0.0.1")
        #expect(runner.calls.first == .init(executable: "tart", arguments: ["ip", "ephemeral", "--wait", "60"], wait: true))
    }

    @Test func ipAsksTheGuestAgentWhenTold() async throws {
        let runner = MockProcessRunner()
        runner.results = [ProcessResult(stdout: "10.190.68.122\n", stderr: "", exitCode: 0)]
        let tart = makeTart(runner)
        let ip = try await tart.ip(name: "ephemeral", wait: 60, viaGuestAgent: true)
        #expect(ip == "10.190.68.122")
        #expect(runner.calls.first == .init(executable: "tart", arguments: ["ip", "ephemeral", "--resolver", "agent", "--wait", "60"], wait: true))
    }

    @Test func prepareSkipsPullWhenPresent() async throws {
        let runner = MockProcessRunner()
        runner.results = [ProcessResult(stdout: "ghcr.io/cirruslabs/macos-tahoe-xcode:latest\n", stderr: "", exitCode: 0)]
        let tart = makeTart(runner)
        try await tart.prepare(source: "ghcr.io/cirruslabs/macos-tahoe-xcode:latest")
        #expect(runner.calls == [
            .init(executable: "tart", arguments: ["list", "--source", "oci", "--quiet"], wait: true)
        ])
    }

    @Test func preparePullsWhenMissing() async throws {
        let runner = MockProcessRunner()
        runner.results = [
            ProcessResult(stdout: "", stderr: "", exitCode: 0),
            ProcessResult(stdout: "", stderr: "", exitCode: 0)
        ]
        let tart = makeTart(runner)
        try await tart.prepare(source: "ghcr.io/cirruslabs/macos-tahoe-xcode:latest")
        #expect(runner.calls == [
            .init(executable: "tart", arguments: ["list", "--source", "oci", "--quiet"], wait: true),
            .init(executable: "tart", arguments: ["pull", "ghcr.io/cirruslabs/macos-tahoe-xcode:latest"], wait: true)
        ])
    }

    @Test func isRunningUsesJsonList() async throws {
        let runner = MockProcessRunner()
        runner.results = [
            ProcessResult(stdout: "[{\"Name\":\"vm-1\",\"Running\":true}]", stderr: "", exitCode: 0)
        ]
        let tart = makeTart(runner)
        let running = try await tart.isRunning(name: "vm-1")
        #expect(running)
        #expect(runner.calls == [
            .init(executable: "tart", arguments: ["list", "--format", "json"], wait: true)
        ])
    }

    @Test func statusMissingWhenVmNotFound() async throws {
        let runner = MockProcessRunner()
        runner.results = [
            ProcessResult(stdout: "[]", stderr: "", exitCode: 0)
        ]
        let tart = makeTart(runner)
        let status = try await tart.status(name: "missing")
        #expect(status == .missing)
    }

    @Test func statusRunningWhenVmIsRunning() async throws {
        let runner = MockProcessRunner()
        runner.results = [
            ProcessResult(stdout: "[{\"Name\":\"vm-1\",\"Running\":true}]", stderr: "", exitCode: 0)
        ]
        let tart = makeTart(runner)
        let status = try await tart.status(name: "vm-1")
        #expect(status == .running)
    }

    @Test func statusStoppedWhenVmIsStopped() async throws {
        let runner = MockProcessRunner()
        runner.results = [
            ProcessResult(stdout: "[{\"Name\":\"vm-1\",\"Running\":false}]", stderr: "", exitCode: 0)
        ]
        let tart = makeTart(runner)
        let status = try await tart.status(name: "vm-1")
        #expect(status == .stopped)
    }

    @Test func directoryMountArguments() {
        #expect(Tart.DirectoryMount(hostPath: "/tmp/dir", name: "dir", readOnly: true).runArgument == "dir:/tmp/dir:ro")
        #expect(Tart.DirectoryMount(hostPath: "/tmp/dir", name: "dir", readOnly: false).runArgument == "dir:/tmp/dir")
        #expect(Tart.DirectoryMount(hostPath: "/c/t", name: nil, readOnly: true, tag: "sand-actions-runner").runArgument == "/c/t:ro,tag=sand-actions-runner")
    }
}
