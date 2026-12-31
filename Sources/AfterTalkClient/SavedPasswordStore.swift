// SavedPasswordStore.swift
// AfterTalkClient
//
// The passwords that the AfterTalk desktop app saves, for every program that reads or writes them.

public import Foundation
#if os(macOS)
import Security
#endif

/// Passwords saved by the AfterTalk desktop app: the login keychain on macOS, and an encrypted
/// file with mode 0600 (``EncryptedFileCredentialStore``) on Linux. The browser build stores nothing.
///
/// The app, the CLI and the MCP server must agree on the names in this file. A program that uses
/// another service or account name does not find the passwords of the others.
public struct SavedPasswordStore: Sendable {
    /// Groups of saved passwords. The raw value is the Keychain service name.
    public enum Service: String, Sendable, CaseIterable {
        /// Login passwords. The account is ``SavedPasswordStore/account(serverKey:username:)``.
        case login = "com.codebutler.aftertalk.gui.login"
        /// Volume passwords. The account is the server key: a volume password belongs to a volume and
        /// not to a user (*Inside AppleTalk, 2nd Ed.*, Ch. 13, volume passwords).
        case volume = "com.codebutler.aftertalk.gui.volume"
        /// Passwords for the services this computer runs.
        case ownService = "com.codebutler.aftertalk.gui.service"
        /// Passwords for remote volumes that this computer shares again.
        case proxyVolume = "com.codebutler.aftertalk.gui.proxy-volume"
    }

    private enum Backend: Sendable {
        case system
        #if !os(WASI)
        case vault(EncryptedFileCredentialStore)
        #endif
    }

    private let backend: Backend

    /// The store of the desktop app on this computer.
    public static let app: SavedPasswordStore = {
        #if os(macOS) || os(WASI)
        SavedPasswordStore(backend: .system)
        #else
        SavedPasswordStore(vault: EncryptedFileCredentialStore(
            vaultURL: EncryptedFileCredentialStore.defaultVaultURL(in: applicationSupportDirectory())
        ))
        #endif
    }()

    private init(backend: Backend) {
        self.backend = backend
    }

    #if !os(WASI)
    /// Uses `vault` in place of the system's store. Tests use this with a temporary file.
    public init(vault: EncryptedFileCredentialStore) {
        backend = .vault(vault)
    }
    #endif

    // MARK: - Names

    /// The desktop app's settings folder. This does not create it.
    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AfterTalkGUI")
    }

    /// The account name for `username` on the server or backup target `serverKey`. Each user has
    /// their own entry, so one user's password is never sent for another.
    public static func account(serverKey: String, username: String) -> String {
        "\(serverKey)#user=\(username)"
    }

    /// The name of an entry in the encrypted vault, which has no separate service field.
    static func vaultKey(service: Service, account: String) -> String {
        "\(service.rawValue)#\(account)"
    }

    // MARK: - Access

    /// The stored password, or `nil` when there is none or it cannot be read.
    public func load(_ service: Service, account: String) -> String? {
        let secret: String?
        switch backend {
        case .system:
            secret = Self.systemLoad(service.rawValue, account)
        #if !os(WASI)
        case .vault(let vault):
            secret = (try? vault.getSecret(forKey: Self.vaultKey(service: service, account: account))) ?? nil
        #endif
        }
        return secret?.isEmpty == false ? secret : nil
    }

    /// Stores a password and reads it back. An empty password deletes the entry.
    ///
    /// - Returns: `true` only when a later ``load(_:account:)`` gives this password.
    public func save(_ password: String, _ service: Service, account: String) -> Bool {
        guard !password.isEmpty else { return delete(service, account: account) }
        let written: Bool
        switch backend {
        case .system:
            written = Self.systemSave(password, service.rawValue, account)
        #if !os(WASI)
        case .vault(let vault):
            let key = Self.vaultKey(service: service, account: account)
            written = (try? vault.setSecret(password, forKey: key)) != nil
        #endif
        }
        return written && load(service, account: account) == password
    }

    /// Deletes a password.
    ///
    /// - Returns: `false` when the store refused. Deleting an entry that does not exist succeeds.
    @discardableResult
    public func delete(_ service: Service, account: String) -> Bool {
        switch backend {
        case .system:
            return Self.systemDelete(service.rawValue, account)
        #if !os(WASI)
        case .vault(let vault):
            return (try? vault.removeSecret(forKey: Self.vaultKey(service: service, account: account))) != nil
        #endif
        }
    }

    /// The login password of `username` on `serverKey`, or `nil` when none is stored.
    public func loginPassword(serverKey: String, username: String) -> String? {
        guard !username.isEmpty else { return nil }
        return load(.login, account: Self.account(serverKey: serverKey, username: username))
    }

    // MARK: - System Store

    #if os(macOS)
    private static func query(_ service: String, _ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func systemLoad(_ service: String, _ account: String) -> String? {
        var query = query(service, account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Changes an existing item in place, so a refused write keeps the old password.
    private static func systemSave(_ password: String, _ service: String, _ account: String) -> Bool {
        let values: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let query = query(service, account)
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        let item = query.merging(values) { _, new in new }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private static func systemDelete(_ service: String, _ account: String) -> Bool {
        let status = SecItemDelete(query(service, account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
    #else
    private static func systemLoad(_ service: String, _ account: String) -> String? { nil }
    private static func systemSave(_ password: String, _ service: String, _ account: String) -> Bool { false }
    private static func systemDelete(_ service: String, _ account: String) -> Bool { false }
    #endif
}
