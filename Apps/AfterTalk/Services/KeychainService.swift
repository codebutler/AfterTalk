// KeychainService.swift
// AfterTalk
//
// Secure Keychain storage for AFP server credentials (shared with AfterTalkFS)

import Foundation
import Security

enum KeychainService {
    static let serviceName = "com.codebutler.aftertalk.afp"

    static func accountKey(serverKey: String, username: String) -> String {
        "\(username)@\(serverKey)"
    }

    static func savePassword(_ password: String, serverKey: String, username: String) {
        guard !username.isEmpty else { return }
        let account = accountKey(serverKey: serverKey, username: username)
        let data = Data(password.utf8)

        // Delete existing item first to avoid errSecDuplicateItem
        deletePassword(serverKey: serverKey, username: username)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func loadPassword(serverKey: String, username: String) -> String? {
        guard !username.isEmpty else { return nil }
        let account = accountKey(serverKey: serverKey, username: username)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func deletePassword(serverKey: String, username: String) {
        guard !username.isEmpty else { return }
        let account = accountKey(serverKey: serverKey, username: username)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
