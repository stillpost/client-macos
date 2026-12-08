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

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored vault bytes, or nil when absent or unreadable.
    static func read() -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Stores the vault bytes, replacing any previous item. Returns false
    /// when the Keychain refused (callers should fall back to the file).
    @discardableResult
    static func write(_ data: Data) -> Bool {
        SecItemDelete(baseQuery() as CFDictionary)
        var add = baseQuery()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(baseQuery() as CFDictionary)
    }
}
