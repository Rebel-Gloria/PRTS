import Foundation

/// Single-image requests and the separate Qwen frame-sequence format.
nonisolated enum PhotoChatProtocol {
    static func usesResponses(_ endpoint: URL?) -> Bool {
        endpoint?.lastPathComponent == "responses"
    }

    static func request(
        jpeg: Data,
        text: String,
        key: String,
        service: PhotoChatService = .qwen,
        system: String?,
        thinking: Bool = false,
        maxTokens: Int? = nil
    ) throws -> URLRequest {
        guard !jpeg.isEmpty else { throw PhotoChatError.emptyInput }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PhotoChatError.emptyInput
        }
        var body: [String: Any] = ["model": service.model, "stream": true]
        if usesResponses(service.endpoint) {
            return try responses(
                images: [jpeg],
                text: text,
                key: key,
                service: service,
                system: system,
                thinking: thinking,
                maxTokens: maxTokens
            )
        } else {
            let content: [[String: Any]] = [
                ["type": "text", "text": text],
                ["type": "image_url", "image_url": ["url": dataURL(jpeg)]],
            ]
            body["messages"] = messages(system: system, content: content)
            if let maxTokens { body["max_tokens"] = maxTokens }
        }
        return try request(endpoint: service.endpoint, key: key, body: body)
    }

    private static func responses(
        images: [Data],
        text: String,
        key: String,
        service: PhotoChatService,
        system: String?,
        thinking: Bool,
        maxTokens: Int?
    ) throws -> URLRequest {
        let content =
            [["type": "input_text", "text": text]]
            + images.map { ["type": "input_image", "image_url": dataURL($0)] }
        var body: [String: Any] = [
            "model": service.model, "stream": true,
            "input": [["role": "user", "content": content] as [String: Any]],
        ]
        if let system, !system.isEmpty { body["instructions"] = system }
        // DeepSeek is stateless and does not support the store parameter.
        if service.provider != .deepseek { body["store"] = false }
        if service.provider == .chatGPT {
            // The subscription counts reasoning against output limits. Keep the caption
            // length in the prompt and the existing speech filter.
            body["reasoning"] = ["effort": "low"]
        } else {
            if let maxTokens { body["max_output_tokens"] = maxTokens }
            if service.provider != .custom {
                body["reasoning"] = ["effort": thinking ? "high" : "none"]
            }
        }
        return try request(endpoint: service.endpoint, key: key, body: body)
    }

    static func videoRequest(
        frames: [Data],
        text: String,
        key: String,
        service: PhotoChatService,
        system: String,
        maxTokens: Int
    ) throws -> URLRequest {
        if service.provider == .chatGPT {
            guard !frames.isEmpty else { throw PhotoChatError.emptyInput }
            return try responses(
                images: frames,
                text: "以下图片是按时间顺序排列的三秒视频帧。\n" + text,
                key: key,
                service: service,
                system: system,
                thinking: false,
                maxTokens: nil
            )
        }
        guard service.provider == .qwen else { throw PhotoChatError.invalidService }
        let content: [[String: Any]] = [
            ["type": "video", "video": frames.map(dataURL)],
            ["type": "text", "text": text],
        ]
        return try request(
            endpoint: PhotoChatService.qwenVideoEndpoint,
            key: key,
            body: [
                "model": service.model, "stream": true, "enable_thinking": false,
                "max_tokens": maxTokens, "messages": messages(system: system, content: content),
            ]
        )
    }

    private static func messages(system: String?, content: [[String: Any]]) -> [[String: Any]] {
        var messages: [[String: Any]] = []
        if let system, !system.isEmpty { messages.append(["role": "system", "content": system]) }
        messages.append(["role": "user", "content": content])
        return messages
    }

    private static func dataURL(_ jpeg: Data) -> String {
        "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }

    private static func request(endpoint: URL, key: String, body: [String: Any]) throws
        -> URLRequest
    {
        let credential = try PhotoCredential.validated(key)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}
