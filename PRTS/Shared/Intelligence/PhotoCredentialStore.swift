import Foundation
import Security

nonisolated enum PhotoCredential {
    static func validated(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // CRLF is one Swift Character. Check the individual header bytes instead.
        guard !trimmed.isEmpty, !trimmed.utf8.contains(where: { $0 == 13 || $0 == 10 }) else {
            throw PhotoChatError.missingKey
        }
        return trimmed
    }
}

/// Device-only secret storage. Neither UserDefaults nor DIAG receives credentials.
nonisolated enum PhotoCredentialStore {
    private static let service = "com.jingxuan.PRTS.photo-description"
    /// Built-in accounts are stable; custom accounts are scoped to the request origin.
    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
        ]
    }

    /// A subscription request carries only a session identifier until transport starts.
    static func requestKey(account: String) throws -> String? {
        guard account == ChatGPTAccount.account else { return try read(account: account) }
        return try ChatGPTAccount.saved()?.id
    }

    static func read(account: String = "api-key") throws -> String? {
        var attributes = query(account)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
            let value = String(data: data, encoding: .utf8)
        else { throw StoreError(status: status) }
        return value
    }

    static func save(_ key: String, account: String = "api-key") throws {
        let trimmed = try PhotoCredential.validated(key)
        let values: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(
                query(account).merging(values, uniquingKeysWith: { _, new in new }) as CFDictionary,
                nil
            )
        }
        guard status == errSecSuccess else { throw StoreError(status: status) }
    }

    static func delete(account: String = "api-key") throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw StoreError(status: status)
        }
    }

    struct StoreError: LocalizedError, CustomNSError {
        let status: OSStatus
        static var errorDomain: String { NSOSStatusErrorDomain }
        var errorCode: Int { Int(status) }
        var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription!] }
        var errorDescription: String? {
            AppLocalization.interfaceString("photo.error.keychain", arguments: [Int(status)])
        }
    }
}
