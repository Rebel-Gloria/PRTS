import Foundation
import LocalVLM
import os

nonisolated enum TextReadingBackend {
    /// First question: looks at the photo (the slow part, about 1.3 s) and says what the text is on.
    /// The budget only fits one word. A longer answer is judged by what arrived, because this
    /// step only labels the text and must not fail the reader that copies it.
    static func surface(of jpeg: Data, maxTokens: Int = 8) async throws -> TextReadingAnswer.Surface
    {
        let received = OSAllocatedUnfairLock(initialState: "")
        do {
            return TextReadingAnswer.Surface(
                answer: try await PhotoLocalModel.describe(
                    jpeg: jpeg,
                    prompt: TextReadingPrompt.surfaceQuestion,
                    system: TextReadingPrompt.system,
                    maxTokens: maxTokens,
                    onText: { piece in received.withLock { $0 += piece } }
                )
            )
        } catch LocalVLM.Failure.outputLimit {
            return TextReadingAnswer.Surface(answer: received.withLock { $0 })
        }
    }

    /// Second question about the photo `surface(of:)` just looked at; the copy streams into `onText`.
    static func copy(onText: @escaping @Sendable (String) -> Void) async throws -> String {
        try await PhotoLocalModel.ask(
            TextReadingPrompt.copyQuestion,
            maxTokens: TextReadingPrompt.maxTokens,
            onText: onText
        )
    }

    /// The cloud provider chosen for text reading: one request says what the text is on and copies it.
    static func remote(jpeg: Data, key: String, service: PhotoChatService) async throws -> (
        TextReadingAnswer.Surface, String
    ) {
        try parseRemoteAnswer(
            try await PhotoChatClient().describe(
                jpeg: jpeg,
                text: TextReadingPrompt.remotePrompt,
                key: key,
                service: service,
                system: TextReadingPrompt.remoteSystem
            )
        )
    }

    static func parseRemoteAnswer(
        _ response: String
    ) throws -> (TextReadingAnswer.Surface, String) {
        var copy = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.hasPrefix("<think>") {
            guard let end = copy.range(of: "</think>") else {
                throw PhotoChatError.malformedStream
            }
            copy = String(copy[end.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !copy.isEmpty else { throw PhotoChatError.malformedStream }
        }
        if copy == TextReadingPrompt.none || copy == TextReadingPrompt.none + "。" {
            return (.object, "")
        }
        let line = copy.prefix { !$0.isNewline }
        let heading = line.trimmingCharacters(in: .whitespaces)
        guard let surface = TextReadingAnswer.Surface(rawValue: heading) else {
            return (.object, copy)
        }
        return (surface, String(copy.dropFirst(line.count)))
    }
}
