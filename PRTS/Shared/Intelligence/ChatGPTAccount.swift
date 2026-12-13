import Foundation

nonisolated enum ChatGPTError: LocalizedError {
    case signIn, authorization, unavailable

    var errorDescription: String? {
        switch self {
        case .signIn: AppLocalization.interfaceString("chatGPT.signInRequired")
        case .authorization: AppLocalization.interfaceString("chatGPT.failed")
        case .unavailable: AppLocalization.interfaceString("chatGPT.unavailable")
        }
    }
}

nonisolated enum ChatGPTModel: String, CaseIterable {
    case luna, sol, astra
    static let selectionKey = "chatGPT.family"

    var minimum: String {
        switch self {
        case .luna: "gpt-6-luna"
        case .sol: "gpt-6.2-sol"
        case .astra: "gpt-6.3-astra"
        }
    }

    static func current(_ defaults: UserDefaults) -> Self {
        defaults.string(forKey: selectionKey).flatMap(Self.init(rawValue:)) ?? .sol
    }

    func latest(_ defaults: UserDefaults) -> String {
        let cached = defaults.string(forKey: "chatGPT.latest." + rawValue)
        return newest(in: [cached].compactMap { $0 }) ?? minimum
    }

    // Only canonical release slugs qualify. Exclude snapshots, previews and older versions.
    func newest(in slugs: [String]) -> String? {
        slugs.filter { slug in
            let parts = slug.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "gpt", parts[2] == rawValue else { return false }
            let version = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            return version.count <= 2
                && version.allSatisfy { Int($0).map(String.init) == String($0) }
                && slug.compare(minimum, options: .numeric) != .orderedAscending
        }.max { $0.compare($1, options: .numeric) == .orderedAscending }
    }
}

@MainActor
final class ChatGPTAccount {
    static let shared = ChatGPTAccount()
    nonisolated static let account = "chatGPT.session"
    nonisolated static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    static let resource = "https://api.openai.com/v1"
    static let clientKey = "chatGPT.client"
    private var refresh: Task<Session, Error>?

    nonisolated struct Session: Codable {
        let id: String
        let client: String
        let subject: String
        let access: String
        let refresh: String
        let expires: Date
        let scope: String
        var models: [String]
    }

    struct Grant: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Int
        let scope: String?
        let id_token: String?

        func session(client: String, subject: String, previous: Session? = nil) throws -> Session {
            guard let scope = scope ?? previous?.scope,
                Set(scope.split(separator: " ")).isSuperset(of: [
                    "resource.invoke", "chatgpt.tokens.use.direct",
                ]),
                let refresh = refresh_token ?? previous?.refresh, !refresh.isEmpty,
                !access_token.isEmpty, expires_in > 0
            else { throw ChatGPTError.authorization }
            return Session(
                id: previous?.id ?? UUID().uuidString,
                client: client,
                subject: subject,
                access: access_token,
                refresh: refresh,
                expires: Date().addingTimeInterval(Double(expires_in)),
                scope: scope,
                models: previous?.models ?? []
            )
        }
    }

    nonisolated static func saved() throws -> Session? {
        guard let value = try PhotoCredentialStore.read(account: account) else { return nil }
        return try JSONDecoder().decode(Session.self, from: Data(value.utf8))
    }

    private func save(_ session: Session) throws {
        let data = try JSONEncoder().encode(session)
        try PhotoCredentialStore.save(String(decoding: data, as: UTF8.self), account: Self.account)
    }

    static func data(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(
            configuration: configuration,
            delegate: PhotoChatClient(),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ChatGPTError.authorization
        }
        return data
    }

    static func post(_ path: String, fields: [String: String]) async throws -> Data {
        var request = URLRequest(
            url: URL(string: "https://auth.openai.com/api/accounts/oauth/" + path)!
        )
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            .data(using: .utf8)
        return try await data(request)
    }

    static func grant(client: String, fields: [String: String]) async throws -> Grant {
        let body = fields.merging(["client_id": client, "resource": resource]) { $1 }
        let payload = try await post("token", fields: body)
        return try JSONDecoder().decode(Grant.self, from: payload)
    }

    private func current(_ id: String) async throws -> Session {
        guard let session = try Self.saved(), session.id == id else { throw ChatGPTError.signIn }
        if session.expires.timeIntervalSinceNow > 60 { return session }
        if let refresh { return try await refresh.value }
        let task = Task {
            let grant = try await Self.grant(
                client: session.client,
                fields: [
                    "grant_type": "refresh_token", "refresh_token": session.refresh,
                ]
            )
            try Task.checkCancellation()
            let updated = try grant.session(
                client: session.client,
                subject: session.subject,
                previous: session
            )
            try save(updated)
            return updated
        }
        refresh = task
        defer { refresh = nil }
        return try await task.value
    }

    func token(for id: String, model: String) async throws -> String {
        let session = try await current(id)
        guard session.models.contains(model) else { throw ChatGPTError.unavailable }
        return session.access
    }

    func loadModels(_ session: Session, newLogin: Bool = false) async throws -> Session {
        struct Catalog: Decodable {
            struct Model: Decodable {
                let slug: String
                let visibility: String
            }
            let models: [Model]
        }
        let active = newLogin ? session : try await current(session.id)
        var request = URLRequest(url: URL(string: Self.resource + "/models")!)
        request.setValue("Bearer " + active.access, forHTTPHeaderField: "Authorization")
        let data = try await Self.data(request)
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        let visible = catalog.models.filter { $0.visibility == "list" }.map(\.slug)
        try Task.checkCancellation()
        var updated = active
        if !newLogin {
            guard let saved = try Self.saved(), saved.id == session.id else {
                throw ChatGPTError.signIn
            }
            updated = saved
        }
        updated.models = ChatGPTModel.allCases.compactMap { family in
            guard let slug = family.newest(in: visible),
                slug.compare(family.latest(.standard), options: .numeric) != .orderedAscending
            else { return nil }
            UserDefaults.standard.set(slug, forKey: "chatGPT.latest." + family.rawValue)
            return slug
        }
        try save(updated)
        UserDefaults.standard.set(updated.client, forKey: Self.clientKey)
        return updated
    }

    func signOut() async throws {
        guard let session = try Self.saved() else { return }
        refresh?.cancel()
        try PhotoCredentialStore.delete(account: Self.account)
        _ = try await Self.post(
            "revoke",
            fields: [
                "client_id": session.client, "token": session.refresh,
                "token_type_hint": "refresh_token",
            ]
        )
    }
}
