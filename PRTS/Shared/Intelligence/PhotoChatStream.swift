import Foundation

/// Use the requested protocol throughout the stream. A partial response is never spoken.
nonisolated struct PhotoChatStream {
    let responses: Bool

    init(responses: Bool = false) { self.responses = responses }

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
            guard !responses else { throw PhotoChatError.incompleteStream }
            completed = true
            return
        }
        guard let data = payload.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["error"] == nil
        else { throw PhotoChatError.malformedStream }
        if responses {
            try receiveResponse(object)
            return
        }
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

    /// Speech starts after completion. Read the authoritative final message once, ignoring
    /// intermediate deltas, reasoning items and tool output.
    private mutating func receiveResponse(_ event: [String: Any]) throws {
        guard let type = event["type"] as? String else { throw PhotoChatError.malformedStream }
        switch type {
        case "response.incomplete":
            let response = event["response"] as? [String: Any]
            let details = response?["incomplete_details"] as? [String: Any]
            if details?["reason"] as? String == "max_output_tokens" {
                throw PhotoChatError.answerTooLong
            }
            throw PhotoChatError.incompleteStream
        case "error", "response.failed", "response.cancelled":
            throw PhotoChatError.incompleteStream
        case "response.completed":
            guard let response = event["response"] as? [String: Any],
                response["status"] as? String == "completed",
                let output = response["output"] as? [[String: Any]]
            else { throw PhotoChatError.malformedStream }
            for item in output
            where item["type"] as? String == "message"
                && item["role"] as? String == "assistant"
                && item["phase"] as? String != "commentary"
            {
                guard item["status"] as? String == "completed",
                    let content = item["content"] as? [[String: Any]]
                else { throw PhotoChatError.incompleteStream }
                for part in content {
                    guard part["type"] as? String == "output_text",
                        let text = part["text"] as? String
                    else { throw PhotoChatError.incompleteStream }
                    answer += text
                }
            }
            guard answer.utf8.count <= 65_536 else { throw PhotoChatError.responseTooLarge }
            completed = true
        default: break
        }
    }
}
