import CryptoKit
import Foundation
import Security

private extension Data {
    init(base64URL text: String) throws {
        let base64 = text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard
            let data = Data(
                base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)
            )
        else { throw ChatGPTError.authorization }
        self = data
    }
}

struct ChatGPTAuthorization {
    let state = UUID().uuidString
    let nonce = UUID().uuidString
    let verifier = UUID().uuidString + UUID().uuidString
    let client: String?
    let redirect: String

    init(port: UInt16, client: String?) {
        redirect = "http://127.0.0.1:\(port)/auth/callback"
        self.client = client
    }

    func url(defaults: UserDefaults = .standard) -> URL {
        let host = defaults.string(forKey: "chatGPT.host") ?? "urn:uuid:" + UUID().uuidString
        defaults.set(host, forKey: "chatGPT.host")
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var fields = [
            "client_id": client ?? "dynamic_agent_client", "ext_agent_host_id": host,
            "redirect_uri": redirect, "response_type": "code", "resource": ChatGPTAccount.resource,
            "scope":
                "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": challenge,
        ]
        if client == nil { fields["agent_name_hint"] = "PRTS" }
        var components = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url!
    }

    func callback(_ target: String) throws -> (code: String, client: String) {
        guard target.hasPrefix("/auth/callback?"),
            let items = URLComponents(string: target)?.queryItems
        else { throw ChatGPTError.authorization }
        func field(_ name: String) throws -> String? {
            let values = items.filter { $0.name == name }
            if values.isEmpty { return nil }
            guard values.count == 1, let value = values[0].value, !value.isEmpty
            else { throw ChatGPTError.authorization }
            return value
        }
        guard try field("state") == state, try field("error") == nil, let code = try field("code"),
            let issued = try field("client_id") ?? client, issued != "dynamic_agent_client",
            client == nil || client == issued
        else { throw ChatGPTError.authorization }
        return (code, issued)
    }

    func exchange(_ target: String) async throws -> ChatGPTAccount.Session {
        let result = try callback(target)
        let grant = try await ChatGPTAccount.grant(
            client: result.client,
            fields: [
                "grant_type": "authorization_code", "code": result.code,
                "code_verifier": verifier, "redirect_uri": redirect,
            ]
        )
        guard let jwt = grant.id_token else { throw ChatGPTError.authorization }
        let keys = try await ChatGPTAccount.data(
            URLRequest(url: URL(string: "https://auth.openai.com/.well-known/jwks.json")!)
        )
        let subject = try verify(jwt, keys: keys, audience: result.client)
        let session = try grant.session(client: result.client, subject: subject)
        return try await ChatGPTAccount.shared.loadModels(session, newLogin: true)
    }

    func verify(_ jwt: String, keys: Data, audience: String) throws -> String {
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3 else { throw ChatGPTError.authorization }
        let decoder = JSONDecoder()
        let header = try decoder.decode([String: String].self, from: Data(base64URL: parts[0]))
        let jwks = try decoder.decode(KeySet.self, from: keys)
        guard header["alg"] == "RS256", let kid = header["kid"],
            let key = jwks.keys.first(where: { $0.kid == kid && $0.kty == "RSA" }),
            SecKeyVerifySignature(
                try key.publicKey(),
                .rsaSignatureMessagePKCS1v15SHA256,
                Data((parts[0] + "." + parts[1]).utf8) as CFData,
                try Data(base64URL: parts[2]) as CFData,
                nil
            ),
            let claims = try JSONSerialization.jsonObject(with: Data(base64URL: parts[1]))
                as? [String: Any],
            claims["iss"] as? String == "https://auth.openai.com",
            claims["nonce"] as? String == nonce,
            claims["aud"] as? String == audience || claims["aud"] as? [String] == [audience],
            let exp = claims["exp"] as? Double, exp > Date().timeIntervalSince1970,
            let sub = claims["sub"] as? String, !sub.isEmpty
        else { throw ChatGPTError.authorization }
        return sub
    }

    private struct KeySet: Decodable {
        let keys: [Key]
        struct Key: Decodable {
            let kid: String
            let kty: String
            let n: String?
            let e: String?

            // Security imports an RSA public key as a DER sequence of two positive integers.
            func publicKey() throws -> SecKey {
                func der(_ tag: UInt8, _ bytes: Data) -> Data {
                    let count = bytes.count
                    let length: [UInt8] =
                        count < 128
                        ? [UInt8(count)]
                        : count < 256
                            ? [0x81, UInt8(count)] : [0x82, UInt8(count >> 8), UInt8(count & 255)]
                    return Data([tag] + length) + bytes
                }
                func integer(_ value: String?) throws -> Data {
                    guard let value, value.count <= 2048 else { throw ChatGPTError.authorization }
                    var bytes = try Data(base64URL: value)
                    if let first = bytes.first, first >= 128 { bytes.insert(0, at: 0) }
                    return der(2, bytes)
                }
                let rsa = try der(0x30, integer(n) + integer(e))
                let attributes = [
                    kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
                ]
                guard let key = SecKeyCreateWithData(rsa as CFData, attributes as CFDictionary, nil)
                else { throw ChatGPTError.authorization }
                return key
            }
        }
    }
}
