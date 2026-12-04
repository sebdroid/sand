import Foundation
import Security
@testable import sand

enum TestHelperError: Error {
    case invalidTokenPartsCount
    case invalidPayload
}

func writeTempFile(contents: String, suffix: String = "") throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("temp\(suffix)")
    try contents.write(to: url, atomically: true, encoding: .utf8)
    return url
}

func decodeJWTClaims(_ token: String) throws -> [String: Any] {
    let parts = token.split(separator: ".")
    guard parts.count == 3 else {
        throw TestHelperError.invalidTokenPartsCount
    }
    let payload = String(parts[1])
    let data = try base64URLDecode(payload)
    let json = try JSONSerialization.jsonObject(with: data)
    guard let dict = json as? [String: Any] else {
        throw TestHelperError.invalidPayload
    }
    return dict
}

func base64URLDecode(_ value: String) throws -> Data {
    var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let padding = base64.count % 4
    if padding != 0 {
        base64 += String(repeating: "=", count: 4 - padding)
    }
    guard let data = Data(base64Encoded: base64) else {
        throw NSError(domain: "base64", code: 1)
    }
    return data
}

struct GeneratedRSAKey {
    let pem: String
    let publicKey: SecKey
}

func generateRSAKey() throws -> GeneratedRSAKey {
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
    guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
          let publicKey = SecKeyCopyPublicKey(privateKey),
          let der = SecKeyCopyExternalRepresentation(privateKey, nil) as Data? else {
        throw NSError(domain: "generateRSAKey", code: 1)
    }
    var lines = ["-----BEGIN RSA PRIVATE KEY-----"]
    var rest = Substring(der.base64EncodedString())
    while !rest.isEmpty {
        lines.append(String(rest.prefix(64)))
        rest = rest.dropFirst(64)
    }
    lines.append("-----END RSA PRIVATE KEY-----")
    return GeneratedRSAKey(pem: lines.joined(separator: "\n") + "\n", publicKey: publicKey)
}

func jwtVerifies(_ token: String, with publicKey: SecKey) throws -> Bool {
    let parts = token.split(separator: ".").map(String.init)
    guard parts.count == 3 else {
        throw TestHelperError.invalidTokenPartsCount
    }
    return SecKeyVerifySignature(
        publicKey,
        .rsaSignatureMessagePKCS1v15SHA256,
        Data("\(parts[0]).\(parts[1])".utf8) as CFData,
        try base64URLDecode(parts[2]) as CFData,
        nil
    )
}

func githubRunner(name: String, privateKeyPath: String? = nil, privateKeyCommand: [String]? = nil) -> Config.RunnerConfig {
    let github = GitHubProvisionerConfig(
        appId: 1,
        organization: "acme",
        repository: nil,
        privateKeyPath: privateKeyPath,
        privateKeyCommand: privateKeyCommand,
        runnerName: name,
        extraLabels: nil
    )
    return Config.RunnerConfig(
        name: name,
        vm: Config.VM(
            source: Config.VMSource(type: .oci, image: "ghcr.io/acme/vm:latest", name: nil),
            hardware: nil,
            mounts: [],
            cache: nil,
            run: .default,
            diskSizeGb: nil,
            ssh: .standard
        ),
        provisioner: Config.Provisioner(type: .github, script: nil, github: github),
        preRun: nil,
        postRun: nil,
        stopAfter: nil,
        healthCheck: nil
    )
}
