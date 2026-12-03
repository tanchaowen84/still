import CryptoKit
import Foundation
import Security

struct OAuthProof {
    let state: String
    let nonce: String
    let verifier: String

    init() throws {
        state = try Self.random()
        nonce = try Self.random()
        verifier = try Self.random()
    }

    var challenge: String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    private static func random() throws -> String {
        var data = Data(count: 32)
        let result = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw StillError("无法生成安全的授权请求。") }
        return data.base64URL
    }
}

struct ChatGPTIdentity: Decodable, Equatable {
    let iss: String
    let sub: String
    let email: String?
}

enum ChatGPTIDToken {
    private struct Header: Decodable { let alg: String; let kid: String }
    private struct JWKSet: Decodable { let keys: [JWK] }
    private struct JWK: Decodable {
        let kid: String
        let kty: String
        let n: String?
        let e: String?
        let alg: String?
    }
    private struct Claims: Decodable {
        let iss: String
        let sub: String
        let email: String?
        let nonce: String
        let exp: Double
        let aud: [String]
        let azp: String?

        private enum CodingKeys: String, CodingKey { case iss, sub, email, nonce, exp, aud, azp }
        init(from decoder: Decoder) throws {
            let input = try decoder.container(keyedBy: CodingKeys.self)
            iss = try input.decode(String.self, forKey: .iss)
            sub = try input.decode(String.self, forKey: .sub)
            email = try input.decodeIfPresent(String.self, forKey: .email)
            nonce = try input.decode(String.self, forKey: .nonce)
            exp = try input.decode(Double.self, forKey: .exp)
            if let single = try? input.decode(String.self, forKey: .aud) { aud = [single] }
            else { aud = try input.decode([String].self, forKey: .aud) }
            azp = try input.decodeIfPresent(String.self, forKey: .azp)
        }
    }

    static func verify(_ token: String, keys: Data, clientID: String, nonce: String, now: Date = Date()) throws -> ChatGPTIdentity {
        let invalid = StillError("无法验证 ChatGPT 登录身份。请重新授权。")
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        guard parts.count == 3,
              let headerData = Data(base64URL: String(parts[0])),
              let claimsData = Data(base64URL: String(parts[1])),
              let signature = Data(base64URL: String(parts[2])),
              let header = try? decoder.decode(Header.self, from: headerData), header.alg == "RS256",
              let set = try? decoder.decode(JWKSet.self, from: keys),
              let jwk = set.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" && ($0.alg == nil || $0.alg == header.alg) }),
              let modulus = jwk.n.flatMap(Data.init(base64URL:)),
              let exponent = jwk.e.flatMap(Data.init(base64URL:)),
              let key = rsaKey(modulus: modulus, exponent: exponent),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData, signature as CFData, nil),
              let claims = try? decoder.decode(Claims.self, from: claimsData),
              claims.iss == "https://auth.openai.com", claims.nonce == nonce, !claims.sub.isEmpty,
              claims.exp > now.timeIntervalSince1970, claims.aud.contains(clientID),
              claims.aud.count == 1 || claims.azp == clientID,
              claims.azp == nil || claims.azp == clientID else { throw invalid }
        return ChatGPTIdentity(iss: claims.iss, sub: claims.sub, email: claims.email)
    }

    private static func rsaKey(modulus: Data, exponent: Data) -> SecKey? {
        guard modulus.count >= 256, !exponent.isEmpty else { return nil }
        func integer(_ value: Data) -> Data {
            let first = value.first ?? 0
            return der(0x02, first >= 0x80 ? Data([0]) + value : value)
        }
        let key = der(0x30, integer(modulus) + integer(exponent))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        return SecKeyCreateWithData(key as CFData, attributes, nil)
    }

    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        var count = body.count
        var sizes: [UInt8] = []
        if count < 128 { sizes = [UInt8(count)] }
        else {
            while count > 0 {
                sizes.insert(UInt8(count & 255), at: 0)
                count >>= 8
            }
            sizes.insert(0x80 | UInt8(sizes.count), at: 0)
        }
        return Data([tag] + sizes) + body
    }
}

extension Data {
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    fileprivate init?(base64URL text: String) {
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        self.init(base64Encoded: value)
    }
}
