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
    var app: GitHubApp { get }
    func token(now: Date) throws -> String
}

struct GitHubAuth: GitHubAuthenticating, Sendable {
    let app: GitHubApp
    let privateKey: Data

    init(app: GitHubApp, privateKeyPath: String) throws {
        self.app = app
        self.privateKey = try Data(contentsOf: URL(fileURLWithPath: privateKeyPath))
    }

    func token(now: Date = Date()) throws -> String {
        let claims = GitHubClaims(
            iss: app.description,
            iat: Int(now.addingTimeInterval(-10).timeIntervalSince1970),
            exp: Int(now.addingTimeInterval(60).timeIntervalSince1970)
        )
        let header = Self.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = Self.base64URL(try encoder.encode(claims))
        let signingInput = "\(header).\(payload)"

        let key = try RSAPrivateKeyPEM.secKey(from: privateKey)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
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
