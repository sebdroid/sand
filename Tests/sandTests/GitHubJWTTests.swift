import Foundation
import Security
import Testing
@testable import sand

private enum TestKey {
    static let pkcs8Body = "MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQCuIBryNQJtQjysQ2xOt7alMuh88qUl/wmR1xsV+wlS1uKFrMum04TdEr0Xkzlivropn2zRu0SkR7Kej+dYDiYTmKt+rO0yShW4wg86K/mhdXTX5gd9KRNJpyU0DbAJK0FCAU4vwtL0ixgt53UdQawm1VxkACNejnKjTINXd9+6RgJAyu8wCzvd5K4ohhTEPh1+v+/Jz4W9rjRRHJNvOeP3ub7hGMCSdvyyumDvVwn7Me0UXfps6MzvUS1VqgoOVegzHbdc/HIl3Q9tx/WjJfjWJROzyLs7qSRciY+/+lAQ6s8Dl/2tPZdrUmElYNK0eG6i9w9uZzeaefQbsDkxF5NFAgMBAAECggEAF7qSUX191ivXntYVVWjdwAd+/UAH13S49iHtNAKg06Qq/HJ+0j4y9fmOwT6z7Ev3jKKILtCpWwXWRptvuGU9NSByBnJEZL0J1sLDVncVrrYV9TIIxTqqwTfA7yYKXkWBwB/zarjPDLpD0kWfhRwk/KnIzGvkZgddgfl0UKAqYfTctaz9jPfdI8HIKkKEdXGA8CiKtPATKvz7sk6yLhf5/1niPnT/3O94f5ObshByvWLsRLemrsVesgLFbQIAp2BDULqL3bxLlkrADNI9MkksqHJMftEeqNq5tHAh0zabtyyOYDgG7CbrDnOTnDJsOza9ok1yAv0XCG2XuQJVdTpDBQKBgQDj14yianr0vyRiBrUEtuuLNtKhB7iu5KGJwzeJmQHZmAouWXOpNsV3hAH9hpl2Z2LzoxiJhop8Hz69x2xI01ReMOWFrKn8+Gl3VMmWvaDO1iGo3Ea/Tj0Rqg1axbMYy4tafVxcPPaEEl3eR7YZxbNUDZakVnSLu8GQVEHTR4iRgwKBgQDDpRL7VoGvRJ5rJUP09yqLlU57sJw9Sro1VohpELfSq3o0E/pUVCyBgxrI48q11fmi+Q5O67LN6847Ke7SwxslI7tfg8X3GHWtQ5vonO6JCGJw26V8Qf/K1NRe2J0ukDUS3zHwJTXtrBArnljCWE/1JZV+1KuOC1x1l0YVNN4VlwKBgQCTCWoS7tDG3gvmzxlHH51GzGyFy2veQmIVe8x9mibdfAcl/khsLZKmHKUELjcfeH0damXNauw4Shm9c9Nn9CoAV2HoMJPLU60Me8VU6K+8i+hRB0cI8r7qhWn06J06JTGbhkdyp00X0pqNdo4Id9PRLKvJBppUCylRsW6BoSp7bQKBgHWVVJ8yEqcf+oYy03D6y9swVQcJ0h0UOG2uIDXlElXPMZbzGtRr8oO0I/jwzvgSLgLA5NSR29jfDAeK4DpTgJEFtKtnKyeiz7bel2lqSAKbw25I1GCl2fIxj6GhVnaRvRQmiIDoHE1HyEAu3vGO2h9gA0VC1Ah+04bo7/n22DLpAoGBAMtZLaG8gUjbQAVSpotYPfImxpR0zJ0Q3pj9oSgNbzcYftY47R+IeoBTfQowsAz1B2O9Mw6dPRaSV9nFBzGixVpF50nS2JnSAJjQMT9bZU1VbETn3dsbCGcbi2eqWRRobetT7V7Dg9tWaKK9eHCe+x2NVuqWk4s8inTmI068rDdy"
    static let pkcs1Body = "MIIEpAIBAAKCAQEAriAa8jUCbUI8rENsTre2pTLofPKlJf8JkdcbFfsJUtbihazLptOE3RK9F5M5Yr66KZ9s0btEpEeyno/nWA4mE5irfqztMkoVuMIPOiv5oXV01+YHfSkTSaclNA2wCStBQgFOL8LS9IsYLed1HUGsJtVcZAAjXo5yo0yDV3ffukYCQMrvMAs73eSuKIYUxD4dfr/vyc+Fva40URyTbznj97m+4RjAknb8srpg71cJ+zHtFF36bOjM71EtVaoKDlXoMx23XPxyJd0Pbcf1oyX41iUTs8i7O6kkXImPv/pQEOrPA5f9rT2Xa1JhJWDStHhuovcPbmc3mnn0G7A5MReTRQIDAQABAoIBABe6klF9fdYr157WFVVo3cAHfv1AB9d0uPYh7TQCoNOkKvxyftI+MvX5jsE+s+xL94yiiC7QqVsF1kabb7hlPTUgcgZyRGS9CdbCw1Z3Fa62FfUyCMU6qsE3wO8mCl5FgcAf82q4zwy6Q9JFn4UcJPypyMxr5GYHXYH5dFCgKmH03LWs/Yz33SPByCpChHVxgPAoirTwEyr8+7JOsi4X+f9Z4j50/9zveH+Tm7IQcr1i7ES3pq7FXrICxW0CAKdgQ1C6i928S5ZKwAzSPTJJLKhyTH7RHqjaubRwIdM2m7csjmA4Buwm6w5zk5wybDs2vaJNcgL9Fwhtl7kCVXU6QwUCgYEA49eMomp69L8kYga1BLbrizbSoQe4ruShicM3iZkB2ZgKLllzqTbFd4QB/YaZdmdi86MYiYaKfB8+vcdsSNNUXjDlhayp/Phpd1TJlr2gztYhqNxGv049EaoNWsWzGMuLWn1cXDz2hBJd3ke2GcWzVA2WpFZ0i7vBkFRB00eIkYMCgYEAw6US+1aBr0SeayVD9Pcqi5VOe7CcPUq6NVaIaRC30qt6NBP6VFQsgYMayOPKtdX5ovkOTuuyzevOOynu0sMbJSO7X4PF9xh1rUOb6JzuiQhicNulfEH/ytTUXtidLpA1Et8x8CU17awQK55YwlhP9SWVftSrjgtcdZdGFTTeFZcCgYEAkwlqEu7Qxt4L5s8ZRx+dRsxshctr3kJiFXvMfZom3XwHJf5IbC2SphylBC43H3h9HWplzWrsOEoZvXPTZ/QqAFdh6DCTy1OtDHvFVOivvIvoUQdHCPK+6oVp9OidOiUxm4ZHcqdNF9KajXaOCHfT0SyryQaaVAspUbFugaEqe20CgYB1lVSfMhKnH/qGMtNw+svbMFUHCdIdFDhtriA15RJVzzGW8xrUa/KDtCP48M74Ei4CwOTUkdvY3wwHiuA6U4CRBbSrZysnos+23pdpakgCm8NuSNRgpdnyMY+hoVZ2kb0UJoiA6BxNR8hALt7xjtofYANFQtQIftOG6O/59tgy6QKBgQDLWS2hvIFI20AFUqaLWD3yJsaUdMydEN6Y/aEoDW83GH7WOO0fiHqAU30KMLAM9QdjvTMOnT0WklfZxQcxosVaRedJ0tiZ0gCY0DE/W2VNVWxE593bGwhnG4tnqlkUaG3rU+1ew4PbVmiivXhwnvsdjVbqlpOLPIp05iNOvKw3cg=="

    static var pkcs8DER: [UInt8] { [UInt8](Data(base64Encoded: pkcs8Body)!) }
    static var pkcs1DER: Data { Data(base64Encoded: pkcs1Body)! }
}

private func pem(label: String, der: some Sequence<UInt8>) -> String {
    pem(label: label, base64: Data(der).base64EncodedString())
}

private func pem(label: String, base64: String) -> String {
    var lines = ["-----BEGIN \(label)-----"]
    var rest = Substring(base64)
    while !rest.isEmpty {
        lines.append(String(rest.prefix(64)))
        rest = rest.dropFirst(64)
    }
    lines.append("-----END \(label)-----")
    return lines.joined(separator: "\n") + "\n"
}

private func token(pem: String, appId: Int = 123, now: Double = 1000) throws -> String {
    let url = try writeTempFile(contents: pem, suffix: ".pem")
    return try GitHubAuth(app: .appId(appId), privateKeyPath: url.path).token(now: Date(timeIntervalSince1970: now))
}

private func rejection(of pem: String) -> GitHubAuthError? {
    do {
        _ = try RSAPrivateKeyPEM.pkcs1DER(fromPEM: Data(pem.utf8))
        return nil
    } catch let error as GitHubAuthError {
        return error
    } catch {
        return nil
    }
}

private func publicKey(of pem: String) throws -> SecKey {
    let key = try RSAPrivateKeyPEM.secKey(from: Data(pem.utf8))
    return try #require(SecKeyCopyPublicKey(key))
}

private func verifies(token: String, publicKey: SecKey) throws -> Bool {
    let parts = token.split(separator: ".").map(String.init)
    try #require(parts.count == 3)
    let signature = try base64URLDecode(parts[2])
    return SecKeyVerifySignature(
        publicKey,
        .rsaSignatureMessagePKCS1v15SHA256,
        Data("\(parts[0]).\(parts[1])".utf8) as CFData,
        signature as CFData,
        nil
    )
}

@Suite(.removesTemporaryFolders) struct GitHubJWTTests {
    private let pkcs1PEM = pem(label: "RSA PRIVATE KEY", base64: TestKey.pkcs1Body)
    private let pkcs8PEM = pem(label: "PRIVATE KEY", base64: TestKey.pkcs8Body)

    @Test func pkcs1AndPkcs8EncodingsProduceTheSameToken() throws {
        #expect(try token(pem: pkcs1PEM) == token(pem: pkcs8PEM))
    }

    @Test func signatureVerifiesAndHeaderIsRS256() throws {
        let jwt = try token(pem: pkcs1PEM)
        #expect(try verifies(token: jwt, publicKey: publicKey(of: pkcs1PEM)))

        let header = try #require(
            JSONSerialization.jsonObject(with: base64URLDecode(String(jwt.split(separator: ".")[0]))) as? [String: String]
        )
        #expect(header == ["alg": "RS256", "typ": "JWT"])
        let claims = try decodeJWTClaims(jwt)
        #expect(claims["iss"] as? String == "123")
        #expect((claims["iat"] as? NSNumber)?.intValue == 940)
        #expect((claims["exp"] as? NSNumber)?.intValue == 1060)
    }

    @Test func tokenUsesUnpaddedBase64URL() throws {
        for now in stride(from: 1000.0, to: 1040.0, by: 1) {
            let jwt = try token(pem: pkcs1PEM, appId: Int(now) * 7, now: now)
            #expect(jwt.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) })
        }
    }

    @Test func theIssuerIsTheClientIdWhenTheAppIsNamedByIt() throws {
        let url = try writeTempFile(contents: pkcs1PEM, suffix: ".pem")
        let byClientId = try GitHubAuth(app: .clientId("Iv23liAbCdEfGhIjKlMn"), privateKeyPath: url.path).token(now: Date(timeIntervalSince1970: 1000))
        let byNumber = try GitHubAuth(app: .appId(123), privateKeyPath: url.path).token(now: Date(timeIntervalSince1970: 1000))

        #expect(try decodeJWTClaims(byClientId)["iss"] as? String == "Iv23liAbCdEfGhIjKlMn")
        #expect(try decodeJWTClaims(byNumber)["iss"] as? String == "123")
        #expect(try verifies(token: byClientId, publicKey: publicKey(of: pkcs1PEM)))
    }

    @Test func pemWithCRLFAndLeadingTextIsAccepted() throws {
        let noisy = "# generated key\r\n" + pkcs8PEM.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try token(pem: noisy) == token(pem: pkcs1PEM))
    }

    @Test func generatedKeyRoundTrips() throws {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let privateKey = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let der = try #require(SecKeyCopyExternalRepresentation(privateKey, nil) as Data?)
        let jwt = try token(pem: pem(label: "RSA PRIVATE KEY", der: der))
        #expect(try verifies(token: jwt, publicKey: #require(SecKeyCopyPublicKey(privateKey))))
    }

    @Test(arguments: ["ENCRYPTED PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "PUBLIC KEY"])
    func unsupportedLabelsAreRejected(label: String) {
        let error = rejection(of: pem(label: label, der: TestKey.pkcs8DER))
        #expect(error == .invalidPrivateKey("unsupported PEM type \(label); expected RSA PRIVATE KEY or PRIVATE KEY"))
    }

    @Test func missingMarkersAreRejected() {
        #expect(rejection(of: "not a key at all\n") == .invalidPrivateKey("no PEM BEGIN line found"))
        #expect(rejection(of: "") == .invalidPrivateKey("no PEM BEGIN line found"))
        let noEnd = pkcs8PEM.replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
        #expect(rejection(of: noEnd) == .invalidPrivateKey("no PEM END line found for PRIVATE KEY"))
        let mismatched = pkcs8PEM.replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "-----END RSA PRIVATE KEY-----")
        #expect(rejection(of: mismatched) != nil)
    }

    @Test(arguments: ["PRIVATE KEY", "RSA PRIVATE KEY"])
    func garbageBetweenMarkersIsRejected(label: String) {
        for body in ["!!!!@@@@####", "????", "", "AAAA\nnot base64 here\nAAAA", "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nAAAA"] {
            let text = "-----BEGIN \(label)-----\n\(body)\n-----END \(label)-----\n"
            #expect(rejection(of: text) != nil)
        }
    }

    @Test func nonDERPKCS8BodyIsRejected() {
        let error = rejection(of: pem(label: "PRIVATE KEY", der: Array("hello world".utf8)))
        #expect(error == .invalidPrivateKey("malformed PKCS#8 key: unexpected tag"))
    }

    @Test func everyTruncationOfPKCS8IsRejected() {
        let der = TestKey.pkcs8DER
        for length in 1..<der.count {
            #expect(rejection(of: pem(label: "PRIVATE KEY", der: der.prefix(length))) != nil, "length \(length)")
        }
    }

    @Test func oversizedDeclaredLengthsAreRejected() {
        let body = Array(TestKey.pkcs8DER.dropFirst(4))
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: [0x30, 0x82, 0x04, 0xBE] + body)) == nil)
        let declaredLengths: [[UInt8]] = [
            [0x84, 0xFF, 0xFF, 0xFF, 0xFF],
            [0x83, 0x7F, 0xFF, 0xFF],
            [0x82, 0xFF, 0xFF],
            [0x88, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],
            [0x80],
            [0x85, 0x00, 0x00, 0x00, 0x04, 0xBE],
            [0x82]
        ]
        for length in declaredLengths {
            let der = [0x30] + length + body
            #expect(rejection(of: pem(label: "PRIVATE KEY", der: der)) != nil, "length bytes \(length)")
        }
    }

    @Test func oversizedInnerLengthsAreRejected() {
        let algorithmLengthIndex = 8
        let octetStringLengthIndex = 23
        let exceedsData = GitHubAuthError.invalidPrivateKey("malformed PKCS#8 key: length exceeds data")
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: TestKey.pkcs8DER)) == nil)

        var algorithm = TestKey.pkcs8DER
        algorithm.replaceSubrange(algorithmLengthIndex...algorithmLengthIndex, with: [0x82, 0xFF, 0xFF])
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: algorithm)) == exceedsData)

        var octetString = TestKey.pkcs8DER
        octetString.replaceSubrange(octetStringLengthIndex...(octetStringLengthIndex + 2), with: [0x84, 0xFF, 0xFF, 0xFF, 0xFF])
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: octetString)) == exceedsData)

        var shortOctetString = TestKey.pkcs8DER
        shortOctetString[octetStringLengthIndex + 1] = 0xFF
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: shortOctetString)) == exceedsData)
    }

    @Test func wrongAlgorithmOIDIsRejected() throws {
        var der = TestKey.pkcs8DER
        let oid: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
        let start = try #require(der.indices.first { der[$0...].starts(with: oid) })
        der[start + oid.count - 1] = 0x0A
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: der)) == .invalidPrivateKey("not an RSA key"))
    }

    @Test func unsupportedPKCS8VersionIsRejected() {
        var der = TestKey.pkcs8DER
        der[6] = 0x02
        #expect(rejection(of: pem(label: "PRIVATE KEY", der: der)) == .invalidPrivateKey("unsupported PKCS#8 version"))
    }

    @Test func pkcs1BodyThatIsNotAKeyFailsAtImport() {
        let text = pem(label: "RSA PRIVATE KEY", der: Array("definitely not a key".utf8))
        #expect(throws: GitHubAuthError.self) {
            _ = try RSAPrivateKeyPEM.secKey(from: Data(text.utf8))
        }
    }
}
