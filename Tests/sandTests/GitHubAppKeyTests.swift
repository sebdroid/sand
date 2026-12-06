import Foundation
import Testing
@testable import sand

@Suite(.removesTemporaryFolders)
struct GitHubAppKeyTests {
    @Test func fileKeySignsATokenThatVerifies() async throws {
        let key = try generateRSAKey()
        let path = try writeTempFile(contents: key.pem, suffix: ".pem").path
        let config = try ConfigYAML.load(ConfigYAML.githubWarm(key: "privateKeyPath: \(path)"))
        let keys = try await loadAppKeys(config)
        let holder = try #require(keys.holder(for: config.github[0].privateKeySource))
        let token = try GitHubAuth(app: .appId(1), key: holder).token(now: Date())
        #expect(try jwtVerifies(token, with: key.publicKey))
    }

    @Test func entriesWithTheSameFileShareOneKey() async throws {
        let path = try writeTempFile(contents: try generateRSAKey().pem, suffix: ".pem").path
        let config = try ConfigYAML.load(ConfigYAML.githubPair(key: "privateKeyPath: \(path)"))
        #expect(GitHubAppKeys.uses(in: config) == [.init(source: .file(path), owners: [.server("github work"), .server("github other")])])
        let keys = try await loadAppKeys(config)
        let first = try #require(keys.holder(for: config.github[0].privateKeySource))
        let second = try #require(keys.holder(for: config.github[1].privateKeySource))
        #expect(first === second)
    }

    @Test func missingFileFailsWithOneLine() async throws {
        let config = try ConfigYAML.load(ConfigYAML.githubWarm(key: "privateKeyPath: /nonexistent/sand-key.pem"))
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await loadAppKeys(config)
        }
        #expect(failure?.description == "github github.com: privateKeyPath: could not read /nonexistent/sand-key.pem: No such file or directory")
    }

    @Test func fileThatIsNotAKeyFailsWithoutShowingItsContents() async throws {
        let path = try writeTempFile(contents: "sentinel-4b1d not a key\n", suffix: ".pem").path
        let config = try ConfigYAML.load(ConfigYAML.githubPair(key: "privateKeyPath: \(path)"))
        let failure = await #expect(throws: GitHubAppKeys.LoadFailure.self) {
            _ = try await loadAppKeys(config)
        }
        #expect(failure?.description == "github work: privateKeyPath: \(path) is not an RSA private key: no PEM BEGIN line found (also used by github other)")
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
