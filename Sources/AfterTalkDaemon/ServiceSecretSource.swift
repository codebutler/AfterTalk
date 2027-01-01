// ServiceSecretSource.swift
// AfterTalkDaemon
//
// Where the passwords of a service configuration may come from.

#if !os(WASI)

public import AfterTalkClient
import Foundation

/// Finds the password that a service configuration names, within the limits its caller sets.
///
/// A configuration gives a password as `field` (the password itself), `field_secret` (a key in the
/// encrypted credential vault) or `field_env` (an environment variable), in this order of
/// precedence. The owner of this computer writes `daemon.json` and may name any variable. A program
/// that sends configurations may not, because it also chooses the server that gets the password.
public struct ServiceSecretSource: Sendable {
    /// Looks up an environment variable. The second argument is the configuration field that names
    /// it. Returns `nil` when the variable is not set, and throws when the caller may not use it.
    public typealias EnvironmentLookup = @Sendable (_ name: String, _ field: String) throws -> String?

    private let credentialStore: EncryptedFileCredentialStore?
    private let environment: EnvironmentLookup

    public init(credentialStore: EncryptedFileCredentialStore?, environment: @escaping EnvironmentLookup) {
        self.credentialStore = credentialStore
        self.environment = environment
    }

    /// The rules for a configuration written by the owner of this computer: any variable.
    public static func owner(credentialStore: EncryptedFileCredentialStore?) -> ServiceSecretSource {
        ServiceSecretSource(credentialStore: credentialStore) { name, _ in
            ProcessInfo.processInfo.environment[name]
        }
    }

    /// The vault key under which a new value of `field` is found at the next start. `nil` when the
    /// password is in the configuration itself or only in an environment variable.
    func vaultKey(of field: String, in config: [String: DaemonValue]) -> String? {
        guard credentialStore != nil, config[field]?.stringValue?.isEmpty != false,
              let key = config["\(field)_secret"]?.stringValue, !key.isEmpty else { return nil }
        return key
    }

    func save(_ password: String, forKey key: String) throws {
        try credentialStore?.setSecret(password, forKey: key)
    }

    /// Returns the password `field` of `config`, or `nil` when the configuration names none.
    ///
    /// Fails when a vault key or environment variable was named and none of them has a value. A
    /// mistyped key, a lost vault or a missing variable must never turn into "no password", because
    /// the service would then start with weaker protection than its owner configured.
    public func value(of field: String, in config: [String: DaemonValue]) throws -> String? {
        if let literal = config[field]?.stringValue, !literal.isEmpty {
            return literal
        }
        var problems: [String] = []
        if let key = config["\(field)_secret"]?.stringValue, !key.isEmpty {
            if let credentialStore {
                do {
                    if let value = try credentialStore.getSecret(forKey: key), !value.isEmpty { return value }
                    problems.append("credential vault has no value for '\(key)'")
                } catch {
                    problems.append("credential vault could not be read for '\(key)' (\(error.localizedDescription))")
                }
            } else {
                problems.append("no credential vault is available for '\(key)'")
            }
        }
        if let name = config["\(field)_env"]?.stringValue, !name.isEmpty {
            if let value = try environment(name, "\(field)_env"), !value.isEmpty { return value }
            problems.append("environment variable '\(name)' is not set")
        }
        guard problems.isEmpty else {
            throw DaemonError.invalidArgument("Could not resolve '\(field)': \(problems.joined(separator: ", ")).")
        }
        return nil
    }
}

#endif
