import Foundation
import Testing
@testable import sand

/// Answers the latest runner release with fixed digests for both platforms.
final class FixedRunnerRelease: URLProtocol {
    static let version = "2.330.0"
    static let digests = ["osx-arm64": String(repeating: "a", count: 64), "linux-arm64": String(repeating: "b", count: 64)]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let assets = Self.digests.map { #"{"name":"\#(RunnerAsset(platform: $0.key, version: Self.version).name)","digest":"sha256:\#($0.value)"}"# }
        let body = Data(#"{"tag_name":"v\#(Self.version)","assets":[\#(assets.joined(separator: ","))]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func resolver(lastReleaseFile: URL? = nil) -> GitHubRunnerVersionResolver {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixedRunnerRelease.self]
        return GitHubRunnerVersionResolver(session: URLSession(configuration: configuration), lastReleaseFile: lastReleaseFile)
    }
}

// runnerCache false: each guest downloads the runner from github.com and checks it against the digest the Mac resolved.
@Suite(.removesTemporaryFolders, .timeLimit(.minutes(1)))
struct RunnerDownloadTests {
    private static let vm = OnDemandFixture.vm
    private static let macOSAsset = RunnerAsset(platform: "osx-arm64", version: "2.330.0")
    private static let linuxAsset = RunnerAsset(platform: "linux-arm64", version: "2.330.0")
    private static let digest = String(repeating: "c", count: 64)

    private struct ScriptRun {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    // Stand-ins for curl, shasum, sha256sum and tar, first on PATH. Each writes its arguments to calls.
    private func standIns(curl: String, shasum: String, sha256sum: String = "exit 127", tar: String) throws -> URL {
        let tools = try TemporaryFolders.make("tools")
        let calls = tools.appendingPathComponent("calls").path
        for (name, body) in ["curl": curl, "shasum": shasum, "sha256sum": sha256sum, "tar": tar] {
            let url = tools.appendingPathComponent(name)
            try Data("#!/bin/sh\necho \"\(name) $*\" >> \"\(calls)\"\n\(body)\n".utf8).write(to: url)
            chmod(url.path, 0o755)
        }
        return tools
    }

    private static let curlWrites = "while [ $# -gt 0 ]; do [ \"$1\" = -o ] && { echo archive > \"$2\"; shift; }; shift; done"
    private static let tarUnpacks = "touch \"$4/run.sh\""

    private func calls(_ tools: URL) -> [String] {
        ((try? String(contentsOf: tools.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func run(_ asset: RunnerAsset, tools: URL, home: URL) throws -> ScriptRun {
        let path = tools.path + ":/usr/bin:/bin"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", RunnerDownload.command(asset: asset, digest: Self.digest, path: path)]
        process.environment = ["HOME": home.path, "PATH": path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return ScriptRun(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func home() throws -> URL {
        let home = try TemporaryFolders.make("home")
        try #require(home.standardizedFileURL != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        return home
    }

    @Test func theMacOSCommandDownloadsTheReleaseChecksItsDigestAndUnpacksIt() throws {
        let home = try home()
        let tools = try standIns(curl: Self.curlWrites, shasum: "echo \"\(Self.digest)  $3\"", tar: Self.tarUnpacks)

        let run = try run(Self.macOSAsset, tools: tools, home: home)

        let file = home.appendingPathComponent(".sand/runner.tar.gz").path
        let runner = home.appendingPathComponent("actions-runner").path
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout == "Runner downloaded\n")
        #expect(calls(tools) == [
            "curl -fsSL --retry 3 --connect-timeout 30 --speed-limit 10240 --speed-time 60 -o \(file) https://github.com/actions/runner/releases/download/v2.330.0/actions-runner-osx-arm64-2.330.0.tar.gz",
            "shasum -a 256 \(file)",
            "tar -xzf \(file) -C \(runner)",
        ])
        #expect(FileManager.default.fileExists(atPath: runner + "/run.sh"))
        #expect(!FileManager.default.fileExists(atPath: file))
    }

    @Test func theLinuxCommandFallsBackToSha256sum() throws {
        let home = try home()
        let tools = try standIns(curl: Self.curlWrites, shasum: "exit 127", sha256sum: "echo \"\(Self.digest)  $1\"", tar: Self.tarUnpacks)

        let run = try run(Self.linuxAsset, tools: tools, home: home)

        let file = home.appendingPathComponent(".sand/runner.tar.gz").path
        #expect(run.status == 0, "\(run.stderr)")
        #expect(calls(tools).first == "curl -fsSL --retry 3 --connect-timeout 30 --speed-limit 10240 --speed-time 60 -o \(file) https://github.com/actions/runner/releases/download/v2.330.0/actions-runner-linux-arm64-2.330.0.tar.gz")
        #expect(calls(tools).contains("sha256sum \(file)"))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("actions-runner/run.sh").path))
    }

    @Test func aFailedDownloadExits20WithItsLine() throws {
        let tools = try standIns(curl: "echo \"curl: (6) Could not resolve host: github.com\" >&2; exit 6", shasum: "exit 1", tar: "exit 1")

        let run = try run(Self.macOSAsset, tools: tools, home: try home())

        #expect(run.status == 20)
        #expect(calls(tools).count == 1)
        let failure = RunnerDownload.failure(vm: Self.vm, version: "2.330.0", digest: Self.digest, exitCode: run.status, stderr: run.stderr)
        #expect(failure.line == "runnerCache false: VM \(Self.vm) could not download runner 2.330.0 from github.com: curl: (6) Could not resolve host: github.com")
    }

    // A transfer that stalls behind a live SSH link ends with curl's own limit rather than holding the boot.
    @Test func aStalledDownloadEndsAtCurlsLimitAndExits20() throws {
        let tools = try standIns(curl: "echo \"curl: (28) Operation too slow. Less than 10240 bytes/sec transferred the last 60 seconds\" >&2; exit 28", shasum: "exit 1", tar: "exit 1")

        let run = try run(Self.macOSAsset, tools: tools, home: try home())

        #expect(run.status == 20)
        let curl = try #require(calls(tools).first)
        #expect(curl.contains(" --connect-timeout 30 "))
        #expect(curl.contains(" --speed-limit 10240 --speed-time 60 "))
        let failure = RunnerDownload.failure(vm: Self.vm, version: "2.330.0", digest: Self.digest, exitCode: run.status, stderr: run.stderr)
        #expect(failure.line == "runnerCache false: VM \(Self.vm) could not download runner 2.330.0 from github.com: curl: (28) Operation too slow. Less than 10240 bytes/sec transferred the last 60 seconds")
    }

    @Test func aDigestThatDiffersExits21AndDeletesTheFile() throws {
        let home = try home()
        let other = String(repeating: "d", count: 64)
        let tools = try standIns(curl: Self.curlWrites, shasum: "echo \"\(other)  $3\"", tar: Self.tarUnpacks)

        let run = try run(Self.macOSAsset, tools: tools, home: home)

        #expect(run.status == 21)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".sand/runner.tar.gz").path))
        #expect(!calls(tools).contains { $0.hasPrefix("tar ") })
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("actions-runner").path))
        let failure = RunnerDownload.failure(vm: Self.vm, version: "2.330.0", digest: Self.digest, exitCode: run.status, stderr: run.stderr)
        #expect(failure.line == "runnerCache false: VM \(Self.vm) downloaded runner 2.330.0, but its SHA-256 is \(other), not the published \(Self.digest); the file was deleted")
    }

    @Test func anArchiveThatDoesNotUnpackExits22WithItsLine() throws {
        let tools = try standIns(curl: Self.curlWrites, shasum: "echo \"\(Self.digest)  $3\"", tar: "echo \"tar: Error opening archive: Unrecognized archive format\" >&2; exit 1")

        let run = try run(Self.macOSAsset, tools: tools, home: try home())

        #expect(run.status == 22)
        let failure = RunnerDownload.failure(vm: Self.vm, version: "2.330.0", digest: Self.digest, exitCode: run.status, stderr: run.stderr)
        #expect(failure.line == "runnerCache false: VM \(Self.vm) could not unpack runner 2.330.0: tar: Error opening archive: Unrecognized archive format")
    }

    private func fixture(cache: URL, lines: LogLines) async throws -> OnDemandFixture {
        try await OnDemandFixture(cache: cache, runnerCache: .off, runnerVersionResolver: FixedRunnerRelease.resolver(), logSink: lines.sink)
    }

    @Test func aVMDownloadsTheRunnerItselfAndTheMacKeepsNone() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let cache = TemporaryFolders.path("cache").appendingPathComponent("actions-runner")
        let f = try await fixture(cache: cache, lines: lines)

        let task = await f.start()
        try await f.waitFor("run.sh") { [log = f.log] in log.count("run.sh started") == 1 }
        f.listener.end(exitCode: 0)
        await task.value

        let command = RunnerDownload.command(asset: Self.macOSAsset, digest: FixedRunnerRelease.digests["osx-arm64"]!)
        #expect(f.host.remoteCommands.contains("/bin/bash -lc '\(command.replacingOccurrences(of: "'", with: "'\"'\"'"))'"))
        #expect(!f.host.remoteCommands.contains { $0.contains("actions-runner.tar.gz") })
        #expect(!f.host.remoteCommands.contains { $0.contains("Runner extracted") })
        #expect(!FileManager.default.fileExists(atPath: cache.path))
        #expect(lines.count("VM \(Self.vm) downloaded runner 2.330.0 from github.com in ") == 1)
    }

    @Test func aFailedDownloadFailsTheBootAtTheInstallRunnerStage() async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(cache: TemporaryFolders.path("cache"), lines: lines)
        f.host.onExec("curl -fsSL") { _ in
            throw ProcessRunnerError.failed(exitCode: 20, stdout: "", stderr: "curl: (6) Could not resolve host: github.com\n", command: ["ssh"])
        }

        await f.start().value

        let line = "runnerCache false: VM \(Self.vm) could not download runner 2.330.0 from github.com: curl: (6) Could not resolve host: github.com"
        #expect(f.reports.all.contains(.typeFailed("install runner: \(line)", counts: .uncounted)))
        #expect(lines.count("\(Self.vm) failed during install runner: \(line)") == 1)
        #expect(f.log.count("run.sh started") == 0)
    }

    // github.com out of the guest's reach is an outage, as a failed pull is, while a file that does not match its
    // digest or does not unpack is the VM's own failure and counts toward a park.
    @Test(arguments: [
        (Int32(21), "digest \(String(repeating: "d", count: 64)), expected \(String(repeating: "a", count: 64))"),
        (Int32(22), "tar: Error opening archive: Unrecognized archive format"),
    ])
    func aDownloadThatDoesNotMatchOrUnpackCountsAtTheInstallRunnerStage(code: Int32, stderr: String) async throws {
        let lines = try LogLines()
        defer { lines.remove() }
        let f = try await fixture(cache: TemporaryFolders.path("cache"), lines: lines)
        f.host.onExec("curl -fsSL") { _ in
            throw ProcessRunnerError.failed(exitCode: code, stdout: "", stderr: stderr + "\n", command: ["ssh"])
        }

        await f.start().value

        let line = RunnerDownload.failure(vm: Self.vm, version: "2.330.0", digest: FixedRunnerRelease.digests["osx-arm64"]!, exitCode: code, stderr: stderr).line
        #expect(f.reports.all.contains(.typeFailed("install runner: \(line)", counts: .vm)))
        #expect(f.log.count("run.sh started") == 0)
    }

    // The VMs need a version and digest from the Mac, so the last release resolved outlives a restart or a reload's
    // exec while the API cannot be reached.
    @Test func theLastResolvedReleaseOutlivesARestartWhileTheAPIIsDown() async throws {
        let file = try TemporaryFolders.make("state").appendingPathComponent("runner-release.json")
        let resolved = try await FixedRunnerRelease.resolver(lastReleaseFile: file).latestRelease()
        let offline = URLSessionConfiguration.ephemeral
        offline.protocolClasses = [OfflineRunnerReleases.self]

        let afterRestart = try await GitHubRunnerVersionResolver(session: URLSession(configuration: offline), lastReleaseFile: file).latestRelease()

        #expect(afterRestart == resolved)
        #expect(afterRestart.digests[Self.macOSAsset.name] == FixedRunnerRelease.digests["osx-arm64"])
        await #expect(throws: GitHubRunnerVersionResolverError.self) {
            _ = try await GitHubRunnerVersionResolver(session: URLSession(configuration: offline)).latestRelease()
        }
        try Data("{\"version\":\"2.330.0-beta\",\"digests\":{}}".utf8).write(to: file)
        await #expect(throws: GitHubRunnerVersionResolverError.self) {
            _ = try await GitHubRunnerVersionResolver(session: URLSession(configuration: offline), lastReleaseFile: file).latestRelease()
        }
    }

    private func key() throws -> String {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url.path
    }

    private func warnings(type: String, server: String = "") throws -> [String] {
        let yaml = """
        runnerTypes:
          - { name: plain, vm: { source: { type: local, name: golden }, guest: macos, \(type) } }
        github:
          - { appId: 42, privateKeyPath: \(try key()), organizations: [ios], offers: [plain]\(server) }
        """
        let config = try Config.load(path: writeTempFile(contents: yaml, suffix: ".yml").path)
        return ConfigValidator().validate(config).filter { $0.severity == .warning }.map(\.message)
    }

    // Softnet leaves public addresses open, so only softnetBlock rules can keep github.com out; softnetAllow rules open
    // private addresses and say nothing about it.
    @Test func softnetBlockRulesGetAWarningNamingBothHosts() throws {
        #expect(try warnings(type: "runnerCache: false, run: { softnet: true, softnetBlock: [0.0.0.0/0] }") == [
            "runner type plain: runnerCache false needs github.com and release-assets.githubusercontent.com reachable; check that the vm.run.softnetBlock rules leave them open"
        ])
        #expect(try warnings(type: "runnerCache: false, run: { softnet: true, softnetAllow: [10.20.0.0/16] }") == [])
        #expect(try warnings(type: "runnerCache: copy, run: { softnet: true, softnetBlock: [0.0.0.0/0] }") == [])
    }

    @Test func aTypeOnlyScriptEntriesUseGetsNoDownloadWarning() throws {
        let yaml = """
        runnerTypes:
          - { name: agent, vm: { source: { type: local, name: golden }, guest: linux, runnerCache: false, run: { softnet: true, softnetBlock: [0.0.0.0/0] } } }
        script:
          - { name: buildkite, runnerType: agent, run: "true" }
        """
        let config = try Config.load(path: writeTempFile(contents: yaml, suffix: ".yml").path)
        #expect(ConfigValidator.runnerDownloadIssues(config, types: config.resolvedRunnerTypes) == [])
    }

    @Test func aServerOtherThanGitHubComGetsAWarning() throws {
        #expect(try warnings(type: "runnerCache: false", server: ", serverUrl: https://octo.ghe.com") == [
            "runner type plain: runnerCache false downloads the runner from github.com, not from octo.ghe.com; guests that cannot reach github.com never get a runner"
        ])
        #expect(try warnings(type: "runnerCache: false") == [])
        #expect(try warnings(type: "runnerCache: linked", server: ", serverUrl: https://octo.ghe.com") == [])
    }
}
