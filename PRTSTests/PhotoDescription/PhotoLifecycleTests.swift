import Foundation
import Testing

@testable import PRTS

@MainActor
private final class PhotoTestState {
    var allowUpload = true
    var onDevice = false
    var highResolution = false
    var capturedLongestSide: CGFloat?
    var hasCredential = true
    var speechAuthorized = true
    var events: [String] = []
}

@MainActor
private final class PhotoTestRecognizer: PhotoRecognizing {
    let state: PhotoTestState
    var question = "门在哪里？"
    init(_ state: PhotoTestState) { self.state = state }
    private(set) var onDeviceOnly: Bool?
    var afterStart: (() async throws -> Void)?
    func start(onDeviceOnly: Bool) async throws {
        self.onDeviceOnly = onDeviceOnly
        state.events.append("record")
        try await afterStart?()
    }
    func endCapture() -> Bool {
        guard onDeviceOnly != nil else { return false }
        state.events.append("stop-mic")
        return true
    }
    func finish() async throws -> String {
        state.events.append("transcript")
        return question
    }
    func cancel() {
        onDeviceOnly = nil
        state.events.append("cancel-mic")
    }
}

@MainActor
private final class PhotoTestAnswerAudio: AnswerAudio {
    let state: PhotoTestState
    var onFinished: (() -> Void)?
    var spoken: [String] = []
    init(_ state: PhotoTestState) { self.state = state }
    func cue(_ cue: AnswerCue) throws {
        state.events.append(cue == .submit ? "A" : "B")
    }
    func speak(_ text: String) throws {
        state.events.append("speak")
        spoken.append(text)
    }
    func stop() { state.events.append("stop-audio") }
}

/// Responses intentionally ignore task cancellation, exercising the coordinator's
/// generation check against callbacks which arrive after the user has cancelled.
private actor PhotoTestNetwork {
    nonisolated struct Request: Sendable {
        let image: Data
        let question: String?
        let key: String
        let configuration: PhotoDescriptionConfiguration
    }
    private(set) var requests: [Request] = []
    private var responses: [Int: CheckedContinuation<String, Error>] = [:]
    private var arrivals: [(Int, CheckedContinuation<Void, Never>)] = []

    func send(_ image: Data, _ question: String?, _ request: PhotoDescriptionRequest) async throws
        -> String
    {
        let index = requests.count
        requests.append(
            Request(
                image: image,
                question: question,
                key: request.key,
                configuration: request.configuration
            )
        )
        return try await withCheckedThrowingContinuation { continuation in
            responses[index] = continuation
            let ready = arrivals.filter { $0.0 <= requests.count }
            arrivals.removeAll { $0.0 <= requests.count }
            ready.forEach { $0.1.resume() }
        }
    }
    func waitForRequests(_ count: Int) async {
        if requests.count >= count { return }
        await withCheckedContinuation { arrivals.append((count, $0)) }
    }
    func fail(_ index: Int) {
        responses.removeValue(forKey: index)?.resume(throwing: PhotoChatError.incompleteStream)
    }
    func reply(_ index: Int, _ answer: String) {
        responses.removeValue(forKey: index)?.resume(returning: answer)
    }
}

@MainActor
private final class PhotoFixture {
    let state = PhotoTestState()
    let network = PhotoTestNetwork()
    let audio: PhotoTestAnswerAudio
    let recognizer: PhotoTestRecognizer
    let coordinator: PhotoDescriptionCoordinator
    init(configure: (inout PhotoDescriptionServices) -> Void = { _ in }) {
        let state = self.state
        let network = self.network
        audio = PhotoTestAnswerAudio(state)
        recognizer = PhotoTestRecognizer(state)
        var services = PhotoDescriptionServices()
        services.errors = .ignored
        services.configuration = { _ in
            PhotoDescriptionConfiguration(
                provider: state.onDevice ? .onDevice : .qwen,
                service: state.onDevice ? nil : .qwen,
                system: PhotoPrompts.system,
                thinking: false,
                uploadAllowed: state.allowUpload,
                highResolution: state.highResolution
            )
        }
        services.credential = { _ in state.hasCredential ? "synthetic-test-key" : nil }
        services.speechAuthorized = { state.speechAuthorized }
        services.requestSpeechPermission = { false }
        configure(&services)
        services.describe = { try await network.send($0, $1, $2) }
        coordinator = PhotoDescriptionCoordinator(
            recognizer: recognizer,
            audio: audio,
            services: services
        )
    }
    func perform(_ action: PhotoAction) {
        _ = coordinator.perform(
            action,
            capture: { [state] longestSide in
                state.capturedLongestSide = longestSide
                state.events.append("capture")
                return Task { Data([0xff, 0xd8, 0xff, 0xd9]) }
            },
            silence: { [state] in state.events.append("silence") }
        )
    }
}

@MainActor
struct PhotoLifecycleTests {
    @Test func rejectedLateHoldCannotSendAnExplicitAccessibilityQuestion() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        await f.coordinator.work?.value
        var time = 1.0
        let input = PhotoButtonInput(now: { time })
        func handle(_ event: PhotoPressState.Action) -> Bool {
            guard case .photo(let action) = event else { return false }
            return f.coordinator.perform(action, capture: { _ in Task { Data() } }, silence: {})
        }
        input.down(captionsRunning: false, perform: handle)
        time += 0.501
        input.up(perform: handle)
        #expect(!f.state.events.contains("stop-mic"))
        #expect(await f.network.requests.isEmpty)

        f.perform(.stopRecording)
        await f.network.waitForRequests(1)
        #expect(await f.network.requests.count == 1)
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["门口。"])
    }

    @Test func cancellingAnotherPressDoesNotDiscardASubmittedPhoto() async {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        await f.network.waitForRequests(1)
        f.perform(.startRecording)
        f.coordinator.cancelUnreleasedQuestion()
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["门口。"])
    }

    @Test func audioInterruptionAfterReleaseCancelsSubmission() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        await f.coordinator.work?.value
        f.perform(.stopRecording)
        #expect(f.state.events.last == "stop-mic")
        let submission = f.coordinator.work
        f.coordinator.setFeedbackEnabled(false)
        await submission?.value
        #expect(submission?.isCancelled == true)
        #expect(await f.network.requests.isEmpty)
        #expect(f.audio.spoken.isEmpty)
        #expect(!f.coordinator.busy)
    }

    #if PRTS_DEV
    @Test func captureReceivesTheInteractionRecordingContextBeforeDetachedEncoding() async {
        let f = PhotoFixture()
        var capturedID: String?
        var capturedGeneration: UInt64?
        _ = f.coordinator.perform(
            .shortCapture,
            capture: { _ in
                capturedID = DevInteractionRecording.interactionID
                capturedGeneration = DevInteractionRecording.recordingGeneration
                return Task { Data() }
            },
            silence: {}
        )
        #expect(capturedID != nil)
        #expect(capturedGeneration == RecordingStore.shared.admissionGeneration)
        await f.network.waitForRequests(1)
        await f.network.reply(0, "测试回答")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }
    #endif

    @Test func losingFocusCancelsInferenceAndDiscardsItsLateAnswer() async {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        await f.network.waitForRequests(1)
        let pending = f.coordinator.work
        f.coordinator.setFeedbackEnabled(false)
        #expect(!f.coordinator.busy)
        #expect(pending?.isCancelled == true)
        f.coordinator.setFeedbackEnabled(true)
        await f.network.reply(0, "迟到的回答")
        await pending?.value
        #expect(f.audio.spoken.isEmpty)
        #expect(!f.coordinator.busy)

        f.perform(.shortCapture)
        await f.network.waitForRequests(2)
        await f.network.reply(1, "新的回答")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["新的回答"])
        f.coordinator.cancel()
    }

    @Test func mutingAnAnswerAlreadyPlayingReleasesTheInteraction() async {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        await f.network.waitForRequests(1)
        await f.network.reply(0, "正在播放")
        await f.coordinator.work?.value
        #expect(f.coordinator.busy)
        f.coordinator.setFeedbackEnabled(false)
        #expect(!f.coordinator.busy)
        #expect(f.state.events.last == "stop-audio")
    }

    @Test(arguments: [false, true], [false, true])
    func highResolutionAppliesAtQuestionCapture(highResolution: Bool, onDevice: Bool) async {
        let f = PhotoFixture()
        f.state.highResolution = highResolution
        f.state.onDevice = onDevice
        f.perform(.startRecording)
        #expect(f.state.capturedLongestSide == (highResolution ? 1920 : 1280))
        f.coordinator.cancel()

        f.perform(.shortCapture)
        #expect(f.state.capturedLongestSide == 1280)
        await f.network.waitForRequests(1)
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }

    @Test func confirmedShortCaptureSendsTheImageWithoutAQuestion() async throws {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        await f.coordinator.work?.value
        #expect(f.state.events == ["silence", "capture", "A"])
        await f.network.waitForRequests(1)
        let requests = await f.network.requests
        #expect(requests[0].question == nil)
        #expect(requests[0].image == Data([0xff, 0xd8, 0xff, 0xd9]))
        await f.network.reply(0, "前方是门。")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["前方是门。"])
        #expect(f.coordinator.busy)
        f.audio.onFinished?()
        #expect(!f.coordinator.busy)
    }

    @Test func recordingStopsBeforeSubmitCue() async throws {
        let f = PhotoFixture()
        f.perform(.startRecording)
        await f.coordinator.work?.value
        #expect(f.state.events == ["silence", "capture", "B", "record"])
        f.perform(.stopRecording)
        await f.coordinator.work?.value
        let stopped = f.state.events.firstIndex(of: "stop-mic")!
        #expect(f.state.events[stopped + 1] == "A")
        await f.network.waitForRequests(1)
        let requests = await f.network.requests
        #expect(requests[0].question == "门在哪里？")
        #expect(f.state.events.filter { $0 == "capture" }.count == 1)
        await f.network.reply(0, "门在左侧。")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["门在左侧。"])
        f.coordinator.cancel()
    }

    @Test(arguments: [false, true])
    func releaseIgnoresLateMicrophoneStartup(fails: Bool) async {
        let f = PhotoFixture()
        let started = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        f.recognizer.afterStart = {
            await withCheckedContinuation { pause in
                started.continuation.yield(pause)
            }
            if fails { throw PhotoChatError.incompleteStream }
        }
        f.coordinator.localized = { $0 }
        f.perform(.startRecording)
        let starting = f.coordinator.work
        var starts = started.stream.makeAsyncIterator()
        let paused = await starts.next()
        f.perform(.stopRecording)
        await f.network.waitForRequests(1)
        paused?.resume()
        await starting?.value
        #expect(starting?.isCancelled == true)
        #expect(f.coordinator.message == "photo.message.describing")
        #expect(f.audio.spoken.isEmpty)
        await f.network.reply(0, "门在左侧。")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["门在左侧。"])
        f.coordinator.cancel()
    }

    @Test func releaseBeforeTheMicrophoneStartsNeverRecordsOrSubmits() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        let starting = f.coordinator.work
        f.perform(.stopRecording)
        await f.coordinator.work?.value
        await starting?.value
        #expect(!f.state.events.contains("record"))
        #expect(!f.state.events.contains("transcript"))
        #expect(await f.network.requests.isEmpty)
        #expect(!f.coordinator.busy)
    }

    @Test func cancelWhileTheCueStartsNeverStartsTheMicrophone() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        let work = f.coordinator.work
        f.coordinator.cancel()
        await work?.value
        #expect(!f.state.events.contains("record"))
        #expect(!f.coordinator.busy)
    }

    @Test func repeatedLongPressSendsOnlyTheCurrentTranscript() async throws {
        let f = PhotoFixture()
        let questions = ["请告诉我\n门的“颜色”是什么？", "路牌上写了什么？"]
        for (index, question) in questions.enumerated() {
            f.recognizer.question = question
            f.perform(.startRecording)
            await f.coordinator.work?.value
            f.perform(.stopRecording)
            await f.network.waitForRequests(index + 1)
            let sent = await f.network.requests[index]
            #expect(sent.question == question)
            // Verify the question survives JSON encoding without changing the transcript's
            // punctuation/newlines or accumulating prior prompts.
            let request = try PhotoChatProtocol.request(
                jpeg: sent.image,
                text: try #require(sent.question),
                key: sent.key,
                system: PhotoPrompts.questionSystem
            )
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.first?["content"] as? String == PhotoPrompts.questionSystem)
            let content = try #require(messages.last?["content"] as? [[String: Any]])
            #expect(content[0]["text"] as? String == question)
            await f.network.reply(index, "测试回答")
            await f.coordinator.work?.value
            f.audio.onFinished?()
            #expect(!f.coordinator.busy)
        }
    }

    @Test func oldResponseCannotSpeakOrCancelNewInteraction() async {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        let oldWork = f.coordinator.work
        await f.network.waitForRequests(1)
        f.coordinator.cancel()

        f.perform(.shortCapture)
        await f.network.waitForRequests(2)
        await f.network.reply(0, "旧回答")
        await oldWork?.value
        #expect(f.audio.spoken.isEmpty)
        #expect(f.coordinator.busy)
        await f.network.reply(1, "新回答")
        await f.coordinator.work?.value
        #expect(f.audio.spoken == ["新回答"])
        f.coordinator.cancel()
    }

    @Test func truncatedAnswerAnnouncesFailureAndReleasesAfterSpeech() async {
        let f = PhotoFixture()
        f.perform(.shortCapture)
        await f.network.waitForRequests(1)
        let work = f.coordinator.work
        await f.network.fail(0)
        await work?.value
        #expect(f.audio.spoken == [PhotoChatError.incompleteStream.localizedDescription])
        #expect(f.coordinator.busy)
        #expect(f.coordinator.isAnnouncing)
        f.audio.onFinished?()
        #expect(!f.coordinator.busy)
        #expect(!f.coordinator.isAnnouncing)
        #expect(f.state.events.last == "stop-audio")
    }

    @Test func losingInputBeforeReleaseDiscardsTheQuestion() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        await f.coordinator.work?.value
        f.coordinator.cancelUnreleasedQuestion()
        f.coordinator.setFeedbackEnabled(false)
        #expect(f.state.events.filter { $0 == "stop-audio" }.count == 1)
        f.coordinator.setFeedbackEnabled(true)
        f.perform(.stopRecording)
        #expect(!f.coordinator.busy)
        #expect(f.state.events.contains("cancel-mic"))
        #expect(await f.network.requests.isEmpty)
    }

    @Test func changedUploadPermissionOnlyAffectsTheNextQuestion() async {
        let f = PhotoFixture()
        f.perform(.startRecording)
        await f.coordinator.work?.value
        #expect(f.recognizer.onDeviceOnly == false)
        f.state.allowUpload = false
        f.perform(.stopRecording)
        await f.network.waitForRequests(1)
        #expect(await f.network.requests[0].configuration.uploadAllowed)
        await f.network.reply(0, "左边。")
        await f.coordinator.work?.value
        f.audio.onFinished?()
        f.perform(.startRecording)
        f.perform(.stopRecording)
        #expect(!f.coordinator.busy)
        #expect(f.state.events.filter { $0 == "record" }.count == 1)
        #expect(await f.network.requests.count == 1)
    }

    @Test func noConsentOrCredentialNeverCaptures() async {
        let f = PhotoFixture()
        f.state.allowUpload = false
        f.perform(.shortCapture)
        #expect(!f.coordinator.busy)
        f.perform(.startRecording)
        f.perform(.stopRecording)
        #expect(!f.coordinator.busy)
        f.state.allowUpload = true
        f.state.hasCredential = false
        f.perform(.shortCapture)
        #expect(!f.state.events.contains("capture"))
        #expect(!f.state.events.contains("record"))
        #expect(await f.network.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func onDeviceNeedsNeitherUploadPermissionNorKey(question: Bool) async {
        let f = PhotoFixture()
        f.state.onDevice = true
        f.state.allowUpload = false
        f.state.hasCredential = false
        if question {
            f.perform(.startRecording)
            await f.coordinator.work?.value
            f.perform(.stopRecording)
        } else {
            f.perform(.shortCapture)
        }
        await f.network.waitForRequests(1)
        let requests = await f.network.requests
        #expect(requests[0].key.isEmpty)
        if question { #expect(f.recognizer.onDeviceOnly == true) }
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }

    @Test(arguments: [false, true])
    func eachActionUsesItsSelectedProviderAndCredential(question: Bool) async {
        let name = "PhotoLifecycleTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("custom", forKey: PhotoChatProvider.selectionKey)
        defaults.set("qwen", forKey: IntelligenceFeature.description.selectionKey)
        defaults.set("deepseek", forKey: IntelligenceFeature.question.selectionKey)
        defaults.set(true, forKey: "photoDescription.uploadAllowed")
        var accounts: [String] = []
        let f = PhotoFixture { services in
            let configured = PhotoDescriptionServices(defaults: defaults) { account in
                accounts.append(account)
                return "test-\(account)"
            }
            services.configuration = configured.configuration
            services.credential = configured.credential
        }
        #expect(accounts.isEmpty)
        if question {
            f.perform(.startRecording)
            await f.coordinator.work?.value
            f.perform(.stopRecording)
        } else {
            f.perform(.shortCapture)
        }
        await f.network.waitForRequests(1)
        let request = await f.network.requests[0]
        let account = question ? "api-key.deepseek" : "api-key"
        #expect(accounts == [account])
        #expect(request.key == "test-\(account)")
        #expect(request.configuration.provider == (question ? .deepseek : .qwen))
        #expect(request.configuration.service == (question ? .deepseek : .qwen))
        #expect((request.question != nil) == question)
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }

    @Test(arguments: [false, true])
    func customRequestsUseOnlyTheSelectedOriginsKey(question: Bool) async {
        let name = "PhotoLifecycleTests.origin.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("custom", forKey: PhotoChatProvider.selectionKey)
        defaults.set("vision", forKey: PhotoChatProvider.customModelKey)
        defaults.set("https://FIRST.example:443/v1", forKey: PhotoChatProvider.customEndpointKey)
        defaults.set(true, forKey: "photoDescription.uploadAllowed")
        let account = "api-key.custom.first.example:443"
        var lookups: [String] = []
        let f = PhotoFixture { services in
            let live = PhotoDescriptionServices(defaults: defaults) { key in
                lookups.append(key)
                return key == account ? "test-only" : nil
            }
            services.configuration = { feature in
                let snapshot = try live.configuration(feature)
                defaults.set(
                    "https://second.example/v2",
                    forKey: PhotoChatProvider.customEndpointKey
                )
                return snapshot
            }
            services.credential = live.credential
        }
        if question {
            f.perform(.startRecording)
            await f.coordinator.work?.value
            f.perform(.stopRecording)
        } else {
            f.perform(.shortCapture)
        }
        await f.network.waitForRequests(1)
        let first = await f.network.requests[0]
        #expect(first.key == "test-only")
        #expect(first.configuration.service?.endpoint.host?.lowercased() == "first.example")
        await f.network.reply(0, "回答")
        await f.coordinator.work?.value
        f.coordinator.cancel()
        f.perform(question ? .startRecording : .shortCapture)
        await f.coordinator.work?.value
        #expect(await f.network.requests.count == 1)
        #expect(lookups == [account, "api-key.custom.second.example:443"])
    }

    @Test func changingPreferencesDuringRecordingAffectsOnlyTheNextRequest() async {
        let name = "PhotoLifecycleTests.snapshot.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("qwen", forKey: PhotoChatProvider.selectionKey)
        defaults.set(true, forKey: "photoDescription.uploadAllowed")
        defaults.set(true, forKey: PhotoImagePurpose.highResolutionKey)
        defaults.set(true, forKey: PhotoChatProvider.qwen.questionThinkingKey)
        let f = PhotoFixture { services in
            let configured = PhotoDescriptionServices(defaults: defaults) { "test-\($0)" }
            services.configuration = configured.configuration
            services.credential = configured.credential
        }
        f.perform(.startRecording)
        await f.coordinator.work?.value
        defaults.set("deepseek", forKey: PhotoChatProvider.selectionKey)
        defaults.set(false, forKey: PhotoImagePurpose.highResolutionKey)
        defaults.set(false, forKey: PhotoChatProvider.qwen.questionThinkingKey)
        f.perform(.stopRecording)
        await f.network.waitForRequests(1)
        let first = await f.network.requests[0]
        #expect(first.key == "test-api-key")
        #expect(first.configuration.service == .qwen)
        #expect(first.configuration.thinking)
        #expect(first.configuration.system == PhotoPrompts.questionSystem)
        #expect(f.state.capturedLongestSide == 1920)
        await f.network.reply(0, "回答")
        await f.coordinator.work?.value
        f.coordinator.cancel()

        f.perform(.startRecording)
        await f.coordinator.work?.value
        f.perform(.stopRecording)
        await f.network.waitForRequests(2)
        let second = await f.network.requests[1]
        #expect(second.key == "test-api-key.deepseek")
        #expect(second.configuration.service == .deepseek)
        #expect(!second.configuration.thinking)
        #expect(f.state.capturedLongestSide == 1280)
        await f.network.reply(1, "下一次回答")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }

    @Test(arguments: [false, true])
    func localOverrideWorksWhenOtherActionHasNoConsentOrKey(question: Bool) async {
        let name = "PhotoLifecycleTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("qwen", forKey: PhotoChatProvider.selectionKey)
        let localFeature: IntelligenceFeature = question ? .question : .description
        defaults.set("onDevice", forKey: localFeature.selectionKey)
        let f = PhotoFixture { services in
            let configured = PhotoDescriptionServices(defaults: defaults) { _ in
                Issue.record("On-device actions must not read a credential")
                return nil
            }
            services.configuration = configured.configuration
            services.credential = configured.credential
        }
        if question {
            f.perform(.startRecording)
            await f.coordinator.work?.value
            f.perform(.stopRecording)
        } else {
            f.perform(.shortCapture)
        }
        await f.network.waitForRequests(1)
        #expect(await f.network.requests[0].key.isEmpty)
        await f.network.reply(0, "门口。")
        await f.coordinator.work?.value
        f.coordinator.cancel()
    }

    @Test func missingSpeechPermissionNeverFallsBackToDefaultQuestion() async {
        let f = PhotoFixture()
        f.state.speechAuthorized = false
        f.perform(.startRecording)
        await f.coordinator.work?.value
        f.perform(.stopRecording)
        #expect(!f.state.events.contains("capture"))
        #expect(!f.state.events.contains("record"))
        #expect(await f.network.requests.isEmpty)
        #expect(!f.coordinator.busy)
    }
}
