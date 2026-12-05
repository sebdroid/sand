import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubAppKeyTests {
    @Test func fileKeySignsATokenThatVerifies() async throws {
        let key = try generateRSAKey()
        let path = try writeTempFile(contents: key.pem, suffix: ".pem").path
        let keys = try await loadAppKeys([githubRunner(name: "mac-1", privateKeyPath: path)])
        let github = try #require(githubRunner(name: "mac-1", privateKeyPath: path).provisioner.github)
        let holder = try #require(keys.holder(for: github))
        let token = try GitHubAuth(app: .appId(1), key: holder).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func runnersWithTheSameFileShareOneKey() async throws {
        let path = try writeTempFile(contents: try generateRSAKey().pem, suffix: ".pem").path
        let runners = [githubRunner(name: "mac-1", privateKeyPath: path), githubRunner(name: "mac-2", privateKeyPath: path)]
        #expect(GitHubAppKeys.uses(in: Config(runners: runners)) == [.init(source: .file(path), owners: [.runner("mac-1"), .runner("mac-2")])])
        let keys = try await loadAppKeys(runners)
        let first = try #require(runners[0].provisioner.github.flatMap { keys.holder(for: $0) })
        let second = try #require(runners[1].provisioner.github.flatMap { keys.holder(for: $0) })
        #expect(first === second)
    }

    @Test func missingFileFailsWithOneLine() async {
        let runners = [githubRunner(name: "mac-1", privateKeyPath: "/nonexistent/sand-key.pem")]
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await loadAppKeys(runners)
        }
        #expect(failure?.description == "runner mac-1: provisioner.config.privateKeyPath: could not read /nonexistent/sand-key.pem: No such file or directory")
    }

    @Test func fileThatIsNotAKeyFailsWithoutShowingItsContents() async throws {
        let path = try writeTempFile(contents: "sentinel-4b1d not a key\n", suffix: ".pem").path
        let runners = [githubRunner(name: "mac-1", privateKeyPath: path), githubRunner(name: "mac-2", privateKeyPath: path)]
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await loadAppKeys(runners)
        }
        #expect(failure?.description == "runner mac-1: provisioner.config.privateKeyPath: \(path) is not an RSA private key: no PEM BEGIN line found (also used by mac-2)")
    }

    @Test func encryptedKeyGivesTheParserReason() async throws {
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nAAAA\n-----END RSA PRIVATE KEY-----\n"
        let path = try writeTempFile(contents: pem, suffix: ".pem").path
        #expect(throws: GitHubAppKeyError.notAKey(subject: path, reason: "PEM headers are not supported; the key may be encrypted")) {
            _ = try GitHubAppKeyLoader.loadFile(path)
        }
    }

    @Test func zeroizeOverwritesEveryByte() {
        var data = Data("secret".utf8)
        data.zeroize()
        #expect(data == Data(repeating: 0, count: 6))
        var bytes: [UInt8] = Array("secret".utf8)
        bytes.zeroize()
        #expect(bytes == [UInt8](repeating: 0, count: 6))
    }
}
