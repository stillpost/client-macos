//! Keychain-backed vault storage. The vault holds root and signing seeds —
//! the account itself — so it belongs in the Keychain (Secure Enclave-backed
//! where available), not in a JSON file. Storage format is unchanged: the
//! same Codable JSON bytes, just at rest inside the Keychain instead of a
//! file with `.completeFileProtection`.

import Foundation
import Security

enum KeychainVault {
    static let service = "dev.stillpost.vault"
    static let account = "vault"

    /// The outcome of a read. "Not found" and "refused" MUST stay distinct:
    /// treating a refusal as an empty vault is how a rebuild with a new
    /// signature once overwrote a real account.
    enum ReadResult {
        case data(Data)
        case notFound
        case refused(OSStatus)
    }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored vault bytes, or why there are none.
    static func read() -> ReadResult {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecSuccess {
            if let data = out as? Data { return .data(data) }
            return .notFound
        }
        if status == errSecItemNotFound { return .notFound }
        return .refused(status)
    }

    /// Stores the vault bytes. Updates the existing item in place so its
    /// access control (which names the creating app) is kept; adds only when
    /// no item exists. Returns false when the Keychain refused.
    @discardableResult
    static func write(_ data: Data) -> Bool {
        let attrs: [String: Any] = [kSecValueData as String: data]
        let updated = SecItemUpdate(baseQuery() as CFDictionary, attrs as CFDictionary)
        if updated == errSecSuccess { return true }
        if updated != errSecItemNotFound { return false }
        var add = baseQuery()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(baseQuery() as CFDictionary)
    }
}
