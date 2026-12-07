import CryptoKit
import Foundation
import Security

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL: String) {
        let text = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - text.utf8.count % 4) % 4
        self.init(base64Encoded: text + String(repeating: "=", count: padding))
    }

    static func secureRandom() throws -> Data {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else { throw MeetingError.message("Couldn’t start a secure ChatGPT sign-in.") }
        return data
    }
}

enum ChatGPTIdentity {
    static let issuer = "https://auth.openai.com"

    struct Identity: Decodable {
        let sub: String
        let email: String?
        let name: String?
    }

    private struct Header: Decodable { let alg: String; let kid: String }

    private struct Claims: Decodable {
        let iss: String
        let aud: Audience
        let azp: String?
        let exp: TimeInterval
        let iat: TimeInterval
        let nbf: TimeInterval?
        let nonce: String
    }

    private struct Audience: Decodable {
        let values: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) { values = [value] }
            else { values = try container.decode([String].self) }
        }
    }

    private struct Keys: Decodable {
        struct Key: Decodable {
            let kid: String
            let kty: String
            let use: String?
            let alg: String?
            let n: String?
            let e: String?
        }
        let keys: [Key]
    }

    static func verify(_ jwt: String, jwks: Data, clientID: String, nonce: String,
                       now: Date = Date()) throws -> Identity {
        let invalid = MeetingError.message("Couldn’t verify the ChatGPT account. Sign in again from Setup.")
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = Data(base64URL: parts[0]),
              let claimsData = Data(base64URL: parts[1]), let signature = Data(base64URL: parts[2]),
              let header = try? JSONDecoder().decode(Header.self, from: headerData),
              header.alg == "RS256", !header.kid.isEmpty,
              let keys = try? JSONDecoder().decode(Keys.self, from: jwks) else { throw invalid }
        let candidates = keys.keys.filter { $0.kid == header.kid }
        guard candidates.count == 1, let key = candidates.first, key.kty == "RSA",
              key.use == nil || key.use == "sig", key.alg == nil || key.alg == "RS256",
              let modulus = key.n.flatMap(Data.init(base64URL:)), modulus.count >= 256,
              let exponent = key.e.flatMap(Data.init(base64URL:)), !exponent.isEmpty, exponent.count <= 4,
              let publicKey = SecKeyCreateWithData(
                der(0x30, integer(modulus) + integer(exponent)) as CFData,
                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil
              ),
              SecKeyGetBlockSize(publicKey) >= 256,
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil)
        else { throw invalid }
        let current = now.timeIntervalSince1970
        guard let claims = try? JSONDecoder().decode(Claims.self, from: claimsData),
              claims.iss == issuer, claims.aud.values.contains(clientID),
              (claims.aud.values.count == 1 || claims.azp == clientID),
              claims.azp == nil || claims.azp == clientID,
              claims.exp > current - 5, claims.iat <= current + 5, (claims.nbf ?? current) <= current + 5,
              claims.nonce == nonce,
              let identity = try? JSONDecoder().decode(Identity.self, from: claimsData),
              !identity.sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw invalid }
        return identity
    }

    private static func integer(_ bytes: Data) -> Data {
        let unsigned = Data(bytes.drop(while: { $0 == 0 }))
        return der(0x02, (unsigned.first ?? 0) >= 0x80 || unsigned.isEmpty ? Data([0]) + unsigned : unsigned)
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        if body.count < 128 { return Data([tag, UInt8(body.count)]) + body }
        var length = body.count
        var octets: [UInt8] = []
        while length > 0 {
            octets.insert(UInt8(length & 0xff), at: 0)
            length >>= 8
        }
        return Data([tag, 0x80 | UInt8(octets.count)] + octets) + body
    }

    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    }
}
