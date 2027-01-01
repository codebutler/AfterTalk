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
///
/// A client on another computer (``isRemote``) may name neither variables nor vault keys, and its
/// configurations may not lead to the daemon's own files (``DaemonPrivateFiles``).
public struct ServiceSecretSource: Sendable {
    /// Looks up an environment variable. The second argument is the configuration field that names
    /// it. Returns `nil` when the variable is not set, and throws when the caller may not use it.
    public typealias EnvironmentLookup = @Sendable (_ name: String, _ field: String) throws -> String?

    private let credentialStore: EncryptedFileCredentialStore?
    private let environment: EnvironmentLookup
    /// Whether a client on another computer sent the configuration.
    public let isRemote: Bool
    /// Vault keys that other services use. A user of this service must not change their passwords.
    var keysOfOthers: Set<String> = []
    /// The same at the moment of a change: a reload can add a service that uses the key.
    var currentKeysOfOthers: (@Sendable () async -> Set<String>)?

    public init(
        credentialStore: EncryptedFileCredentialStore?, isRemote: Bool = false, environment: @escaping EnvironmentLookup
    ) {
        self.credentialStore = credentialStore
        self.isRemote = isRemote
        self.environment = environment
    }

    /// The rules for a configuration that a remote administrator sent: only passwords in the
    /// configuration itself. The services of `daemon.json` still use every password named there.
    public static let remoteClient = ServiceSecretSource(credentialStore: nil, isRemote: true) { _, field in
        throw DaemonError.unauthorized(
            "A remote client cannot use the environment variables of this computer ('\(field)'). Send the password itself, or set the service up in daemon.json."
        )
    }

    /// The rules for a configuration written by the owner of this computer: any variable.
    public static func owner(credentialStore: EncryptedFileCredentialStore?) -> ServiceSecretSource {
        ServiceSecretSource(credentialStore: credentialStore) { name, _ in
            ProcessInfo.processInfo.environment[name]
        }
    }

    /// The vault key under which a new value of `field` is found at the next start. `nil` when the
    /// password is in the configuration itself or only in an environment variable, or when anything else
    /// uses the same entry.
    ///
    /// - Parameter service: The configuration of the whole service, of which `config` is a part.
    func vaultKey(
        of field: String, in config: [String: DaemonValue], service: [String: DaemonValue]
    ) -> String? {
        guard credentialStore != nil, config[field]?.stringValue?.isEmpty != false,
              let key = config["\(field)_secret"]?.stringValue, !key.isEmpty, !keysOfOthers.contains(key),
              Self.vaultKeys(in: .object(service)).count(where: { $0 == key }) == 1 else { return nil }
        return key
    }

    /// Every vault key that a configuration names, at any depth.
    static func vaultKeys(in value: DaemonValue) -> [String] {
        if let items = value.arrayValue { return items.flatMap(vaultKeys) }
        return (value.objectValue ?? [:]).flatMap { name, value in
            if name.hasSuffix("_secret"), let key = value.stringValue { return [key] }
            return vaultKeys(in: value)
        }
    }

    func save(_ password: String, forKey key: String) async throws {
        guard let credentialStore else { throw DaemonError.operationFailed("There is no credential vault.") }
        guard await currentKeysOfOthers?().contains(key) != true else {
            throw DaemonError.operationFailed("Another service uses the password '\(key)' too.")
        }
        try await ChunkedFileTransfer.runBlocking { try credentialStore.setSecret(password, forKey: key) }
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
            guard !isRemote else {
                throw DaemonError.unauthorized(
                    "A remote client cannot use the credential vault of this computer ('\(field)_secret'). Send the password itself, or set the service up in daemon.json."
                )
            }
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
