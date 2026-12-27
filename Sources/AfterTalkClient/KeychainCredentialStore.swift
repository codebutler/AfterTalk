// KeychainCredentialStore.swift
// AfterTalkClient
//
// Keychain-backed storage for saved server and volume passwords.
//
// Saved credentials used to live in plaintext inside servers.json in
// Application Support, readable by any process running as the user. They now
// live in the login keychain; servers.json keeps only the non-secret parts of a
// connection.

#if canImport(Security)
public import Foundation
import Security
#else
import Foundation
#endif

/// Where a saved server's secrets are kept.
///
/// A protocol so the storage can be swapped for a test double: exercising the
/// migration from plaintext should not write to, or depend on, the developer's
/// real login keychain.
public protocol CredentialStoring: Sendable {
    func set(_ password: String, serverKey: String, kind: CredentialKind) throws
    func get(serverKey: String, kind: CredentialKind) -> String
    func removeAll(serverKey: String) throws
}

#if canImport(Security)

/// Errors from the credential store, carrying the underlying OSStatus so a
/// failure can be reported rather than silently swallowed.
public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String?
            return message ?? "Keychain error \(status)"
        }
    }
}

/// Which secret of a saved server is being stored.
#endif

/// Which secret of a saved server is being stored.
public enum CredentialKind: String, Sendable, CaseIterable {
    case loginPassword = "login"
    case volumePassword = "volume"
}

#if canImport(Security)

/// Reads and writes saved passwords in the login keychain.
///
/// Items are generic passwords keyed by the saved server's stable key plus the
/// kind of secret, so a server's login password and a volume password never
/// collide.
public enum KeychainCredentialStore {
    private static let service = "com.codebutler.aftertalk.gui"

    private static func account(serverKey: String, kind: CredentialKind) -> String {
        "\(serverKey)#\(kind.rawValue)"
    }

    private static func baseQuery(serverKey: String, kind: CredentialKind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(serverKey: serverKey, kind: kind),
        ]
    }

    /// Stores a password, replacing any existing one.
    ///
    /// An empty password means "no secret", which is stored as removal rather
    /// than as an empty keychain item.
    public static func set(_ password: String, serverKey: String, kind: CredentialKind) throws {
        guard !password.isEmpty else {
            try remove(serverKey: serverKey, kind: kind)
            return
        }

        let query = baseQuery(serverKey: serverKey, kind: kind)
        let secret = Data(password.utf8)

        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: secret] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = secret
        // The GUI reads credentials at connect time, which can happen while the
        // screen is locked if a session reconnects, so unlock-only access is
        // too strict; first-unlock is the usual choice for app secrets.
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    /// Returns the stored password, or an empty string if none is stored.
    public static func get(serverKey: String, kind: CredentialKind) -> String {
        var query = baseQuery(serverKey: serverKey, kind: kind)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return ""
        }
        return password
    }

    /// Removes a stored password. Removing something that is not there
    /// succeeds, so callers can use this to assert absence.
    public static func remove(serverKey: String, kind: CredentialKind) throws {
        let status = SecItemDelete(baseQuery(serverKey: serverKey, kind: kind) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Removes both secrets for a server.
    public static func removeAll(serverKey: String) throws {
        try remove(serverKey: serverKey, kind: .loginPassword)
        try remove(serverKey: serverKey, kind: .volumePassword)
    }
}

/// Adapter so the enum's static API satisfies `CredentialStoring`.
public struct KeychainCredentials: CredentialStoring {
    public init() {}

    public func set(_ password: String, serverKey: String, kind: CredentialKind) throws {
        try KeychainCredentialStore.set(password, serverKey: serverKey, kind: kind)
    }

    public func get(serverKey: String, kind: CredentialKind) -> String {
        KeychainCredentialStore.get(serverKey: serverKey, kind: kind)
    }

    public func removeAll(serverKey: String) throws {
        try KeychainCredentialStore.removeAll(serverKey: serverKey)
    }
}
#endif
