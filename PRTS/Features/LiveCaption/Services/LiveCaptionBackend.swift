import Foundation

nonisolated enum LiveCaptionBackend {
    static func captionOpening(
        jpeg: Data,
        key: String,
        service: PhotoChatService? = PhotoChatProvider.qwen.service()
    ) async throws -> String {
        try await PhotoChatClient().describe(
            jpeg: jpeg,
            text: SceneDescriptionPrompt.request,
            key: key,
            service: service,
            system: LiveCaptionPrompts.opening,
            maxTokens: 40
        )
    }

    static func caption(
        video: [Data],
        previous: String?,
        key: String,
        service: PhotoChatService? = PhotoChatProvider.qwen.service()
    ) async throws -> String {
        guard let service else { throw PhotoChatError.invalidService }
        let key = try await service.accessToken(key)
        return try await PhotoChatClient().send(
            request(video: video, previous: previous, key: key, service: service)
        )
    }

    static func request(
        video: [Data],
        previous: String?,
        key: String,
        service: PhotoChatService?
    ) throws -> URLRequest {
        guard let service else { throw PhotoChatError.invalidService }
        let text = "上一句：\(previous ?? "无")"
        return try PhotoChatProtocol.videoRequest(
            frames: video,
            text: text,
            key: key,
            service: service,
            system: LiveCaptionPrompts.system,
            maxTokens: 24
        )
    }
}
