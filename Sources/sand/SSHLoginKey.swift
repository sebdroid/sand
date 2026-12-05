import CryptoKit
import Foundation

/// An ed25519 key pair made in sand for one VM. The private half is written once to the VM's folder and never leaves
/// the host. The public half reaches the guest only on standard input.
struct SSHLoginKey {
    let privateKeyFile: String
    let publicLine: String

    static func generate() -> SSHLoginKey {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation
        let publicBlob = SSHPublicKey.wireFormat(publicKey)
        return SSHLoginKey(
            privateKeyFile: openSSHFile(seed: key.rawRepresentation, publicKey: publicKey, publicBlob: publicBlob),
            publicLine: "\(SSHPublicKey.ed25519) \(publicBlob.base64EncodedString())"
        )
    }

    // The unencrypted openssh-key-v1 format that ssh reads (OpenSSH's PROTOCOL.key).
    private static func openSSHFile(seed: Data, publicKey: Data, publicBlob: Data) -> String {
        let check = UInt32.random(in: .min ... .max)
        var secret = Data()
        secret.appendUInt32(check)
        secret.appendUInt32(check)
        secret.appendString(Data(SSHPublicKey.ed25519.utf8))
        secret.appendString(publicKey)
        secret.appendString(seed + publicKey)
        secret.appendString(Data())
        var pad: UInt8 = 1
        while secret.count % 8 != 0 {
            secret.append(pad)
            pad += 1
        }
        var body = Data("openssh-key-v1".utf8) + Data([0])
        body.appendString(Data("none".utf8))
        body.appendString(Data("none".utf8))
        body.appendString(Data())
        body.appendUInt32(1)
        body.appendString(publicBlob)
        body.appendString(secret)
        var lines = ["-----BEGIN OPENSSH PRIVATE KEY-----"]
        var rest = Substring(body.base64EncodedString())
        while !rest.isEmpty {
            lines.append(String(rest.prefix(70)))
            rest = rest.dropFirst(70)
        }
        lines.append("-----END OPENSSH PRIVATE KEY-----")
        return lines.joined(separator: "\n") + "\n"
    }
}

// SSH's wire encoding (RFC 4251): a big-endian uint32, and a string as its length and then its bytes.
extension Data {
    mutating func appendUInt32(_ value: UInt32) {
        append(contentsOf: Swift.withUnsafeBytes(of: value.bigEndian, Array.init))
    }

    mutating func appendString(_ value: Data) {
        appendUInt32(UInt32(value.count))
        append(value)
    }
}
