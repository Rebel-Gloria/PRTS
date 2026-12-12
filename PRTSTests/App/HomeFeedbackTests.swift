import Testing

@testable import PRTS

@MainActor
struct HomeFeedbackTests {
    @Test func cameraAndGuidanceFollowTheirOwnPauseConditions() {
        for mask in 0..<256 {
            func flag(_ bit: Int) -> Bool { mask & (1 << bit) != 0 }
            let home = HomeFeedback(
                enabled: !flag(0),
                settingsVisible: flag(1),
                lowVision: flag(2),
                photoBusy: flag(3),
                reading: flag(4),
                holdingStop: flag(5),
                captioning: flag(6)
            )
            let output = home.guidance.applyingCameraPause(flag(7))
            let paused = flag(0) || flag(1) || flag(2) || flag(3) || flag(4)
            let haptics = !paused && !flag(5) && !flag(7)
            #expect(home.announcesCameraChanges == (!paused && !flag(6)))
            #expect(output.hapticsEnabled == haptics)
            #expect((output == .full) == (haptics && !flag(6)))
            #expect((output == .settings) == flag(1))
        }
    }

    @Test func settingsKeepSpeechOwnershipAcrossPolls() {
        let speech = TestPerceptionSpeech()
        let coordinator = FeedbackCoordinator()
        for mode in [GuidanceOutput.settings, .settings, .hapticsOnly, .paused] {
            coordinator.update(SharedSnapshot(), output: mode, speech: speech) {
                Issue.record("An empty scene cannot trigger a vibration")
            }
        }
        #expect(speech.cancellations == 2)
        #expect(speech.messages.isEmpty)
    }
}

@MainActor
final class TestPerceptionSpeech: PerceptionSpeech {
    let voiceAnnouncementsEnabled = true
    let isSpeakingPerception = false
    var messages: [String] = []
    var cancellations = 0

    func interfaceString(_ key: String) -> String { key }
    func speakPerception(_ message: String) { messages.append(message) }
    func speakPerception(_ chinese: String, english: String) { messages.append(chinese) }
    func cancelPerceptionSpeech() { cancellations += 1 }
}
