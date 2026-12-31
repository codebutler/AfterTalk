// CredentialStoring.swift
// AfterTalkClient
//
// Interface through which backup jobs and daemon services reach stored passwords.

/// Where a server's or backup target's secrets are kept.
///
/// A protocol so the storage can be swapped for a test double: the tests
/// should not write to, or depend on, the developer's real login keychain.
public protocol CredentialStoring: Sendable {
    func set(_ password: String, serverKey: String, kind: CredentialKind) throws
    func get(serverKey: String, kind: CredentialKind) -> String
    func removeAll(serverKey: String) throws
}

/// Which secret of a saved server is being stored.
public enum CredentialKind: String, Sendable, CaseIterable {
    case loginPassword = "login"
    case volumePassword = "volume"
}
