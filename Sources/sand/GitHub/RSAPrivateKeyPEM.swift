import Foundation
import Security

enum RSAPrivateKeyPEM {
    private static let rsaEncryptionOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]

    static func secKey(from pem: Data) throws -> SecKey {
        var der = try pkcs1DER(fromPEM: pem)
        defer { der.zeroize() }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, &error) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown error"
            throw GitHubAuthError.invalidPrivateKey("could not import RSA private key: \(reason)")
        }
        return key
    }

    static func pkcs1DER(fromPEM data: Data) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitHubAuthError.invalidPrivateKey("private key is not valid UTF-8 text")
        }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let beginIndex = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") && $0.hasSuffix("-----") }) else {
            throw GitHubAuthError.invalidPrivateKey("no PEM BEGIN line found")
        }
        let label = String(lines[beginIndex].dropFirst("-----BEGIN ".count).dropLast("-----".count))
        guard label == "RSA PRIVATE KEY" || label == "PRIVATE KEY" else {
            throw GitHubAuthError.invalidPrivateKey(
                "unsupported PEM type \(label); expected RSA PRIVATE KEY or PRIVATE KEY"
            )
        }
        let endMarker = "-----END \(label)-----"
        guard let endIndex = lines[(beginIndex + 1)...].firstIndex(of: endMarker) else {
            throw GitHubAuthError.invalidPrivateKey("no PEM END line found for \(label)")
        }
        let body = lines[(beginIndex + 1)..<endIndex]
        guard !body.contains(where: { $0.contains(":") }) else {
            throw GitHubAuthError.invalidPrivateKey("PEM headers are not supported; the key may be encrypted")
        }
        guard var der = Data(base64Encoded: body.joined()), !der.isEmpty else {
            throw GitHubAuthError.invalidPrivateKey("PEM body is not valid base64")
        }
        guard label == "PRIVATE KEY" else {
            return der
        }
        defer { der.zeroize() }
        var bytes = [UInt8](der)
        defer { bytes.zeroize() }
        return try unwrapPKCS8(bytes)
    }

    private static func unwrapPKCS8(_ der: [UInt8]) throws -> Data {
        var outer = DERReader(der)
        var privateKeyInfo = outer.reader(for: try outer.read(tag: 0x30))
        let version = der[try privateKeyInfo.read(tag: 0x02)]
        guard version.elementsEqual([0]) || version.elementsEqual([1]) else {
            throw GitHubAuthError.invalidPrivateKey("unsupported PKCS#8 version")
        }
        var algorithm = privateKeyInfo.reader(for: try privateKeyInfo.read(tag: 0x30))
        guard der[try algorithm.read(tag: 0x06)].elementsEqual(rsaEncryptionOID) else {
            throw GitHubAuthError.invalidPrivateKey("not an RSA key")
        }
        return Data(der[try privateKeyInfo.read(tag: 0x04)])
    }
}

// Returns ranges into the caller's bytes rather than copies, so the only copy of the key is the one the caller zeroes.
private struct DERReader {
    private let bytes: [UInt8]
    private var offset: Int
    private let end: Int

    init(_ bytes: [UInt8]) {
        self.init(bytes, range: bytes.indices)
    }

    private init(_ bytes: [UInt8], range: Range<Int>) {
        self.bytes = bytes
        offset = range.lowerBound
        end = range.upperBound
    }

    func reader(for range: Range<Int>) -> DERReader {
        DERReader(bytes, range: range)
    }

    mutating func read(tag expected: UInt8) throws -> Range<Int> {
        guard offset < end, bytes[offset] == expected else {
            throw malformed("unexpected tag")
        }
        offset += 1
        let length = try readLength()
        guard length <= end - offset else {
            throw malformed("length exceeds data")
        }
        defer { offset += length }
        return offset..<(offset + length)
    }

    private mutating func readLength() throws -> Int {
        guard offset < end else {
            throw malformed("truncated length")
        }
        let first = bytes[offset]
        offset += 1
        if first < 0x80 {
            return Int(first)
        }
        let count = Int(first & 0x7F)
        guard (1...4).contains(count), count <= end - offset else {
            throw malformed("unsupported length encoding")
        }
        var length = 0
        for byte in bytes[offset..<(offset + count)] {
            length = length << 8 | Int(byte)
        }
        offset += count
        return length
    }

    private func malformed(_ detail: String) -> GitHubAuthError {
        .invalidPrivateKey("malformed PKCS#8 key: \(detail)")
    }
}
