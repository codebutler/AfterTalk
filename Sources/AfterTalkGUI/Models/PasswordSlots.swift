// PasswordSlots.swift
// AfterTalkGUI
//
// Where the login passwords of saved servers and backup targets are kept, one slot for each account

import Foundation
import AfterTalkClient

/// Login password storage with one slot for each account on each server.
///
/// Older versions had one slot for each server, so a second account on the same server replaced the
/// password of the first. Such a password is moved to the slot of the account it belongs to when it
/// is first read, and the old entry is deleted only after the copy has been read back.
///
/// Volume passwords stay in one slot for each server: they belong to a volume, not to an account
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 13, volume passwords).
struct PasswordSlots: Sendable {
    let load: @Sendable (_ account: String) -> String?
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
        "\(key)#user=\(username)"
    }

    /// The password in `account`, or `nil` when there is none.
    func password(in account: String) -> String? {
        load(account).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Save and read back, so that `true` means the password can really be loaded again.
    private func saveVerified(_ password: String, in account: String) -> Bool {
        save(password, account) && self.password(in: account) == password
    }

    // MARK: - Saved Servers

    /// The password of the account `server` names, moved out of the old per-server slot if needed.
    func password(for server: SavedServer) -> String? {
        if server.isGuest { return nil }
        if let password = password(in: server.passwordAccount) { return password }
        // Once accounts are recorded, a password in the old slot may be somebody else's.
        guard server.savedAccounts == nil else { return nil }
        for old in [server.key, server.legacyKey] {
            guard let password = password(in: old) else { continue }
            // A name without an interface may also be the fallback of a server on another interface.
            let isExclusive = server.transportType == "tcp" || old != server.legacyKey
            if saveVerified(password, in: server.passwordAccount), isExclusive {
                delete(old)
            }
            return password
        }
        return nil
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
    /// for this target, then the old per-server slot. `nil` for a target without a saved server.
    func password(forLinked job: AFPBackupJobConfig) -> String? {
        guard let key = Self.linkedKey(of: job) else { return nil }
        return password(in: Self.account(key: key, username: job.username))
            ?? password(in: Self.ownAccount(of: job))
            ?? password(in: key)
    }

    /// Store a password typed for a linked target. It also replaces the saved server's password for
    /// the same account, which would otherwise be used first.
    func store(_ password: String, forLinked job: AFPBackupJobConfig) -> Bool {
        guard let key = Self.linkedKey(of: job) else { return false }
        let shared = Self.account(key: key, username: job.username)
        if self.password(in: shared) != nil, !saveVerified(password, in: shared) { return false }
        return saveVerified(password, in: Self.ownAccount(of: job))
    }

    /// Give a linked target from an older version its own copy, because the old slot is emptied
    /// when the saved server's password moves and that may be a different account's.
    func keepOldPassword(forLinked job: AFPBackupJobConfig) {
        guard let key = Self.linkedKey(of: job),
              password(in: Self.account(key: key, username: job.username)) == nil,
              password(in: Self.ownAccount(of: job)) == nil,
              let old = password(in: key) else { return }
        _ = save(old, Self.ownAccount(of: job))
    }

    /// Delete the password typed for `job` itself. The saved server keeps its own.
    func forgetOwnPassword(of job: AFPBackupJobConfig) {
        delete(Self.ownAccount(of: job))
    }
}
