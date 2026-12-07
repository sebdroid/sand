import Foundation
import Testing
@testable import sand

private final class TestBundleLocator {}

@Suite(.removesTemporaryFolders)
struct SSHAskpassHelperModeTests {
    private func sandExecutable() throws -> String {
        let productsDirectory = Bundle(for: TestBundleLocator.self).bundleURL.deletingLastPathComponent()
        let path = productsDirectory.appendingPathComponent("sand").path
        try #require(FileManager.default.isExecutableFile(atPath: path), "sand executable not found at \(path)")
        return path
    }

    private func runSand(arguments: [String]) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        do {
            let result = try #require(try await SystemProcessRunner().run(
                executable: try sandExecutable(),
                arguments: arguments,
                environment: [SSHAskpass.passwordVariable: "p w'\"$x"],
                wait: true
            ))
            return (result.exitCode, result.stdout, result.stderr)
        } catch let ProcessRunnerError.failed(exitCode, stdout, stderr, _) {
            return (exitCode, stdout, stderr)
        }
    }

    @Test func binaryPrintsPasswordForPasswordPrompt() async throws {
        let result = try await runSand(arguments: ["admin@10.0.0.1's password: "])
        #expect(result.exitCode == 0)
        #expect(result.stdout == "p w'\"$x\n")
        #expect(result.stderr.isEmpty)
    }

    @Test(arguments: [
        ["Are you sure you want to continue connecting (yes/no/[fingerprint])? "],
        ["validate", "--config", "config.yml"]
    ])
    func binaryDeclinesOtherInvocations(arguments: [String]) async throws {
        let result = try await runSand(arguments: arguments)
        #expect(result.exitCode == 1)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.isEmpty)
    }
}
