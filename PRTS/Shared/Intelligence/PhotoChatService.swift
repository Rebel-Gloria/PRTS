import Foundation

nonisolated struct PhotoChatService: Equatable, Sendable {
    let endpoint: URL
    let keyAccount: String
    var model: String
    let provider: PhotoChatProvider

    func accessToken(_ key: String) async throws -> String {
        guard provider == .chatGPT else { return key }
        guard endpoint == ChatGPTAccount.endpoint else { throw PhotoChatError.invalidService }
        return try await ChatGPTAccount.shared.token(for: key, model: model)
    }

    // Qwen's Responses video input does not accept our array of JPEG frames.
    static let qwenVideoEndpoint = URL(
        string: "https://maas.qianwenaiapi.com/compatible-mode/v1/chat/completions"
    )!

    static let qwen = PhotoChatService(
        endpoint: URL(
            string: "https://maas.qianwenaiapi.com/compatible-mode/v1/responses"
        )!,
        keyAccount: "api-key",
        model: "qwen3.8-flash",
        provider: .qwen
    )
    /// More accurate on video but less responsive (docs/validation.md). It reasons by default,
    /// which takes about 13 s per caption, so requests must keep sending the thinking switch.
    static let qwenOmni = PhotoChatService(
        endpoint: qwen.endpoint,
        keyAccount: qwen.keyAccount,
        model: "qwen3.8-omni-flash",
        provider: .qwen
    )
    static let deepseek = PhotoChatService(
        endpoint: URL(string: "https://api.deepseek.com/responses")!,
        keyAccount: "api-key.deepseek",
        model: "deepseek-flash",
        provider: .deepseek
    )

    /// Custom credentials belong to an HTTPS origin, not a model or API path.
    static func customKeyAccount(for endpoint: URL) -> String? {
        guard endpoint.scheme?.lowercased() == "https", let host = endpoint.host, !host.isEmpty
        else { return nil }
        return "api-key.custom.\(host.lowercased()):\(endpoint.port ?? 443)"
    }

    /// Accepts a base URL ("https://host/v1") or a full Chat Completions or Responses URL. HTTPS only:
    /// the request carries the API key and a camera image.
    static func chatURL(from text: String) -> URL? {
        guard
            var parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if !path.hasSuffix("/chat/completions") && !path.hasSuffix("/responses") {
            path += "/chat/completions"
        }
        parts.path = path
        return parts.url
    }
}
