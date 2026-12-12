import Foundation

/// Incremental SSE framing. Only answer delta.content is eligible for speech;
/// reasoning_content and auxiliary events never enter the answer.
nonisolated struct PhotoChatStream {
    private var eventLines: [String] = []
    private var eventBytes = 0
    private(set) var answer = ""
    private(set) var completed = false
    private var finishedChoice = false

    mutating func receive(line: String) throws {
        guard !completed else { return }
        if line.isEmpty {
            try flush()
            return
        }
        guard line.hasPrefix("data:") else { return }
        var value = String(line.dropFirst(5))
        if value.first == " " { value.removeFirst() }
        eventBytes += value.utf8.count
        guard eventBytes <= 262_144 else { throw PhotoChatError.responseTooLarge }
        eventLines.append(value)
    }

    mutating func finish() throws -> String {
        try flush()
        guard completed || finishedChoice else { throw PhotoChatError.incompleteStream }
        let result = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw PhotoChatError.emptyAnswer }
        return result
    }

    private mutating func flush() throws {
        guard !eventLines.isEmpty else { return }
        let payload = eventLines.joined(separator: "\n")
        eventLines.removeAll(keepingCapacity: true)
        eventBytes = 0
        if payload == "[DONE]" {
            completed = true
            return
        }
        guard let data = payload.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["error"] == nil
        else { throw PhotoChatError.malformedStream }
        guard let choices = object["choices"] as? [[String: Any]] else {
            throw PhotoChatError.malformedStream
        }
        // Some services omit indices. Only the first entry can stand in for choice zero.
        let primary = try choices.first { choice in
            guard let value = choice["index"] else { return false }
            // An invalid index can hide a truncation marker before [DONE].
            guard let index = value as? Int, index >= 0,
                CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID()
            else { throw PhotoChatError.malformedStream }
            return index == 0
        }
        let unindexed = choices.first.flatMap { $0["index"] == nil ? $0 : nil }
        guard let choice = primary ?? unindexed else { return }
        if let delta = choice["delta"] as? [String: Any], let text = delta["content"] as? String {
            answer += text
            guard answer.utf8.count <= 65_536 else { throw PhotoChatError.responseTooLarge }
        }
        if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
            switch reason {
            case "length": throw PhotoChatError.answerTooLong
            case "content_filter", "error": throw PhotoChatError.incompleteStream
            default: finishedChoice = true
            }
        }
    }
}
