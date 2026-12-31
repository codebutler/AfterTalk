// DaemonConfigStore.swift
// AfterTalkDaemon
//
// Atomic `daemon.json` loader/writer, default path resolution, runtime status
// file management, and POSIX process liveness probing for headless `aft daemon`.

#if !os(WASI)

public import Foundation
public import AfterTalkClient
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Loads, validates, initializes, and atomically persists `daemon.json` and
/// its companion runtime status file (`daemon-status.json`).
public enum DaemonConfigStore {

    // MARK: - Default Paths

    /// Default configuration directory for headless `aft daemon`.
    ///
    /// Precedence:
    /// 1. Parent directory of `AFTERTALK_DAEMON_CONFIG` if set.
    /// 2. `XDG_CONFIG_HOME/aftertalk` on Linux (or `~/.config/aftertalk`).
    /// 3. On macOS: `~/.config/aftertalk` if `daemon.json` already exists there,
    ///    otherwise `~/Library/Application Support/AfterTalk`.
    public static func defaultConfigDirectory() -> URL {
        if let explicit = ProcessInfo.processInfo.environment["AFTERTALK_DAEMON_CONFIG"],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: expandPath(explicit)).deletingLastPathComponent()
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
        let xdgDir = home.appendingPathComponent(".config/aftertalk", isDirectory: true)
        if FileManager.default.fileExists(atPath: xdgDir.appendingPathComponent("daemon.json").path) {
            return xdgDir
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("AfterTalk", isDirectory: true)
        #else
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: expandPath(xdg), isDirectory: true)
                .appendingPathComponent("aftertalk", isDirectory: true)
        }
        return home.appendingPathComponent(".config/aftertalk", isDirectory: true)
        #endif
    }

    /// Default path to `daemon.json`.
    public static func defaultConfigURL() -> URL {
        if let explicit = ProcessInfo.processInfo.environment["AFTERTALK_DAEMON_CONFIG"],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: expandPath(explicit))
        }
        return defaultConfigDirectory().appendingPathComponent("daemon.json")
    }

    /// Resolves the runtime status JSON file path for a given config and config URL.
    public static func statusFileURL(for config: DaemonConfig?, configURL: URL) -> URL {
        if let custom = config?.statusFilePath, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: expandPath(custom))
        }
        return configURL.deletingLastPathComponent().appendingPathComponent("daemon-status.json")
    }

    /// Resolves the ``EncryptedFileCredentialStore`` for a given config and config URL.
    public static func credentialStore(
        for config: DaemonConfig,
        configURL: URL
    ) throws -> EncryptedFileCredentialStore {
        let baseDir = configURL.deletingLastPathComponent()
        let vaultURL: URL
        if let customPath = config.credentialsPath, !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            vaultURL = URL(fileURLWithPath: expandPath(customPath))
        } else {
            vaultURL = EncryptedFileCredentialStore.defaultVaultURL(in: baseDir)
        }

        if let envKey = ProcessInfo.processInfo.environment["AFTERTALK_CREDENTIAL_KEY"],
           !envKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let symKey = try EncryptedFileCredentialStore.parseSymmetricKey(envKey)
            return EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .symmetricKey(symKey))
        }

        let keyURL: URL
        if let customKey = config.credentialsKeyPath, !customKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            keyURL = URL(fileURLWithPath: expandPath(customKey))
        } else {
            keyURL = vaultURL.deletingLastPathComponent().appendingPathComponent("credentials.key")
        }
        return EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .keyFile(keyURL))
    }

    // MARK: - Load / Save / Init

    /// Loads and validates `daemon.json` from `url`.
    public static func load(from url: URL = defaultConfigURL()) throws -> DaemonConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DaemonError.configNotFound(url.path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DaemonError.invalidConfig("Unable to read '\(url.path)': \(error.localizedDescription)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let config: DaemonConfig
        do {
            config = try decoder.decode(DaemonConfig.self, from: data)
        } catch {
            throw DaemonError.invalidConfig("JSON decode failed for '\(url.path)': \(error.localizedDescription)")
        }
        try config.validate()
        return config
    }

    /// Validates and atomically writes `daemon.json` with `0600` permissions.
    public static func save(_ config: DaemonConfig, to url: URL = defaultConfigURL()) throws {
        try config.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(config)
        data.append(0x0A) // trailing newline
        try EncryptedFileCredentialStore.writeAtomically0600(data: data, to: url)
    }

    /// Serial queue for config access from `async` code: the file lock can block.
    private static let configQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.daemon.config",
        qos: .userInitiated
    )
    /// Number of config operations done, only touched on ``configQueue``.
    nonisolated(unsafe) private static var configRevision: UInt64 = 0

    /// Loads `daemon.json`, lets `edit` change it, and saves it, all under an inter-process lock.
    ///
    /// Every writer that changes only part of the configuration must use this. Saving a copy
    /// that was loaded earlier would undo what the owner, `aft daemon keys revoke` or another
    /// process wrote in between.
    ///
    /// - Parameter fallback: Used when the file does not exist. A file that exists but cannot
    ///   be read is an error and stays untouched.
    /// - Returns: The saved configuration, a number that is higher for later operations, and
    ///   the result of `edit`.
    @discardableResult
    public static func update<T: Sendable>(
        at url: URL = defaultConfigURL(),
        ifMissing fallback: DaemonConfig? = nil,
        _ edit: @escaping @Sendable (inout DaemonConfig) throws -> T
    ) async throws -> (config: DaemonConfig, revision: UInt64, value: T) {
        try await onConfigQueue {
            try InterProcessFileLock.withExclusiveLock(for: url) {
                var config: DaemonConfig
                do {
                    config = try load(from: url)
                } catch DaemonError.configNotFound(let path) {
                    guard let fallback else { throw DaemonError.configNotFound(path) }
                    config = fallback
                }
                let value = try edit(&config)
                try save(config, to: url)
                configRevision += 1
                return (config, configRevision, value)
            }
        }
    }

    /// Loads `daemon.json` without blocking the caller's executor. See ``update(at:ifMissing:_:)``
    /// for `revision`.
    public static func loadLatest(from url: URL) async throws -> (config: DaemonConfig, revision: UInt64) {
        try await onConfigQueue {
            let config = try load(from: url)
            configRevision += 1
            return (config, configRevision)
        }
    }

    private static func onConfigQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            configQueue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// Creates a starter `daemon.json` and initializes its companion `0600` encrypted
    /// credential vault.
    @discardableResult
    public static func initializeDefault(
        at url: URL = defaultConfigURL(),
        hostName: String? = nil,
        defaultInterface: String? = nil,
        force: Bool = false
    ) throws -> (config: DaemonConfig, credentialStore: EncryptedFileCredentialStore) {
        if !force && FileManager.default.fileExists(atPath: url.path) {
            throw DaemonError.configAlreadyExists(url.path)
        }
        let config = DaemonConfig(
            hostName: hostName ?? DaemonConfig.defaultHostName(),
            defaultInterface: defaultInterface
        )
        try save(config, to: url)
        let store = try credentialStore(for: config, configURL: url)
        try store.ensureInitialized()
        return (config, store)
    }

    // MARK: - Runtime Status File

    /// Atomically writes the current daemon runtime status snapshot to `url`.
    public static func writeStatus(_ status: DaemonRuntimeStatus, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(status)
        data.append(0x0A)
        try EncryptedFileCredentialStore.writeAtomically0600(data: data, to: url)
    }

    /// Reads the latest daemon runtime status snapshot from `url`, returning `nil`
    /// if the file does not exist or cannot be decoded.
    public static func readStatus(from url: URL) -> DaemonRuntimeStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DaemonRuntimeStatus.self, from: data)
    }

    /// Removes the status file on clean daemon shutdown.
    public static func removeStatus(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Returns `true` if a POSIX process with `pid` is currently alive.
    public static func isProcessAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Expands leading `~` or `~/` against the current user's home directory.
    public static func expandPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if trimmed.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(trimmed.dropFirst(2))).path
        }
        return trimmed
    }
}

#endif
