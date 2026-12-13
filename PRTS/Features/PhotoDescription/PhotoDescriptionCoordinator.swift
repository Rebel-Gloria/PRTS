import Combine
import Foundation

/// Owns one interaction from press through answer playback. Generation checks keep
/// cancellation, delayed permission callbacks and stale network results from speaking.
@MainActor
final class PhotoDescriptionCoordinator: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var isAnnouncing = false
    @Published private(set) var message = ""
    /// Follows the speech language chosen in the app, which can differ from the system's.
    var localized: (String) -> String = { String(localized: String.LocalizationValue($0)) }
    private(set) var work: Task<Void, Never>?
    private var imageTask: Task<Data, Error>?
    private var generation = UUID()
    private var request: PhotoDescriptionRequest?
    private let recognizer: any PhotoRecognizing
    private let audio: any AnswerAudio
    private let services: PhotoDescriptionServices
    private var feedbackEnabled = true
    private var capturingQuestion = false
    private var recordingGeneration: UInt64 = 0

    func setFeedbackEnabled(_ enabled: Bool) {
        feedbackEnabled = enabled
        if !enabled && busy { cancel() }
    }

    convenience init() {
        self.init(
            recognizer: PhotoSpeechRecognizer(),
            audio: AnswerAudioOutput(),
            services: .init()
        )
    }

    init(
        recognizer: any PhotoRecognizing,
        audio: any AnswerAudio,
        services: PhotoDescriptionServices
    ) {
        self.recognizer = recognizer
        self.audio = audio
        self.services = services
        audio.onFinished = { [weak self] in self?.cancel() }
    }

    func perform(
        _ action: PhotoAction,
        capture: (CGFloat) throws -> Task<Data, Error>,
        silence: () -> Void
    ) -> Bool {
        if action == .stopRecording {
            stopRecording()
            return busy
        }
        guard feedbackEnabled, !busy else { return false }
        silence()
        generation = UUID()
        recordingGeneration = DevInteractionRecording.currentGeneration
        DevInteractionRecording.event(
            "interaction_started",
            details: ["feature": "photoDescription", "interactionID": generation.uuidString],
            generation: recordingGeneration
        )
        busy = true
        message = localized("photo.message.pressHint")
        let question = action == .startRecording
        guard let request = prepareService(for: question ? .question : .description) else {
            return false
        }
        if question && !services.speechAuthorized() {
            requestSpeechPermission()
            return false
        }
        self.request = request
        let purpose: PhotoImagePurpose = question ? .question : .description
        do {
            imageTask = try DevInteractionRecording.withContext(
                id: generation,
                generation: recordingGeneration
            ) {
                try capture(
                    purpose.longestSide(highResolution: request.configuration.highResolution)
                )
            }
        } catch {
            fail(error)
            return busy
        }
        if question {
            startRecording(onDeviceOnly: request.configuration.provider == .onDevice)
        } else {
            prepareSubmission(transcribe: false)
        }
        return busy
    }

    private func prepareService(for feature: IntelligenceFeature) -> PhotoDescriptionRequest? {
        do {
            let configuration = try services.configuration(feature)
            var key = ""
            if configuration.provider != .onDevice {
                guard configuration.uploadAllowed else {
                    cancel()
                    message = localized("photo.message.allowUpload")
                    return nil
                }
                guard let service = configuration.service else {
                    throw PhotoChatError.invalidService
                }
                guard let credential = try services.credential(service.keyAccount),
                    !credential.isEmpty
                else {
                    if service.provider == .chatGPT { throw ChatGPTError.signIn }
                    throw PhotoChatError.missingKey
                }
                key = credential
            }
            return PhotoDescriptionRequest(configuration: configuration, key: key)
        } catch {
            services.errors.record(error)
            cancel()
            message = error.localizedDescription
            return nil
        }
    }

    private func stopRecording() {
        guard capturingQuestion else { return }
        guard recognizer.endCapture() else {
            cancel()
            return
        }
        capturingQuestion = false
        work?.cancel()
        prepareSubmission(transcribe: true)
    }

    private func prepareSubmission(transcribe: Bool) {
        let id = generation
        DevInteractionRecording.withContext(id: id, generation: recordingGeneration) {
            work = Task { [weak self] in
                guard let self, self.generation == id else { return }
                do {
                    try await self.audio.cue(.submit)
                    guard self.generation == id else { return }
                    var question: String?
                    if transcribe {
                        self.message = self.localized("photo.message.recognizing")
                        question = try await self.recognizer.finish()
                        try Task.checkCancellation()
                        guard self.generation == id else { return }
                    }
                    self.submit(question: question)
                } catch {
                    if self.generation == id { self.fail(error) }
                }
            }
        }
    }

    /// A disappearing input control might never deliver the release event. Do not submit it.
    func cancelUnreleasedQuestion() {
        if capturingQuestion { cancel() }
    }

    func shutdown() async {
        let pendingWork = work
        let pendingImage = imageTask
        cancel()
        await pendingWork?.value
        _ = await pendingImage?.result
    }

    func cancel() {
        if busy {
            DevInteractionRecording.event(
                "interaction_ended",
                details: ["feature": "photoDescription", "interactionID": generation.uuidString],
                generation: recordingGeneration
            )
        }
        generation = UUID()
        work?.cancel()
        work = nil
        imageTask?.cancel()
        imageTask = nil
        recognizer.cancel()
        audio.stop()
        request = nil
        busy = false
        isAnnouncing = false
        capturingQuestion = false
        message = ""
    }

    private func requestSpeechPermission() {
        cancel()
        message = localized("photo.message.microphoneNeeded")
        let id = generation
        work = Task { [weak self] in
            let granted = await self?.services.requestSpeechPermission() ?? false
            guard let self, self.generation == id else { return }
            self.message = self.localized(
                granted ? "photo.message.microphoneGranted" : "photo.message.microphoneDenied"
            )
        }
    }

    private func startRecording(onDeviceOnly: Bool) {
        capturingQuestion = true
        let id = generation
        DevInteractionRecording.withContext(id: id, generation: recordingGeneration) {
            work = Task { [weak self] in
                guard let self, self.generation == id else { return }
                do {
                    try await self.audio.cue(.record)
                    guard self.generation == id else { return }
                    try await self.recognizer.start(onDeviceOnly: onDeviceOnly)
                    guard !Task.isCancelled, self.generation == id else { return }
                    self.message = self.localized("photo.message.speakNow")
                } catch {
                    guard !Task.isCancelled, self.generation == id else { return }
                    self.fail(error)
                }
            }
        }
    }

    private func submit(question: String?) {
        guard let imageTask, let request else { return }
        let id = generation
        let recordingGeneration = self.recordingGeneration
        let describe = services.describe
        self.request = nil
        message = localized("photo.message.describing")
        DevInteractionRecording.withContext(id: id, generation: recordingGeneration) {
            work = Task { [weak self] in
                do {
                    let jpeg = try await imageTask.value
                    try Task.checkCancellation()
                    let answer = try await describe(jpeg, question, request)
                    try Task.checkCancellation()
                    guard let self, self.generation == id else { return }
                    self.imageTask = nil
                    self.recognizer.cancel()
                    DevInteractionRecording.event(
                        "interaction_result",
                        details: [
                            "feature": "photoDescription", "interactionID": id.uuidString,
                            "question": question ?? "", "answer": answer,
                            "provider": request.configuration.provider.rawValue,
                        ],
                        generation: recordingGeneration
                    )
                    self.message = self.localized("photo.message.speaking")
                    try self.speak(answer)
                } catch {
                    guard let self, self.generation == id else { return }
                    self.fail(error)
                }
            }
        }
    }

    private func fail(_ error: Error) {
        DevInteractionRecording.failure(
            error,
            feature: "photoDescription",
            id: generation.uuidString,
            generation: recordingGeneration
        )
        cancel()
        guard !(error is CancellationError) else { return }
        services.errors.record(error)
        switch error as? PhotoChatError {
        case .incompleteStream?, .answerTooLong?: isAnnouncing = true
        default: break
        }
        message = error.localizedDescription
        if isAnnouncing {
            busy = true
            do {
                try speak(message)
            } catch {
                services.errors.record(error)
                audio.stop()
                busy = false
                isAnnouncing = false
            }
        }
    }

    private func speak(_ text: String) throws {
        try DevInteractionRecording.withContext(generation: recordingGeneration) {
            try audio.speak(text)
        }
    }
}
