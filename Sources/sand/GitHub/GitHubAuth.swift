import Foundation
import Security

enum GitHubAuthError: Error, Equatable {
    case invalidPrivateKey(String)
    case signingFailed(String)
}

private struct GitHubClaims: Encodable {
    let iss: String
    let iat: Int
    let exp: Int
}

protocol GitHubAuthenticating: Sendable {
    func token(now: Date) throws -> String
    var keyGeneration: Int { get }
    func reloadKey(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult?
}

extension GitHubAuthenticating {
    var keyGeneration: Int { 0 }

    func reloadKey(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult? {
        nil
    }
}

struct GitHubAuth: GitHubAuthenticating, Sendable {
    let appId: Int
    let key: GitHubAppKeyHolder

    init(appId: Int, key: GitHubAppKeyHolder) {
        self.appId = appId
        self.key = key
    }

    init(appId: Int, privateKeyPath: String) throws {
        let source = GitHubAppKeySource.file(privateKeyPath)
        self.init(appId: appId, key: GitHubAppKeyHolder(source: source, key: try GitHubAppKeyLoader.loadFile(privateKeyPath)))
    }

    var keyGeneration: Int {
        key.currentGeneration
    }

    func reloadKey(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult? {
        await key.reload(rejectedGeneration: rejectedGeneration)
    }

    func token(now: Date = Date()) throws -> String {
        let claims = GitHubClaims(
            iss: String(appId),
            iat: Int(now.addingTimeInterval(-10).timeIntervalSince1970),
            exp: Int(now.addingTimeInterval(60).timeIntervalSince1970)
        )
        let header = Self.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = Self.base64URL(try encoder.encode(claims))
        let signingInput = "\(header).\(payload)"

        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key.current,
            .rsaSignatureMessagePKCS1v15SHA256,
            Data(signingInput.utf8) as CFData,
            &error
        ) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown error"
            throw GitHubAuthError.signingFailed(reason)
        }
        return "\(signingInput).\(Self.base64URL(signature as Data))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
