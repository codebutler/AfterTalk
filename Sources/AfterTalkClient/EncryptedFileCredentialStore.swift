// EncryptedFileCredentialStore.swift
// AfterTalkClient
//
// Cross-platform encrypted file-backed `CredentialStoring` implementation for
// headless Linux, Raspberry Pi, Docker, and unattended macOS daemon hosts where
// an interactive macOS Keychain is unavailable.
//
// Wire format (version 1, file mode 0600):
//   [0..7]   Magic:    "AFTCRED1" (8 ASCII bytes)
//   [8]      Version:  0x01
//   [9]      KDF Mode: 0x00 = raw 256-bit key file / SymmetricKey
//                      0x01 = HKDF-SHA256 (RFC 5869) derived from passphrase + salt.
//                             Read only: HKDF is fast, so a stolen file allows quick guessing.
//                      0x02 = PBKDF2-HMAC-SHA256 (RFC 8018 section 5.2), 600,000 iterations
//   [10..41] Salt:     32 bytes (all zero for mode 0x00; CSPRNG salt for 0x01 and 0x02)
//   [42..53] Nonce:    12 bytes (RFC 8439 ChaCha20-Poly1305 96-bit nonce)
//   [54..]   Payload:  ChaCha20-Poly1305 ciphertext || 16-byte Poly1305 tag
//                      AAD = header bytes [0..41] (magic || version || kdfMode || salt)
//
// Plaintext inside AEAD is UTF-8 JSON:
//   { "version": 1, "secrets": { "<key>": "<secret>" } }

#if !os(WASI)

public import Foundation
public import Crypto
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Errors raised by ``EncryptedFileCredentialStore`` when reading, decrypting,
/// or atomically writing the encrypted credential vault or its key file.
public enum EncryptedCredentialStoreError: Error, LocalizedError, Sendable {
    case invalidKeyLength(Int)
    case corruptedVault(String)
    case unsupportedVersion(UInt8)
    case authenticationFailed
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength(let count):
            return "Expected a 32-byte (256-bit) master key, got \(count) bytes."
        case .corruptedVault(let detail):
            return "Corrupted encrypted credential vault: \(detail)"
        case .unsupportedVersion(let version):
            return "Unsupported encrypted credential vault version \(version)."
        case .authenticationFailed:
            return "Failed to authenticate encrypted credential vault (wrong key or tampered file)."
        case .ioFailure(let detail):
            return "Credential store I/O error: \(detail)"
        }
    }
}

/// Key source used to encrypt and authenticate an ``EncryptedFileCredentialStore`` vault.
public enum EncryptedCredentialKeySource: Sendable {
    /// Reads a 32-byte raw master key from a `0600` file on disk, automatically
    /// generating a fresh CSPRNG 256-bit key if the file does not yet exist.
    case keyFile(URL)
    /// Uses an explicit 256-bit symmetric key in memory (e.g., from an environment
    /// variable or unit test fixture).
    case symmetricKey(SymmetricKey)
    /// Derives a 256-bit symmetric key from a passphrase using PBKDF2-HMAC-SHA256
    /// (RFC 8018 section 5.2) with a per-vault 32-byte random salt.
    case passphrase(String)
}

/// Thread-safe, `0600` file-backed ``CredentialStoring`` vault encrypted with
/// ChaCha20-Poly1305 (RFC 8439) via `swift-crypto`.
///
/// Designed for headless daemons (`aft daemon`), Linux/Raspberry Pi hosts, and
/// Docker containers without a desktop Keychain. Supports both `SavedServer`
/// credentials via ``CredentialStoring`` and arbitrary named daemon secrets
/// (AFP users, ARAP users, P2P identity passphrases, etc.).
public final class EncryptedFileCredentialStore: CredentialStoring, @unchecked Sendable {

    // MARK: - Wire Format Constants

    /// 8-byte ASCII file magic identifying an AfterTalk encrypted credential vault.
    private static let magicBytes: [UInt8] = Array("AFTCRED1".utf8)
    /// Current binary envelope version.
    private static let formatVersion: UInt8 = 1
    /// KDF mode byte: raw 256-bit symmetric key (key file or in-memory key).
    private static let kdfModeRawKey: UInt8 = 0x00
    /// KDF mode byte: RFC 5869 HKDF-SHA256 from passphrase + 32-byte salt.
    /// Older vaults use it. The next change to such a vault replaces it with PBKDF2.
    private static let kdfModePassphraseHKDF: UInt8 = 0x01
    /// KDF mode byte: RFC 8018 PBKDF2-HMAC-SHA256 from passphrase + 32-byte salt.
    private static let kdfModePassphrasePBKDF2: UInt8 = 0x02
    /// Work factor of mode 0x02. The mode byte implies it, so another value needs another mode.
    private static let pbkdf2Iterations = 600_000
    /// Fixed salt length in bytes (always present in header for fixed offsets).
    private static let saltLength = 32
    /// RFC 8439 ChaCha20-Poly1305 nonce length (96 bits).
    private static let nonceLength = 12
    /// RFC 8439 Poly1305 authentication tag length (128 bits).
    private static let tagLength = 16
    /// Header length covered as AAD: magic (8) + version (1) + kdfMode (1) + salt (32) = 42 bytes.
    private static let aadHeaderLength = 8 + 1 + 1 + saltLength
    /// Minimum valid vault size: header (42) + nonce (12) + tag (16) = 70 bytes.
    private static let minimumVaultSize = aadHeaderLength + nonceLength + tagLength
    /// Domain-separation info string for RFC 5869 HKDF-SHA256 key derivation.
    private static let hkdfInfo = Data("AfterTalk-EncryptedCredentialStore-v1".utf8)

    private struct VaultPayload: Codable {
        var version: Int = 1
        var secrets: [String: String] = [:]
    }

    // MARK: - Stored State

    public let vaultURL: URL
    private let keySource: EncryptedCredentialKeySource
    private let lock = NSLock()
    /// The last PBKDF2 result. Deriving it again for every read would take a large part of a
    /// second each time. Guarded by `lock`.
    private var derivedKey: (salt: Data, key: SymmetricKey)?

    /// Creates an encrypted file credential store at `vaultURL`.
    ///
    /// - Parameters:
    ///   - vaultURL: Path to the encrypted vault file (e.g., `credentials.enc`).
    ///   - keySource: Key source; defaults to a sibling `credentials.key` file
    ///     created with `0600` permissions if absent.
    public init(
        vaultURL: URL,
        keySource: EncryptedCredentialKeySource? = nil
    ) {
        self.vaultURL = vaultURL
        if let keySource {
            self.keySource = keySource
        } else {
            let siblingKey = vaultURL.deletingLastPathComponent().appendingPathComponent("credentials.key")
            self.keySource = .keyFile(siblingKey)
        }
    }

    /// Default vault location inside a daemon configuration directory.
    public static func defaultVaultURL(in directory: URL) -> URL {
        directory.appendingPathComponent("credentials.enc")
    }

    /// Parses a hex-encoded or base64-encoded 256-bit key string (e.g., from
    /// `AFTERTALK_CREDENTIAL_KEY`) into a `SymmetricKey`.
    public static func parseSymmetricKey(_ raw: String) throws -> SymmetricKey {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Accept 64 hex characters (32 bytes).
        if trimmed.count == 64 {
            var bytes = Data()
            bytes.reserveCapacity(32)
            var idx = trimmed.startIndex
            var validHex = true
            while idx < trimmed.endIndex {
                let next = trimmed.index(idx, offsetBy: 2)
                guard let byte = UInt8(trimmed[idx..<next], radix: 16) else {
                    validHex = false
                    break
                }
                bytes.append(byte)
                idx = next
            }
            if validHex && bytes.count == 32 {
                return SymmetricKey(data: bytes)
            }
        }
        // Fallback: base64-encoded 32 bytes.
        if let decoded = Data(base64Encoded: trimmed) {
            guard decoded.count == 32 else {
                throw EncryptedCredentialStoreError.invalidKeyLength(decoded.count)
            }
            return SymmetricKey(data: decoded)
        }
        throw EncryptedCredentialStoreError.invalidKeyLength(trimmed.utf8.count)
    }

    // MARK: - CredentialStoring Conformance

    private static func serverSecretKey(serverKey: String, kind: CredentialKind) -> String {
        "server:\(serverKey)#\(kind.rawValue)"
    }

    public func set(_ password: String, serverKey: String, kind: CredentialKind) throws {
        let key = Self.serverSecretKey(serverKey: serverKey, kind: kind)
        if password.isEmpty {
            try removeSecret(forKey: key)
        } else {
            try setSecret(password, forKey: key)
        }
    }

    public func get(serverKey: String, kind: CredentialKind) -> String {
        let key = Self.serverSecretKey(serverKey: serverKey, kind: kind)
        return (try? getSecret(forKey: key)) ?? ""
    }

    public func removeAll(serverKey: String) throws {
        try withMutationLock {
            var payload = try loadPayloadLocked()
            var changed = false
            for kind in CredentialKind.allCases {
                let key = Self.serverSecretKey(serverKey: serverKey, kind: kind)
                if payload.secrets.removeValue(forKey: key) != nil {
                    changed = true
                }
            }
            if changed {
                try savePayloadLocked(payload)
            }
        }
    }

    // MARK: - Generic Daemon Secret API

    /// Ensures the key file (if `.keyFile`) and an initialized empty vault exist
    /// on disk with strict `0600` permissions.
    public func ensureInitialized() throws {
        try withMutationLock {
            if !FileManager.default.fileExists(atPath: vaultURL.path) {
                try savePayloadLocked(VaultPayload())
            } else {
                // Validate that existing vault can be decrypted with current key source.
                _ = try loadPayloadLocked()
            }
        }
    }

    /// Stores or updates a named secret in the encrypted vault.
    ///
    /// Storing an empty string removes the key so empty secrets are never persisted.
    public func setSecret(_ value: String, forKey key: String) throws {
        try withMutationLock {
            var payload = try loadPayloadLocked()
            if value.isEmpty {
                payload.secrets.removeValue(forKey: key)
            } else {
                payload.secrets[key] = value
            }
            try savePayloadLocked(payload)
        }
    }

    /// Reads a named secret from the encrypted vault, returning `nil` if absent.
    public func getSecret(forKey key: String) throws -> String? {
        try lock.withLock {
            let payload = try loadPayloadLocked()
            return payload.secrets[key]
        }
    }

    /// Removes a named secret from the encrypted vault.
    public func removeSecret(forKey key: String) throws {
        try withMutationLock {
            var payload = try loadPayloadLocked()
            if payload.secrets.removeValue(forKey: key) != nil {
                try savePayloadLocked(payload)
            }
        }
    }

    /// Lists all secret keys currently stored in the vault (never returns values).
    public func listSecretKeys() throws -> [String] {
        try lock.withLock {
            let payload = try loadPayloadLocked()
            return payload.secrets.keys.sorted()
        }
    }

    /// Returns `true` if a secret exists for `key`.
    public func containsSecret(forKey key: String) -> Bool {
        (try? getSecret(forKey: key)) != nil
    }

    // MARK: - Internal Encryption / Decryption (Caller Holds `lock`)

    /// Holds both locks for a read-modify-write of the vault. The file lock keeps another
    /// process (daemon, CLI, desktop app) from saving an older copy over this change.
    private func withMutationLock<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            try InterProcessFileLock.withExclusiveLock(for: vaultURL, body)
        }
    }

    private func loadPayloadLocked() throws -> VaultPayload {
        guard FileManager.default.fileExists(atPath: vaultURL.path) else {
            return VaultPayload()
        }
        let raw: Data
        do {
            raw = try Data(contentsOf: vaultURL)
        } catch {
            throw EncryptedCredentialStoreError.ioFailure("Unable to read '\(vaultURL.path)': \(error.localizedDescription)")
        }
        guard raw.count >= Self.minimumVaultSize else {
            throw EncryptedCredentialStoreError.corruptedVault("File truncated (\(raw.count) bytes).")
        }

        // Verify 8-byte ASCII magic header "AFTCRED1".
        let magic = Array(raw.prefix(8))
        guard magic == Self.magicBytes else {
            throw EncryptedCredentialStoreError.corruptedVault("Invalid vault magic header.")
        }

        // Verify envelope version.
        let version = raw[8]
        guard version == Self.formatVersion else {
            throw EncryptedCredentialStoreError.unsupportedVersion(version)
        }

        // Extract KDF mode, 32-byte salt, 12-byte nonce, and ciphertext || tag.
        let kdfMode = raw[9]
        let salt = raw.subdata(in: 10..<(10 + Self.saltLength))
        let aad = raw.subdata(in: 0..<Self.aadHeaderLength)
        let nonceStart = Self.aadHeaderLength
        let nonceData = raw.subdata(in: nonceStart..<(nonceStart + Self.nonceLength))
        let bodyStart = nonceStart + Self.nonceLength
        let tagStart = raw.count - Self.tagLength
        guard tagStart >= bodyStart else {
            throw EncryptedCredentialStoreError.corruptedVault("Missing Poly1305 authentication tag.")
        }
        let ciphertext = raw.subdata(in: bodyStart..<tagStart)
        let tag = raw.subdata(in: tagStart..<raw.count)

        let key = try resolveSymmetricKeyForDecryption(kdfMode: kdfMode, salt: salt)

        let sealedBox: ChaChaPoly.SealedBox
        do {
            let nonce = try ChaChaPoly.Nonce(data: nonceData)
            sealedBox = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw EncryptedCredentialStoreError.corruptedVault("Malformed AEAD box: \(error.localizedDescription)")
        }

        let plaintext: Data
        do {
            // Authenticate the full 42-byte header (magic || version || kdfMode || salt) as AAD.
            plaintext = try ChaChaPoly.open(sealedBox, using: key, authenticating: aad)
        } catch {
            throw EncryptedCredentialStoreError.authenticationFailed
        }

        do {
            return try JSONDecoder().decode(VaultPayload.self, from: plaintext)
        } catch {
            throw EncryptedCredentialStoreError.corruptedVault("Invalid JSON payload: \(error.localizedDescription)")
        }
    }

    private func savePayloadLocked(_ payload: VaultPayload) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext: Data
        do {
            plaintext = try encoder.encode(payload)
        } catch {
            throw EncryptedCredentialStoreError.ioFailure("Failed to encode vault payload: \(error.localizedDescription)")
        }

        let (kdfMode, salt, key) = try resolveSymmetricKeyForEncryption()

        // Construct the 42-byte AAD header: magic (8) || version (1) || kdfMode (1) || salt (32).
        var header = Data()
        header.reserveCapacity(Self.aadHeaderLength)
        header.append(contentsOf: Self.magicBytes)
        header.append(Self.formatVersion)
        header.append(kdfMode)
        header.append(salt)

        // Generate a fresh 96-bit random ChaCha20-Poly1305 nonce for every write (RFC 8439 §2.4).
        let nonce = ChaChaPoly.Nonce()
        let sealedBox: ChaChaPoly.SealedBox
        do {
            sealedBox = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: header)
        } catch {
            throw EncryptedCredentialStoreError.ioFailure("ChaChaPoly seal failed: \(error.localizedDescription)")
        }

        var output = Data()
        output.reserveCapacity(header.count + Self.nonceLength + sealedBox.ciphertext.count + Self.tagLength)
        output.append(header)
        output.append(contentsOf: nonce)
        output.append(sealedBox.ciphertext)
        output.append(sealedBox.tag)

        try Self.writeAtomically0600(data: output, to: vaultURL)
    }

    private func resolveSymmetricKeyForEncryption() throws -> (kdfMode: UInt8, salt: Data, key: SymmetricKey) {
        switch keySource {
        case .symmetricKey(let key):
            return (Self.kdfModeRawKey, Data(repeating: 0, count: Self.saltLength), key)
        case .keyFile(let keyURL):
            let key = try loadOrCreateKeyFile(at: keyURL)
            return (Self.kdfModeRawKey, Data(repeating: 0, count: Self.saltLength), key)
        case .passphrase(let passphrase):
            // The nonce is new for every write, so the salt and key may stay the same.
            let salt = derivedKey?.salt ?? Self.randomBytes(count: Self.saltLength)
            return (Self.kdfModePassphrasePBKDF2, salt, passphraseKeyLocked(passphrase, salt: salt))
        }
    }

    private func resolveSymmetricKeyForDecryption(kdfMode: UInt8, salt: Data) throws -> SymmetricKey {
        switch (keySource, kdfMode) {
        case (.symmetricKey(let key), Self.kdfModeRawKey):
            return key
        case (.keyFile(let keyURL), Self.kdfModeRawKey):
            return try loadExistingKeyFile(at: keyURL)
        case (.passphrase(let passphrase), Self.kdfModePassphraseHKDF):
            return Self.deriveLegacyKeyFromPassphrase(passphrase, salt: salt)
        case (.passphrase(let passphrase), Self.kdfModePassphrasePBKDF2):
            return passphraseKeyLocked(passphrase, salt: salt)
        default:
            throw EncryptedCredentialStoreError.authenticationFailed
        }
    }

    private func passphraseKeyLocked(_ passphrase: String, salt: Data) -> SymmetricKey {
        if let derivedKey, derivedKey.salt == salt { return derivedKey.key }
        let key = Self.pbkdf2SHA256(
            password: Data(passphrase.utf8), salt: salt, iterations: Self.pbkdf2Iterations
        )
        derivedKey = (salt, key)
        return key
    }

    /// PBKDF2-HMAC-SHA256 (RFC 8018 section 5.2) for one 32-byte output block.
    static func pbkdf2SHA256(password: Data, salt: Data, iterations: Int) -> SymmetricKey {
        // Copying this state saves hashing the password again in every iteration.
        let keyed = HMAC<SHA256>(key: SymmetricKey(data: password))
        // U1 = PRF(P, S || INT(1)), Ui = PRF(P, Ui-1), T1 = U1 xor U2 xor ... xor Uc.
        var mac = keyed
        mac.update(data: salt)
        mac.update(data: Data([0, 0, 0, 1]))
        var block = Array(mac.finalize())
        var result = block
        for _ in 1..<max(iterations, 2) where iterations > 1 {
            mac = keyed
            block.withUnsafeBytes { mac.update(data: $0) }
            mac.finalize().withUnsafeBytes { bytes in
                for i in 0..<32 {
                    block[i] = bytes[i]
                    result[i] ^= bytes[i]
                }
            }
        }
        return SymmetricKey(data: result)
    }

    /// Derives a 256-bit key from a passphrase using RFC 5869 HKDF-SHA256, for older vaults.
    private static func deriveLegacyKeyFromPassphrase(_ passphrase: String, salt: Data) -> SymmetricKey {
        let ikm = SymmetricKey(data: Data(passphrase.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: hkdfInfo,
            outputByteCount: 32
        )
    }

    private func loadOrCreateKeyFile(at keyURL: URL) throws -> SymmetricKey {
        if FileManager.default.fileExists(atPath: keyURL.path) {
            return try loadExistingKeyFile(at: keyURL)
        }
        let rawKey = Self.randomBytes(count: 32)
        try Self.writeAtomically0600(data: rawKey, to: keyURL)
        return SymmetricKey(data: rawKey)
    }

    private func loadExistingKeyFile(at keyURL: URL) throws -> SymmetricKey {
        let data: Data
        do {
            data = try Data(contentsOf: keyURL)
        } catch {
            throw EncryptedCredentialStoreError.ioFailure("Unable to read key file '\(keyURL.path)': \(error.localizedDescription)")
        }
        guard data.count == 32 else {
            throw EncryptedCredentialStoreError.invalidKeyLength(data.count)
        }
        return SymmetricKey(data: data)
    }

    /// Generates `count` cryptographically secure random bytes using Swift Crypto's CSPRNG.
    private static func randomBytes(count: Int) -> Data {
        let key = SymmetricKey(size: SymmetricKeySize(bitCount: count * 8))
        return key.withUnsafeBytes { Data($0) }
    }

    /// Writes `data` to `destination` atomically with strict `0600` (owner read/write)
    /// POSIX file permissions, ensuring no temporary or final file is ever group- or world-readable.
    public static func writeAtomically0600(data: Data, to destination: URL) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                throw EncryptedCredentialStoreError.ioFailure("Failed to create directory '\(dir.path)': \(error.localizedDescription)")
            }
        }

        let tempURL = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
        // Create file with O_CREAT | O_EXCL | O_WRONLY and mode 0600 atomically so
        // there is never a window where the file has looser permissions.
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let err = errno
            throw EncryptedCredentialStoreError.ioFailure("Failed to create temp file '\(tempURL.path)' (errno \(err)).")
        }

        do {
            // Ensure mode is 0600 regardless of process umask.
            _ = fchmod(fd, S_IRUSR | S_IWUSR)
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw EncryptedCredentialStoreError.ioFailure("Write failed (errno \(errno)).")
                    }
                    written += n
                }
            }
            _ = fsync(fd)
            close(fd)
        } catch {
            close(fd)
            try? fm.removeItem(at: tempURL)
            throw error
        }

        if rename(tempURL.path, destination.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tempURL)
            throw EncryptedCredentialStoreError.ioFailure("Atomic rename to '\(destination.path)' failed (errno \(err)).")
        }
        // Explicitly confirm final permissions are 0600.
        _ = chmod(destination.path, S_IRUSR | S_IWUSR)
    }
}

#endif
