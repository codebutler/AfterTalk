// PasswordSlots.swift
// AfterTalkGUI
//
// Where the login passwords of saved servers and backup targets are kept, one slot for each account

import Foundation
import AfterTalkClient

/// Login password storage with one slot for each account on each server.
///
/// Volume passwords stay in one slot for each server: they belong to a volume, not to an account
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 13, volume passwords).
struct PasswordSlots: Sendable {
    /// The password in `account`, or `nil` when there is none.
    let load: @Sendable (_ account: String) -> String?
    /// Returns `true` only when the password can be loaded again.
    let save: @Sendable (_ password: String, _ account: String) -> Bool
    let delete: @Sendable (_ account: String) -> Void

    /// Login passwords, in the Keychain or the encrypted vault.
    static let login = PasswordSlots(
        load: { GUIKeychain.loadLoginPassword(account: $0) },
        save: { GUIKeychain.saveLoginPassword($0, account: $1) },
        delete: { GUIKeychain.deleteLoginPassword(account: $0) }
    )

    /// Slot name for `username` on the server or backup target `key`.
    static func account(key: String, username: String) -> String {
        SavedPasswordStore.account(serverKey: key, username: username)
    }

    // MARK: - Saved Servers

    /// The password of the account `server` names.
    func password(for server: SavedServer) -> String? {
        server.isGuest ? nil : load(server.passwordAccount)
    }

    // MARK: - Backup Targets Linked to a Saved Server

    private static func ownAccount(of job: AFPBackupJobConfig) -> String {
        account(key: "backup://\(job.id)", username: job.username)
    }

    private static func linkedKey(of job: AFPBackupJobConfig) -> String? {
        guard !job.isGuest, let key = job.transport.savedServerKey, !key.isEmpty else { return nil }
        return key
    }

    /// Password for a target that uses a saved server: the account's own slot, then the one typed
    /// for this target. `nil` for a target without a saved server.
    func password(forLinked job: AFPBackupJobConfig) -> String? {
        guard let key = Self.linkedKey(of: job) else { return nil }
        return load(Self.account(key: key, username: job.username))
            ?? load(Self.ownAccount(of: job))
    }

    /// Store a password typed for a linked target. It also replaces the saved server's password for
    /// the same account, which would otherwise be used first.
    func store(_ password: String, forLinked job: AFPBackupJobConfig) -> Bool {
        guard let key = Self.linkedKey(of: job) else { return false }
        let shared = Self.account(key: key, username: job.username)
        if load(shared) != nil, !save(password, shared) { return false }
        return save(password, Self.ownAccount(of: job))
    }

    /// Delete the password typed for `job` itself. The saved server keeps its own.
    func forgetOwnPassword(of job: AFPBackupJobConfig) {
        delete(Self.ownAccount(of: job))
    }
}
