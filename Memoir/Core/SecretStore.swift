import Foundation
import Security
import Synchronization

/// Where secrets the user typed in are kept. A seam so tests never touch the keychain.
nonisolated protocol SecretStore: Sendable {
    func string(for account: String) -> String?
    /// An empty value removes the entry.
    func set(_ value: String, for account: String)
}

/// Generic passwords in the login keychain, under the app's bundle identifier.
nonisolated struct KeychainSecretStore: SecretStore {
    var service = Bundle.main.bundleIdentifier ?? "Memoir"

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func string(for account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func set(_ value: String, for account: String) {
        let query = query(account)
        guard !value.isEmpty else {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}

nonisolated final class InMemorySecretStore: SecretStore {
    private let values = Mutex<[String: String]>([:])

    func string(for account: String) -> String? {
        values.withLock { $0[account] }
    }

    func set(_ value: String, for account: String) {
        values.withLock { $0[account] = value.isEmpty ? nil : value }
    }
}
