import Foundation
import Security
import Testing

@testable import PRTS

@MainActor
struct ChatGPTTests {
    @Test func latestOnlyWithinEachFamily() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ChatGPTModel.current(defaults) == .sol)
        #expect(ChatGPTModel.allCases == [.luna, .sol, .astra])
        let slugs = [
            "gpt-6.1-sol", "gpt-6.2-astra", "gpt-6.3-astra-preview",
            "gpt-6.3-astra-2026-01-01", "gpt-6-luna", "gpt-6.10-sol", "gpt-6.9-sol",
        ]
        #expect(ChatGPTModel.sol.newest(in: slugs) == "gpt-6.10-sol")
        #expect(ChatGPTModel.astra.newest(in: slugs) == nil)
        #expect(ChatGPTModel.luna.newest(in: slugs) == "gpt-6-luna")
        defaults.set("gpt-6.1-sol", forKey: "chatGPT.latest.sol")
        #expect(PhotoChatProvider.chatGPT.service(defaults)?.model == "gpt-6.2-sol")
        defaults.set("astra", forKey: ChatGPTModel.selectionKey)
        #expect(PhotoChatProvider.chatGPT.service(defaults)?.model == "gpt-6.3-astra")
        #expect(LiveCaptionPolicy.provider(defaults) == .qwen)
        defaults.set("chatGPT", forKey: LiveCaptionPolicy.selectionKey)
        #expect(LiveCaptionServices(defaults: defaults).service()?.model == "gpt-6.3-astra")
    }

    @Test func captionUsesOrderedResponsesImages() throws {
        let service = try #require(PhotoChatProvider.chatGPT.service())
        let frames = [Data([1]), Data([2]), Data([3]), Data([4])]
        let request = try LiveCaptionBackend.request(
            video: frames,
            previous: "有人",
            key: "fixture",
            service: service
        )
        #expect(request.url == ChatGPTAccount.endpoint)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(body["max_output_tokens"] == nil)
        #expect((body["reasoning"] as? [String: String])?["effort"] == "low")
        let input = try #require(body["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: String]])
        #expect(content.first?["text"]?.contains("有人") == true)
        #expect(
            content.compactMap { $0["image_url"] }
                == frames.map { "data:image/jpeg;base64," + $0.base64EncodedString() }
        )
    }

    @Test func registrationAndReturningCallback() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let auth = ChatGPTAuthorization(port: 54321, client: nil)
        let url = auth.url(defaults: defaults)
        #expect(url.host == "auth.openai.com")
        #expect(url.absoluteString.contains("agent_name_hint=PRTS"))
        let callback = "/auth/callback?state=" + auth.state + "&code=fixture"
        #expect(throws: ChatGPTError.self) { try auth.callback(callback) }
        let target = callback + "&client_id=issued"
        let result = try auth.callback(target)
        #expect(result.client == "issued")
        for bad in [
            target + "&state=wrong", target + "&error=access_denied", target + "&code=duplicate",
            "/other" + target,
        ] {
            #expect(throws: ChatGPTError.self) { try auth.callback(bad) }
        }
        let returning = ChatGPTAuthorization(port: 1234, client: result.client)
        #expect(!returning.url(defaults: defaults).absoluteString.contains("agent_name_hint"))
        let followup = "/auth/callback?state=" + returning.state + "&code=next"
        #expect(try returning.callback(followup).client == "issued")
        #expect(throws: ChatGPTError.self) { try returning.callback(followup + "&client_id=other") }
        #expect(throws: ChatGPTError.self) { try returning.callback(target) }
    }

    @Test func refreshPreservesSessionAndRequiresPlanScope() throws {
        func grant(_ scope: String?, refresh: String?) -> ChatGPTAccount.Grant {
            .init(
                access_token: "fixture",
                refresh_token: refresh,
                expires_in: 300,
                scope: scope,
                id_token: nil
            )
        }
        let first = try grant("resource.invoke chatgpt.tokens.use.direct", refresh: "old")
            .session(client: "app", subject: "test")
        let next = try grant(nil, refresh: "new").session(
            client: "app",
            subject: "test",
            previous: first
        )
        #expect(next.refresh == "new")
        #expect(next.id == first.id)
        #expect(throws: ChatGPTError.self) {
            try grant("openid", refresh: nil).session(
                client: "app",
                subject: "test",
                previous: first
            )
        }
    }
}

extension ChatGPTTests {
    @Test func signedIdentityIsBoundToAttemptAndClient() throws {
        let parameters: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
        ]
        let key = try #require(SecKeyCreateRandomKey(parameters as CFDictionary, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(key))
        let der = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        func encoded(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        // Security exports a 2048-bit modulus followed by the five-byte exponent field.
        let modulus = encoded(Data(der.dropLast(5).suffix(256)))
        let keys = try JSONSerialization.data(withJSONObject: [
            "keys": [["kid": "test", "kty": "RSA", "n": modulus, "e": "AQAB"]]
        ])
        let attempt = ChatGPTAuthorization(port: 1234, client: nil)
        let header = encoded(Data(#"{"alg":"RS256","kid":"test"}"#.utf8))
        func signed(expires: Double) throws -> String {
            let claims: [String: Any] = [
                "iss": "https://auth.openai.com", "sub": "subject",
                "aud": "client", "nonce": attempt.nonce, "exp": expires,
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims)
            let message = header + "." + encoded(payload)
            let signature = try #require(
                SecKeyCreateSignature(
                    key,
                    .rsaSignatureMessagePKCS1v15SHA256,
                    Data(message.utf8) as CFData,
                    nil
                )
            )
            return message + "." + encoded(signature as Data)
        }
        let jwt = try signed(expires: Date().timeIntervalSince1970 + 300)
        #expect(try attempt.verify(jwt, keys: keys, audience: "client") == "subject")
        #expect(throws: ChatGPTError.self) {
            try attempt.verify(jwt, keys: keys, audience: "wrong")
        }
        let another = ChatGPTAuthorization(port: 1234, client: nil)
        #expect(throws: ChatGPTError.self) {
            try another.verify(jwt, keys: keys, audience: "client")
        }
        let expired = try signed(expires: 0)
        #expect(throws: ChatGPTError.self) {
            try attempt.verify(expired, keys: keys, audience: "client")
        }
        #expect(throws: ChatGPTError.self) {
            try attempt.verify(jwt + "AA", keys: keys, audience: "client")
        }
    }
}

extension ChatGPTTests {
    @Test(.timeLimit(.minutes(1))) func browserCallbackStaysOnLoopback() async throws {
        let (attempt, target) = try await ChatGPTCallback.authorize(client: "app") { url in
            let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let redirect = fields?.first { $0.name == "redirect_uri" }?.value
            let state = fields?.first { $0.name == "state" }?.value
            guard let redirect, let state,
                let callback = URL(string: redirect + "?state=" + state + "&code=test"),
                callback.host == "127.0.0.1"
            else {
                Issue.record("Expected a loopback redirect")
                return
            }
            URLSession(configuration: .ephemeral).dataTask(with: callback) { _, _, _ in }.resume()
        }
        #expect(try attempt.callback(target).code == "test")
    }
}
