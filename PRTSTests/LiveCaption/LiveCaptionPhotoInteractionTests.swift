import Foundation
import Testing

@testable import PRTS

@MainActor
private final class CaptionPhotoTestAnswerAudio: AnswerAudio {
    var onFinished: (() -> Void)?
    var cues: [AnswerCue] = []
    func cue(_ cue: AnswerCue) throws { cues.append(cue) }
    func speak(_ text: String) throws {}
    func stop() {}
}

@MainActor
private final class CaptionPhotoRecognizer: PhotoRecognizing {
    var starts = 0
    func start(onDeviceOnly: Bool) throws { starts += 1 }
    func endCapture() -> Bool { starts > 0 }
    func finish() async throws -> String { "谁走过来了？" }
    func cancel() {}
}

@MainActor
private final class CaptionPhotoFixture {
    var time: TimeInterval = 0
    var captures = 0
    var state = PhotoPressState()
    let audio = CaptionPhotoTestAnswerAudio()
    let recognizer = CaptionPhotoRecognizer()
    lazy var photo: PhotoDescriptionCoordinator = {
        var services = PhotoDescriptionServices()
        services.errors = .ignored
        services.configuration = { _ in
            PhotoDescriptionConfiguration(
                provider: .onDevice,
                service: nil,
                system: PhotoPrompts.system,
                thinking: false,
                uploadAllowed: false,
                highResolution: false
            )
        }
        services.speechAuthorized = { true }
        services.describe = { _, _, _ in "门口有人。" }
        return PhotoDescriptionCoordinator(
            recognizer: recognizer,
            audio: audio,
            services: services
        )
    }()

    func perform(_ actions: [PhotoPressState.Action]) {
        for action in actions {
            switch action {
            case .photo(let action):
                if !photo.perform(
                    action,
                    capture: { _ in
                        self.captures += 1
                        return Task { Data([1]) }
                    },
                    silence: {}
                ) {
                    state.cancel()
                }
            case .startCaptions, .stopCaptions: photo.cancel()
            }
        }
    }
}

@MainActor
struct LiveCaptionPhotoInteractionTests {
    @Test(arguments: [1, 2])
    func shortPressCueAndCaptureWaitForConfirmation(taps: Int) async {
        let fixture = CaptionPhotoFixture()
        for tap in 0..<taps {
            fixture.time = Double(tap) * 0.2
            fixture.perform(fixture.state.down(at: fixture.time, running: false))
            fixture.time += 0.1
            fixture.perform(fixture.state.up(at: fixture.time))
        }
        #expect(fixture.captures == 0)
        #expect(fixture.audio.cues.isEmpty)
        #expect(!fixture.photo.busy)
        #expect(fixture.photo.work == nil)
        fixture.time = Double(taps - 1) * 0.2 + 0.351
        fixture.perform(fixture.state.advance(to: fixture.time))
        await fixture.photo.work?.value
        #expect(fixture.captures == 1)
        #expect(fixture.audio.cues == [.submit])
        await fixture.photo.work?.value
        fixture.photo.cancel()
    }

    @Test func cancellingBeforeTheHoldThresholdDoesNotCaptureOrSubmit() {
        let fixture = CaptionPhotoFixture()
        fixture.perform(fixture.state.down(at: 0, running: false))
        fixture.state.cancel()
        fixture.perform(fixture.state.advance(to: 1))
        fixture.perform(fixture.state.up(at: 1))
        #expect(fixture.captures == 0)
        #expect(fixture.audio.cues.isEmpty)
        #expect(!fixture.photo.busy)
    }

    @Test func triplePressHasNoPhotoCueOrCapture() {
        let fixture = CaptionPhotoFixture()
        for tap in 0..<3 {
            fixture.time = Double(tap) * 0.2
            fixture.perform(fixture.state.down(at: fixture.time, running: false))
            fixture.time += 0.1
            fixture.perform(fixture.state.up(at: fixture.time))
        }
        #expect(fixture.captures == 0)
        #expect(fixture.audio.cues.isEmpty)
        #expect(fixture.photo.work == nil)
    }

    @Test func holdRecordsAtHalfSecondAndSubmitsOnRelease() async {
        let fixture = CaptionPhotoFixture()
        fixture.perform(fixture.state.down(at: 0, running: false))
        fixture.time = 0.5
        fixture.perform(fixture.state.advance(to: fixture.time))
        await fixture.photo.work?.value
        #expect(fixture.recognizer.starts == 1)
        #expect(fixture.captures == 1)
        #expect(fixture.audio.cues == [.record])
        fixture.time = 1
        fixture.perform(fixture.state.up(at: fixture.time))
        await fixture.photo.work?.value
        #expect(fixture.audio.cues == [.record, .submit])
        await fixture.photo.work?.value
        fixture.photo.cancel()
    }

    @Test func rejectedHoldDoesNotSubmitAnExistingPhotoAsAQuestion() async {
        let fixture = CaptionPhotoFixture()
        fixture.perform([.photo(.shortCapture)])
        fixture.time = 1
        fixture.perform(fixture.state.down(at: fixture.time, running: false))
        fixture.time = 1.5
        fixture.perform(fixture.state.advance(to: fixture.time))
        fixture.time = 2
        fixture.perform(fixture.state.up(at: fixture.time))
        await fixture.photo.work?.value
        #expect(fixture.recognizer.starts == 0)
        #expect(fixture.captures == 1)
        #expect(fixture.audio.cues == [.submit])
        await fixture.photo.work?.value
        fixture.photo.cancel()
    }
}
