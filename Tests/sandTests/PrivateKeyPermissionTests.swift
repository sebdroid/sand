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

    private func issues(privateKeyPath: String) throws -> [ConfigValidationIssue] {
        let yaml = ConfigYAML.githubWarm(
            vm: "{ source: { type: oci, image: ghcr.io/acme/vm:latest }, runnerCache: copy }",
            key: "privateKeyPath: \(ConfigYAML.quoted(privateKeyPath))"
        )
        return ConfigValidator().validate(try ConfigYAML.load(yaml))
    }

    @Test func worldReadableKeyWarns() throws {
        let key = try makeKey(mode: 0o644)
        let result = try issues(privateKeyPath: key.path)
        #expect(result.count == 1)
        #expect(result.first?.severity == .warning)
        #expect(result.first?.message.contains("mode 644") == true)
        #expect(result.first?.message.contains("chmod 600 \(key.path)") == true)
    }

    @Test func groupReadableKeyWarns() throws {
        let key = try makeKey(mode: 0o640)
        #expect(try issues(privateKeyPath: key.path).count == 1)
    }

    @Test func ownerOnlyKeysDoNotWarn() throws {
        #expect(try issues(privateKeyPath: try makeKey(mode: 0o600).path).isEmpty)
        #expect(try issues(privateKeyPath: try makeKey(mode: 0o400).path).isEmpty)
    }

    @Test func symlinkIsFollowedToTheKey() throws {
        let key = try makeKey(mode: 0o600)
        let link = key.deletingLastPathComponent().appendingPathComponent("link.pem")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: key)
        #expect(try issues(privateKeyPath: link.path).isEmpty)

        let loose = try makeKey(mode: 0o644)
        let looseLink = loose.deletingLastPathComponent().appendingPathComponent("link.pem")
        try FileManager.default.createSymbolicLink(at: looseLink, withDestinationURL: loose)
        #expect(try issues(privateKeyPath: looseLink.path).count == 1)
    }

    @Test func keyThatIsADirectoryIsOnlyAnError() throws {
        let directory = try makeKey(mode: 0o600).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(try issues(privateKeyPath: directory.path) == [
            ConfigValidationIssue(severity: .error, message: "github github.com: Private key at \(directory.path) is a directory.")
        ])
    }

    @Test func keyThatCannotBeReadIsAnError() throws {
        let key = try makeKey(mode: 0o200)
        #expect(try issues(privateKeyPath: key.path) == [
            ConfigValidationIssue(severity: .error, message: "github github.com: Private key at \(key.path) cannot be read.")
        ])
    }

    @Test func missingKeyOnlyReportsTheMissingFileError() throws {
        let result = try issues(privateKeyPath: "/nonexistent/sand-key.pem")
        #expect(result.count == 1)
        #expect(result.first?.severity == .error)
    }
}
