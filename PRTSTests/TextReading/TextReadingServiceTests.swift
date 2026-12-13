import Foundation
import Testing

@testable import PRTS

@MainActor
struct TextReadingServiceTests {
    @Test(arguments: [
        "<5℃冷藏", "<div>营业时间</div>", "a<b", "原文</thi", "<think>", "<think>原文</think>",
        "<think><think>原文</think></think>", "<think>一</think><think>二</think>",
    ])
    func remoteCopyPreservesLiteralText(text: String) throws {
        let (surface, copy) = try TextReadingBackend.parseRemoteAnswer("纸张\n\(text)")
        #expect(surface == .paper)
        var answer = TextReadingAnswer(lead: "你面前的纸张上写着")
        let spoken = answer.append(copy) + answer.finish()
        #expect(spoken == ["你面前的纸张上写着：\(text)"])
    }

    @Test func remoteCopyPreservesAnUnmatchedClosingTag() throws {
        let (surface, copy) = try TextReadingBackend.parseRemoteAnswer(
            "牌子\n标签 </think> 后还有文字"
        )
        #expect(surface == .sign)
        #expect(copy == "\n标签 </think> 后还有文字")
    }

    @Test(arguments: ["", " \n\t"])
    func streamedReasoningEnvelopeNeverReachesSpeech(whitespace: String) throws {
        var stream = PhotoChatStream()
        for piece in [whitespace + "<thi", "nk>我在识别文本。</think>\n纸张\n", "药品名称"] {
            let delta = ["content": piece, "reasoning_content": "不应朗读的独立思考字段"]
            let choice: [String: Any] = ["index": 0, "delta": delta]
            let event: [String: Any] = ["choices": [choice]]
            let data = try JSONSerialization.data(withJSONObject: event)
            let payload = try #require(String(data: data, encoding: .utf8))
            try stream.receive(line: "data: \(payload)")
            try stream.receive(line: "")
        }
        try stream.receive(line: "data: [DONE]")
        try stream.receive(line: "")
        let (surface, copy) = try TextReadingBackend.parseRemoteAnswer(stream.finish())
        #expect(surface == .paper)
        var answer = TextReadingAnswer(lead: "你面前的纸张上写着")
        #expect(answer.append(copy) + answer.finish() == ["你面前的纸张上写着：药品名称"])
    }

    @Test(arguments: ["无", "无。"])
    func reasoningEnvelopeCanReportNoText(marker: String) throws {
        let response = "<think>思考</think>\n\(marker)"
        let (surface, copy) = try TextReadingBackend.parseRemoteAnswer(response)
        #expect(surface == .object)
        #expect(copy.isEmpty)
    }

    @Test(arguments: ["直接正文", "纸张上的文字\n正文", "牌子</think>\n正文"])
    func reasoningEnvelopeAcceptsUnclassifiedCopy(text: String) throws {
        let response = "<think>思考</think>\n\(text)"
        let (surface, copy) = try TextReadingBackend.parseRemoteAnswer(response)
        #expect(surface == .object)
        #expect(copy == text)
    }

    @Test(arguments: ["<think>未结束", "<think>推理。</think>\n "])
    func incompleteReasoningEnvelopeUsesTheExistingLocalFallback(text: String) async throws {
        var readers: [TextReadingService.Reader] = []
        try await TextReadingService.custom.read(remoteAvailable: true) { reader in
            readers.append(reader)
            if reader == .remote {
                _ = try TextReadingBackend.parseRemoteAnswer(text)
            }
        }
        #expect(readers == [.remote, .onDevice])
    }

    @Test func selectionsPreserveProviderAndVisionValues() {
        let name = "TextReadingServiceTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(
            TextReadingService.allCases == [
                .vlm, .onDevice, .chatGPT, .qwen, .deepseek, .custom, .vision,
            ]
        )
        #expect(TextReadingService.current(defaults) == .vlm)
        for selection in TextReadingService.allCases {
            defaults.set(selection.rawValue, forKey: TextReadingService.selectionKey)
            #expect(TextReadingService.current(defaults) == selection)
        }
    }

    @Test(arguments: TextReadingService.allCases, PhotoChatProvider.allCases)
    func fallbackChainUsesTheSelectedProvider(
        selection: TextReadingService,
        defaultProvider: PhotoChatProvider
    ) async throws {
        let name = "TextReadingServiceTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(defaultProvider.rawValue, forKey: PhotoChatProvider.selectionKey)
        defaults.set(selection.rawValue, forKey: TextReadingService.selectionKey)
        let provider = IntelligenceFeature.textReading.provider(defaults)
        let remoteAvailable = provider != nil && provider != .onDevice
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.current(defaults).read(remoteAvailable: remoteAvailable) {
            calls.append($0)
            if $0 != .vision { throw URLError(.cannotConnectToHost) }
        }
        let expected: [TextReadingService.Reader]
        switch selection {
        case .vision: expected = [.vision]
        case .onDevice: expected = [.onDevice, .vision]
        case .vlm:
            expected =
                defaultProvider == .onDevice
                ? [.onDevice, .vision] : [.remote, .onDevice, .vision]
        case .chatGPT, .qwen, .deepseek, .custom: expected = [.remote, .onDevice, .vision]
        }
        #expect(calls == expected)
    }

    @Test func successfulRemoteReadingDoesNotStartLocalReaders() async throws {
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.vlm.read(remoteAvailable: true) { calls.append($0) }
        #expect(calls == [.remote])
    }

    @Test func unavailableRemoteFallsBackToTheLocalModel() async throws {
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.vlm.read(remoteAvailable: true) { reader in
            calls.append(reader)
            if reader == .remote { throw URLError(.cannotConnectToHost) }
        }
        #expect(calls == [.remote, .onDevice])
    }

    @Test func missingRemoteSetupStartsOffline() async throws {
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.vlm.read(remoteAvailable: false) { calls.append($0) }
        #expect(calls == [.onDevice])
    }

    @Test func failedModelsFallBackToVision() async throws {
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.vlm.read(remoteAvailable: true) { reader in
            calls.append(reader)
            if reader != .vision { throw URLError(.unknown) }
        }
        #expect(calls == [.remote, .onDevice, .vision])
    }

    @Test func visionNeverStartsAModel() async throws {
        var calls: [TextReadingService.Reader] = []
        try await TextReadingService.vision.read(remoteAvailable: true) { calls.append($0) }
        #expect(calls == [.vision])
    }

    @Test func failedVisionDoesNotStartAnotherReader() async {
        var calls: [TextReadingService.Reader] = []
        do {
            try await TextReadingService.vision.read(remoteAvailable: true) { reader in
                calls.append(reader)
                throw URLError(.unknown)
            }
            Issue.record("Expected the final reader's error")
        } catch {
            #expect((error as? URLError)?.code == .unknown)
        }
        #expect(calls == [.vision])
    }

    @Test func cancellationNeverStartsFallback() async {
        let errors: [any Error] = [CancellationError(), URLError(.cancelled)]
        for error in errors {
            var calls: [TextReadingService.Reader] = []
            do {
                try await TextReadingService.vlm.read(remoteAvailable: true) { reader in
                    calls.append(reader)
                    throw error
                }
                Issue.record("Expected cancellation")
            } catch {
                #expect(error is CancellationError)
            }
            #expect(calls == [.remote])
        }
    }

    @Test func cancelledTaskDoesNotStartAReader() async {
        var calls: [TextReadingService.Reader] = []
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await TextReadingService.vlm.read(remoteAvailable: true) { calls.append($0) }
                Issue.record("Expected cancellation")
            } catch {
                #expect(error is CancellationError)
            }
        }
        await task.value
        #expect(calls.isEmpty)
    }

    @Test func cancellationDuringARequestPreventsFallbackAfterANetworkError() async {
        var calls: [TextReadingService.Reader] = []
        let task = Task { @MainActor in
            do {
                try await TextReadingService.vlm.read(remoteAvailable: true) { reader in
                    calls.append(reader)
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw URLError(.networkConnectionLost)
                }
                Issue.record("Expected cancellation")
            } catch {
                #expect(error is CancellationError)
            }
        }
        await task.value
        #expect(calls == [.remote])
    }
}
