import CoreVideo
import Foundation
import SpatialCore
import Testing
import UIKit

@testable import PRTS

struct PhotoDescriptionTests {
    /// The expected text is independent of the implementation constant: comparing
    /// the request only with that constant cannot detect an omitted user requirement.
    @Test func fixedPromptAndSharedSystemRules() throws {
        #expect(SceneDescriptionPrompt.request == "描述眼前。")
        for rule in ["先说离用户最近的东西", "不指挥用户往哪边走", "不编造看不清的东西", "一到两句，不超过四十个字", "只学句式，不要照抄内容"] {
            #expect(PhotoPrompts.system.contains(rule))
        }
        for service in [PhotoChatService.qwen, .qwenOmni, .deepseek] {
            let request = try PhotoChatProtocol.request(
                jpeg: Data([1]),
                text: SceneDescriptionPrompt.request,
                key: "test-only",
                service: service,
                system: PhotoPrompts.system
            )
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let input = try #require(body["input"] as? [[String: Any]])
            #expect(input.count == 1)
            #expect(body["instructions"] as? String == PhotoPrompts.system)
            #expect(body["messages"] == nil)
            let content = try #require(input[0]["content"] as? [[String: Any]])
            #expect(content[0]["type"] as? String == "input_text")
            #expect(content[1]["type"] as? String == "input_image")
            #expect(content[0]["text"] as? String == "描述眼前。")
        }
    }

    @Test func exactRequestContract() throws {
        let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        let request = try PhotoChatProtocol.request(
            jpeg: jpeg,
            text: SceneDescriptionPrompt.request,
            key: "test-only",
            system: PhotoPrompts.system
        )
        #expect(
            request.url?.absoluteString
                == "https://maas.qianwenaiapi.com/compatible-mode/v1/responses"
        )
        #expect(request.httpMethod == "POST")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == "qwen3.8-flash")
        #expect(body["stream"] as? Bool == true)
        #expect(body["store"] as? Bool == false)
        #expect((body["reasoning"] as? [String: String])?["effort"] == "none")
        let messages = try #require(body["input"] as? [[String: Any]])
        #expect(body["instructions"] as? String == PhotoPrompts.system)
        let content = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(messages.last?["role"] as? String == "user")
        #expect(content[0]["text"] as? String == SceneDescriptionPrompt.request)
        #expect(
            content[1]["image_url"] as? String
                == "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        )
    }

    @Test func customQuestionReplacesDefault() throws {
        let request = try PhotoChatProtocol.request(
            jpeg: Data([1]),
            text: "门在哪里？",
            key: "test-only",
            system: PhotoPrompts.system
        )
        let data = try #require(request.httpBody)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("门在哪里？"))
        #expect(!json.contains(SceneDescriptionPrompt.request))
        #expect(!json.contains("最多两句"))
    }

    @Test func providerPresetsAndCustomEndpoint() throws {
        let deepseek = try PhotoChatProtocol.request(
            jpeg: Data([1]),
            text: "看",
            key: "test-only",
            service: .deepseek,
            system: PhotoPrompts.system
        )
        #expect(deepseek.url?.absoluteString == "https://api.deepseek.com/responses")
        let deepseekData = try #require(deepseek.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: deepseekData) as? [String: Any])
        #expect(body["model"] as? String == "deepseek-flash")
        #expect((body["reasoning"] as? [String: String])?["effort"] == "none")
        #expect(body["store"] == nil && body["thinking"] == nil)

        #expect(
            PhotoChatService.chatURL(from: " https://api.example.com/v1/ ")?.absoluteString
                == "https://api.example.com/v1/chat/completions"
        )
        #expect(
            PhotoChatService.chatURL(from: "https://api.example.com/v1/chat/completions")?
                .absoluteString == "https://api.example.com/v1/chat/completions"
        )
        #expect(PhotoChatService.chatURL(from: "http://api.example.com/v1") == nil)
        #expect(PhotoChatService.chatURL(from: "api.example.com") == nil)

        let defaults = try #require(
            UserDefaults(suiteName: "PhotoDescriptionTests.\(UUID().uuidString)")
        )
        #expect(PhotoChatProvider.current(defaults) == .onDevice)
        #expect(PhotoChatService.qwen.keyAccount == "api-key")
        defaults.set("custom", forKey: PhotoChatProvider.selectionKey)
        defaults.set("https://api.example.com/v1", forKey: PhotoChatProvider.customEndpointKey)
        #expect(PhotoChatProvider.custom.service(defaults) == nil)
        defaults.set("vision-mini", forKey: PhotoChatProvider.customModelKey)
        let custom = try #require(PhotoChatProvider.current(defaults).service(defaults))
        let customData = try #require(
            try PhotoChatProtocol.request(
                jpeg: Data([1]),
                text: "看",
                key: "test-only",
                service: custom,
                system: PhotoPrompts.system
            ).httpBody
        )
        let customBody = try #require(
            JSONSerialization.jsonObject(with: customData) as? [String: Any]
        )
        #expect(customBody["model"] as? String == "vision-mini")
        #expect(customBody["messages"] != nil && customBody["input"] == nil)
        #expect(customBody["thinking"] == nil && customBody["enable_thinking"] == nil)
        defaults.set(
            "https://api.example.com/v1/responses/",
            forKey: PhotoChatProvider.customEndpointKey
        )
        let responses = try #require(PhotoChatProvider.custom.service(defaults))
        #expect(responses.keyAccount == custom.keyAccount)
        #expect(responses.endpoint.absoluteString == "https://api.example.com/v1/responses")
        let request = try PhotoChatProtocol.request(
            jpeg: Data([1]),
            text: "看",
            key: "test-only",
            service: responses,
            system: nil
        )
        let data = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["input"] != nil && payload["messages"] == nil)
        #expect(payload["store"] as? Bool == false && payload["reasoning"] == nil)
    }

    @MainActor @Test func customTextReadingKeysFollowHTTPSOriginNotModelOrPath() throws {
        let name = "PhotoDescriptionTests.origin.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("custom", forKey: PhotoChatProvider.selectionKey)
        defaults.set(true, forKey: "photoDescription.uploadAllowed")
        let key = "api-key.custom.reader.example:443"
        var lookups: [String] = []
        func setup(_ url: String, model: String) -> String? {
            defaults.set(url, forKey: PhotoChatProvider.customEndpointKey)
            defaults.set(model, forKey: PhotoChatProvider.customModelKey)
            return TextReadingServices.cloudSetup(defaults: defaults) { account in
                lookups.append(account)
                return account == key ? "test-only" : nil
            }?.key
        }
        #expect(setup("https://Reader.example/v1", model: "one") == "test-only")
        #expect(setup("https://reader.example:443/v2", model: "two") == "test-only")
        #expect(setup("https://reader.example:8443/v2", model: "two") == nil)
        #expect(setup("https://other.example/v1", model: "one") == nil)
        #expect(setup("http://reader.example/v1", model: "one") == nil)
        #expect(
            lookups == [
                key, key, "api-key.custom.reader.example:8443", "api-key.custom.other.example:443",
            ]
        )
    }

    @Test func questionsCanTurnThinkingOn() throws {
        func body(_ service: PhotoChatService) throws -> [String: Any] {
            let data = try #require(
                try PhotoChatProtocol.request(
                    jpeg: Data([1]),
                    text: "看",
                    key: "test-only",
                    service: service,
                    system: PhotoPrompts.questionSystem,
                    thinking: true
                ).httpBody
            )
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        for service in [PhotoChatService.qwen, .qwenOmni, .deepseek] {
            #expect((try body(service)["reasoning"] as? [String: String])?["effort"] == "high")
        }
    }

    @Test func questionAnswersStopAtThreeSentences() {
        #expect(PhotoPrompts.threeSentences("一。二！三？四。") == "一。二！三？")
        #expect(PhotoPrompts.threeSentences("看不清。\n太暗了。\n换个地方。\n再试试。") == "看不清。\n太暗了。\n换个地方。")
        #expect(PhotoPrompts.threeSentences("开的，写着24小时营业。") == "开的，写着24小时营业。")
    }

    @Test(arguments: [
        "[DONE]", #"{"type":"response.failed"}"#, #"{"type":"error"}"#,
        #"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#,
        #"{"type":"response.completed","response":{"status":"incomplete","output":[]}}"#,
        #"{"type":"response.completed","response":{"status":"completed","output":[{"role":"assistant","type":"message","status":"incomplete","content":[{"type":"output_text","text":"半句"}]}]}}"#,
    ])
    func incompleteResponsesNeverReturnADelta(terminal: String) throws {
        var stream = PhotoChatStream(responses: true)
        try stream.receive(line: #"data: {"type":"response.output_text.delta","delta":"半句"}"#)
        try stream.receive(line: "")
        #expect(throws: PhotoChatError.incompleteStream) { try stream.finish() }
        try stream.receive(line: "data: " + terminal)
        #expect(throws: PhotoChatError.self) { try stream.finish() }
    }

    @Test func reasoningNeverBecomesSpeech() throws {
        var stream = PhotoChatStream()
        for line in [
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"private reasoning\"}}]}",
            "",
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"前方\"}}]}", "",
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"有一把椅子。\"},\"finish_reason\":\"stop\"}]}",
            "",
            "data: [DONE]", "",
        ] { try stream.receive(line: line) }
        #expect(try stream.finish() == "前方有一把椅子。")
    }

    @Test func onlyThePrimaryChoiceContributesTextOrAFinishReason() throws {
        var stream = PhotoChatStream()
        try stream.receive(
            line: """
                data: {"choices":[{"delta":{"content":"前方"}},{"delta":{"content":"备选"}}]}
                """
        )
        try stream.receive(line: "")
        try stream.receive(
            line: """
                data: {"choices":[{"index":1,"delta":{"content":"备选"}},\
                {"index":0,"delta":{"content":"有门。"},"finish_reason":"stop"}]}
                """
        )
        #expect(try stream.finish() == "前方有门。")
    }

    @Test func aSecondaryChoiceCannotCompleteAPartialAnswer() throws {
        var stream = PhotoChatStream()
        try stream.receive(
            line: """
                data: {"choices":[{"delta":{"content":"半句"}},{"finish_reason":"stop"}]}
                """
        )
        #expect(throws: PhotoChatError.incompleteStream) { try stream.finish() }
    }

    @Test(arguments: ["null", "\"0\"", "false", "-1", "0.5"])
    func malformedChoiceIndexCannotHideTruncation(index: String) throws {
        var stream = PhotoChatStream()
        try stream.receive(line: #"data: {"choices":[{"index":0,"delta":{"content":"前方"}}]}"#)
        try stream.receive(line: "")
        try stream.receive(
            line: "data: {\"choices\":[{\"index\":\(index),\"finish_reason\":\"length\"}]}"
        )
        #expect(throws: PhotoChatError.malformedStream) {
            try stream.receive(line: "")
            try stream.receive(line: "data: [DONE]")
            _ = try stream.finish()
        }
    }

    @Test func truncatedResponseIsNotSpoken() throws {
        var stream = PhotoChatStream()
        try stream.receive(line: "data: {\"choices\":[{\"delta\":{\"content\":\"半句\"}}]}")
        try stream.receive(line: "")
        #expect(throws: PhotoChatError.self) { try stream.finish() }
    }

    @Test(arguments: [("length", 8), ("content_filter", 5), ("error", 5)])
    func serviceTruncationFailsEvenWithDone(reason: String, code: Int) throws {
        var stream = PhotoChatStream()
        try stream.receive(line: "data: {\"choices\":[{\"delta\":{\"content\":\"半句\"}}]}")
        try stream.receive(line: "")
        try stream.receive(
            line: "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"\(reason)\"}]}"
        )
        do {
            try stream.receive(line: "")
            try stream.receive(line: "data: [DONE]")
            _ = try stream.finish()
            Issue.record("A service-truncated answer must not become a successful response")
        } catch let error as PhotoChatError {
            #expect(error.errorCode == code)
            #expect(!stream.completed)
        }
    }

    @Test(arguments: ["\r", "\n", "\r\n"])
    func embeddedCredentialLineBreaksFailBeforeBuildingARequest(lineBreak: String) {
        #expect(throws: PhotoChatError.missingKey) {
            try PhotoChatProtocol.request(
                jpeg: Data([1]),
                text: "test",
                key: "test\(lineBreak)only",
                system: nil
            )
        }
    }

    @Test func emptyAnswerAndMissingKeyFail() throws {
        var stream = PhotoChatStream()
        try stream.receive(line: "data: [DONE]")
        #expect(throws: PhotoChatError.self) { try stream.finish() }
        #expect(throws: PhotoChatError.self) {
            try PhotoChatProtocol.request(
                jpeg: Data([1]),
                text: "test",
                key: " ",
                system: PhotoPrompts.system
            )
        }
    }
}

struct PhotoImageTests {
    @Test func imageRotationRetainsFullAspectRatio() throws {
        var storage: CVPixelBuffer?
        #expect(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                640,
                480,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &storage
            ) == kCVReturnSuccess
        )
        let buffer = try #require(storage)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 100, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for orientation in ImageOrientation.allCases {
            let data = try PhotoImageEncoder.jpeg(
                pixelBuffer: buffer,
                orientation: orientation,
                longestSide: 1280
            )
            let image = try #require(UIImage(data: data)?.cgImage)
            #expect(image.width == (orientation.swapsAxes ? 480 : 640))
            #expect(image.height == (orientation.swapsAxes ? 640 : 480))
        }
    }
}

/// Intercepts every request in these tests; no DNS, real credentials or photos.
nonisolated final class PhotoMockURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let unauthorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer test-401"
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: unauthorized ? 401 : 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let sse: String
        if request.url?.lastPathComponent == "responses" {
            let terminal = """
                data: {"type":"response.completed","response":{"status":"completed","output":[\
                {"type":"reasoning"},\
                {"type":"message","role":"assistant","phase":"commentary","status":"completed",\
                "content":[{"type":"output_text","text":"分析"}]},\
                {"type":"message","role":"assistant","status":"completed",\
                "content":[{"type":"output_text","text":"前方是门。"}]}]}}
                """
            sse = [
                #"data: {"type":"response.output_text.delta","delta":"前方"}"#,
                terminal,
            ].joined(separator: "\r\n\r\n")
        } else {
            sse = [
                #"data: {"choices":[{"delta":{"reasoning_content":"分析","content":"有人。"}}]}"#,
                "data: [DONE]",
            ].joined(separator: "\r\n\r\n")
        }
        client?.urlProtocol(self, didLoad: Data((unauthorized ? "private server error" : sse).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct PhotoTransportTests {
    @Test func receivesMockStreamWithoutReasoning() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PhotoMockURLProtocol.self]
        let answer = try await PhotoChatClient().describe(
            jpeg: Data([1]),
            text: "测试",
            key: "test-only",
            system: PhotoPrompts.system,
            configuration: configuration
        )
        #expect(answer == "前方是门。")
    }
    @Test func jpegSequenceStillReadsChatCompletions() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PhotoMockURLProtocol.self]
        let request = try LiveCaptionBackend.request(
            video: [Data([1]), Data([2])],
            previous: nil,
            key: "test-only",
            service: .qwenOmni
        )
        let answer = try await PhotoChatClient().send(request, configuration: configuration)
        #expect(answer == "有人。")
    }

    @Test func HTTPFailureDoesNotExposeServerBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PhotoMockURLProtocol.self]
        do {
            _ = try await PhotoChatClient().describe(
                jpeg: Data([1]),
                text: "测试",
                key: "test-401",
                system: PhotoPrompts.system,
                configuration: configuration
            )
            Issue.record("HTTP failure must throw")
        } catch {
            #expect(error.localizedDescription.contains("401"))
            #expect(!error.localizedDescription.contains("private server error"))
        }
    }
}
