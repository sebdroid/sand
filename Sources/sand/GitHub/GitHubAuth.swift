import Foundation
import Security

enum GitHubAuthError: LocalizedError, Equatable {
    case invalidPrivateKey(String)
    case signingFailed(String)

    var errorDescription: String? {
        switch self {
        case let .invalidPrivateKey(reason):
            return "invalid GitHub App private key: \(reason)"
        case let .signingFailed(reason):
            return "signing the GitHub App token failed: \(reason)"
        }
    }
}

private struct GitHubClaims: Encodable {
    let iss: String
    let iat: Int
    let exp: Int
}

protocol GitHubAuthenticating: Sendable {
    var app: GitHubApp { get }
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
    let app: GitHubApp
    let key: GitHubAppKeyHolder

    init(app: GitHubApp, key: GitHubAppKeyHolder) {
        self.app = app
        self.key = key
    }

    init(app: GitHubApp, privateKeyPath: String) throws {
        let source = GitHubAppKeySource.file(privateKeyPath)
        self.init(app: app, key: GitHubAppKeyHolder(source: source, key: try GitHubAppKeyLoader.loadFile(privateKeyPath)))
    }

    var keyGeneration: Int {
        key.currentGeneration
    }

    func reloadKey(rejectedGeneration: Int) async -> GitHubAppKeyReloadResult? {
        await key.reload(rejectedGeneration: rejectedGeneration)
    }

    func token(now: Date = Date()) throws -> String {
        let claims = GitHubClaims(
            iss: app.description,
            iat: Int(now.addingTimeInterval(-60).timeIntervalSince1970),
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
