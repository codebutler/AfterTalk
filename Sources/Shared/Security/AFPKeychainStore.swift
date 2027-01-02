// AFPKeychainStore.swift
// Shared
//
// Shared Keychain credential store for AFP servers.
// Uses the macOS Data Protection Keychain with the process's shared
// `keychain-access-groups` entitlement when available (required so the
// sandboxed AfterTalkFS extension can read passwords saved by the host app),
// with fallback to the default keychain for unsigned builds or CLI-added items.

#if os(macOS)
import Foundation
public import Security

/// Saves and reads the passwords of servers and volumes in the macOS Keychain.
public enum AFPKeychainStore {
    public static let serviceName = "com.codebutler.aftertalk.afp"
    public static let volumePasswordServiceName = "com.codebutler.aftertalk.afp.volume"

    public static func accountKey(serverKey: String, username: String) -> String {
        "\(username)@\(serverKey)"
    }

    public static func volumeAccountKey(serverKey: String, volumeName: String) -> String {
        "\(volumeName)@\(serverKey)"
    }

    /// Resolve the first `keychain-access-groups` entitlement embedded in the
    /// current process's code signature (already expanded with Team/App prefix).
    public static func sharedAccessGroup() -> String? {
        var code: SecCode?
        guard unsafe SecCodeCopySelf([], &code) == errSecSuccess, let selfCode = code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard unsafe SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
              let selfStaticCode = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard unsafe SecCodeCopySigningInformation(selfStaticCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements["keychain-access-groups"] as? [String],
              let first = groups.first, !first.isEmpty else {
            return nil
        }
        return first
    }

    @discardableResult
    public static func savePassword(_ password: String, serverKey: String, username: String) -> OSStatus {
        guard !username.isEmpty else { return errSecParam }
        let account = accountKey(serverKey: serverKey, username: username)
        let data = Data(password.utf8)

        // Remove any existing copy in either keychain before adding
        deletePassword(serverKey: serverKey, username: username)

        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            let status = SecItemAdd(dpQuery as CFDictionary, nil)
            if status == errSecSuccess {
                return status
            }
            if status != errSecMissingEntitlement {
                return status
            }
        }

        // Fallback for unsigned/unentitled processes
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        return SecItemAdd(legacyQuery as CFDictionary, nil)
    }

    public static func loadPassword(serverKey: String, username: String) -> String? {
        guard !username.isEmpty else { return nil }
        let account = accountKey(serverKey: serverKey, username: username)

        // 1. Prefer Data Protection Keychain with shared access group
        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: CFTypeRef?
            let status = unsafe SecItemCopyMatching(dpQuery as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                return String(data: data, encoding: .utf8)
            }
        }

        // 2. Fall back to default/login keychain (e.g. CLI `security add-generic-password`)
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = unsafe SecItemCopyMatching(legacyQuery as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public static func deletePassword(serverKey: String, username: String) {
        guard !username.isEmpty else { return }
        let account = accountKey(serverKey: serverKey, username: username)

        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true
            ]
            SecItemDelete(dpQuery as CFDictionary)
        }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(legacyQuery as CFDictionary)
    }

    // MARK: - Volume Passwords (for password-protected AFP volumes)

    @discardableResult
    public static func saveVolumePassword(_ password: String, serverKey: String, volumeName: String) -> OSStatus {
        guard !volumeName.isEmpty else { return errSecParam }
        let account = volumeAccountKey(serverKey: serverKey, volumeName: volumeName)
        let data = Data(password.utf8)

        deleteVolumePassword(serverKey: serverKey, volumeName: volumeName)

        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: volumePasswordServiceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            let status = SecItemAdd(dpQuery as CFDictionary, nil)
            if status == errSecSuccess || status != errSecMissingEntitlement {
                return status
            }
        }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: volumePasswordServiceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        return SecItemAdd(legacyQuery as CFDictionary, nil)
    }

    public static func loadVolumePassword(serverKey: String, volumeName: String) -> String? {
        guard !volumeName.isEmpty else { return nil }
        let account = volumeAccountKey(serverKey: serverKey, volumeName: volumeName)

        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: volumePasswordServiceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: CFTypeRef?
            let status = unsafe SecItemCopyMatching(dpQuery as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                return String(data: data, encoding: .utf8)
            }
        }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: volumePasswordServiceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = unsafe SecItemCopyMatching(legacyQuery as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public static func deleteVolumePassword(serverKey: String, volumeName: String) {
        guard !volumeName.isEmpty else { return }
        let account = volumeAccountKey(serverKey: serverKey, volumeName: volumeName)

        if let accessGroup = sharedAccessGroup() {
            let dpQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: volumePasswordServiceName,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: accessGroup,
                kSecUseDataProtectionKeychain as String: true
            ]
            SecItemDelete(dpQuery as CFDictionary)
        }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: volumePasswordServiceName,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(legacyQuery as CFDictionary)
    }
}
#endif
