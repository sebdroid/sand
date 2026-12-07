import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct PrivateKeyPermissionTests {
    private func makeKey(mode: Int) throws -> URL {
        let url = try writeTempFile(contents: "key", suffix: ".pem")
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    private func issues(privateKeyPath: String) -> [ConfigValidationIssue] {
        let vm = Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            runnerCache: .copy, runnerCacheFolder: "/tmp/sand-cache",
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        )
        let github = GitHubProvisionerConfig(
            appId: 1,
            organization: "acme",
            repository: nil,
            privateKeyPath: privateKeyPath,
            runnerName: "runner-1",
            extraLabels: nil
        )
        let runner = Config.RunnerConfig(
            name: "runner-1",
            vm: vm,
            provisioner: Config.Provisioner(type: .github, script: nil, github: github),
            preRun: nil,
            postRun: nil,
            stopAfter: nil,
            healthCheck: nil
        )
        return ConfigValidator().validate(Config(runners: [runner])).withoutRunnersSectionWarning
    }

    @Test func worldReadableKeyWarns() throws {
        let key = try makeKey(mode: 0o644)
        let result = issues(privateKeyPath: key.path)
        #expect(result.count == 1)
        #expect(result.first?.severity == .warning)
        #expect(result.first?.message.contains("mode 644") == true)
        #expect(result.first?.message.contains("chmod 600 \(key.path)") == true)
    }

    @Test func groupReadableKeyWarns() throws {
        let key = try makeKey(mode: 0o640)
        #expect(issues(privateKeyPath: key.path).count == 1)
    }

    @Test func ownerOnlyKeysDoNotWarn() throws {
        #expect(issues(privateKeyPath: try makeKey(mode: 0o600).path).isEmpty)
        #expect(issues(privateKeyPath: try makeKey(mode: 0o400).path).isEmpty)
    }

    @Test func symlinkIsFollowedToTheKey() throws {
        let key = try makeKey(mode: 0o600)
        let link = key.deletingLastPathComponent().appendingPathComponent("link.pem")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: key)
        #expect(issues(privateKeyPath: link.path).isEmpty)

        let loose = try makeKey(mode: 0o644)
        let looseLink = loose.deletingLastPathComponent().appendingPathComponent("link.pem")
        try FileManager.default.createSymbolicLink(at: looseLink, withDestinationURL: loose)
        #expect(issues(privateKeyPath: looseLink.path).count == 1)
    }

    @Test func keyThatIsADirectoryIsOnlyAnError() throws {
        let directory = try makeKey(mode: 0o600).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(issues(privateKeyPath: directory.path) == [
            ConfigValidationIssue(severity: .error, message: "runner runner-1: Private key at \(directory.path) is a directory.")
        ])
    }

    @Test func keyThatCannotBeReadIsAnError() throws {
        let key = try makeKey(mode: 0o200)
        #expect(issues(privateKeyPath: key.path) == [
            ConfigValidationIssue(severity: .error, message: "runner runner-1: Private key at \(key.path) cannot be read.")
        ])
    }

    @Test func missingKeyOnlyReportsTheMissingFileError() {
        let result = issues(privateKeyPath: "/nonexistent/sand-key.pem")
        #expect(result.count == 1)
        #expect(result.first?.severity == .error)
    }
}
