import Foundation

@MainActor
protocol PerceptionSpeech: AnyObject {
    var voiceAnnouncementsEnabled: Bool { get }
    var isSpeakingPerception: Bool { get }
    func interfaceString(_ key: String) -> String
    func speakPerception(_ message: String)
    func speakPerception(_ chinese: String, english: String)
    func cancelPerceptionSpeech()
}

extension SpeechManager: PerceptionSpeech {
    func speakPerception(_ chinese: String, english: String) {
        speakPerception(
            (followSystemLanguageEnabled ? SpeechLanguage.fromSystemLanguage() : selectedLanguage)
                == .chinese ? chinese : english
        )
    }
}
