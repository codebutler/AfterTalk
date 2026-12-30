// EncryptedFileCredentialStoreTests.swift
// AfterTalkClientTests
//
// Unit tests for `EncryptedFileCredentialStore`: ChaCha20-Poly1305 AEAD
// round-trip, `CredentialStoring` conformance, `0600` POSIX permissions,
// tamper rejection, wrong-key rejection, and passphrase HKDF mode.

#if !os(WASI)

import Foundation
import Testing
import Crypto
@testable import AfterTalkClient

@Suite("EncryptedFileCredentialStore Tests")
struct EncryptedFileCredentialStoreTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-credstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Round-trips CredentialStoring and generic secrets with 0600 file mode")
    func roundTripAndPermissions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultURL = dir.appendingPathComponent("credentials.enc")
        let keyURL = dir.appendingPathComponent("credentials.key")
        let store = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .keyFile(keyURL))

        try store.set("secret-login-pw", serverKey: "tcp:mac9:548", kind: .loginPassword)
        try store.set("secret-vol-pw", serverKey: "tcp:mac9:548", kind: .volumePassword)
        try store.setSecret("afp-admin-pw", forKey: "afp.admin")

        // Verify permissions are strictly 0600 on both vault and key files.
        let vaultAttrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let keyAttrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        let vaultMode = (vaultAttrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        let keyMode = (keyAttrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect(vaultMode == 0o600)
        #expect(keyMode == 0o600)

        // Plaintext secret must never appear on disk in the encrypted vault.
        let rawBytes = try Data(contentsOf: vaultURL)
        #expect(!rawBytes.contains(Data("secret-login-pw".utf8)))
        #expect(!rawBytes.contains(Data("afp-admin-pw".utf8)))

        // Fresh instance using the same files reads back all secrets.
        let reloaded = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .keyFile(keyURL))
        #expect(reloaded.get(serverKey: "tcp:mac9:548", kind: .loginPassword) == "secret-login-pw")
        #expect(reloaded.get(serverKey: "tcp:mac9:548", kind: .volumePassword) == "secret-vol-pw")
        #expect(try reloaded.getSecret(forKey: "afp.admin") == "afp-admin-pw")
        #expect(try reloaded.listSecretKeys().contains("afp.admin"))

        // Remove server secrets and verify removal.
        try reloaded.removeAll(serverKey: "tcp:mac9:548")
        #expect(reloaded.get(serverKey: "tcp:mac9:548", kind: .loginPassword) == "")
        #expect(reloaded.get(serverKey: "tcp:mac9:548", kind: .volumePassword) == "")
        #expect(try reloaded.getSecret(forKey: "afp.admin") == "afp-admin-pw")
    }

    @Test("Detects tampered vault ciphertext and wrong keys")
    func tamperAndWrongKeyDetection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultURL = dir.appendingPathComponent("credentials.enc")
        let key1 = SymmetricKey(size: .bits256)
        let key2 = SymmetricKey(size: .bits256)

        let store1 = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .symmetricKey(key1))
        try store1.setSecret("top-secret", forKey: "k1")

        // Wrong key must throw authenticationFailed.
        let store2 = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .symmetricKey(key2))
        #expect(throws: EncryptedCredentialStoreError.self) {
            _ = try store2.getSecret(forKey: "k1")
        }

        // Flipping a single byte in the ciphertext must fail Poly1305 verification.
        var tampered = try Data(contentsOf: vaultURL)
        tampered[tampered.count - 5] ^= 0xFF
        try tampered.write(to: vaultURL)
        #expect(throws: EncryptedCredentialStoreError.self) {
            _ = try store1.getSecret(forKey: "k1")
        }
    }

    @Test("Supports passphrase HKDF-SHA256 derivation and hex/base64 key parsing")
    func passphraseAndKeyParsing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vaultURL = dir.appendingPathComponent("passphrase.enc")
        let store = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .passphrase("studio-pi-pass"))
        try store.setSecret("arap-user-pw", forKey: "arap.alice")

        let good = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .passphrase("studio-pi-pass"))
        #expect(try good.getSecret(forKey: "arap.alice") == "arap-user-pw")

        let bad = EncryptedFileCredentialStore(vaultURL: vaultURL, keySource: .passphrase("wrong-pass"))
        #expect(throws: EncryptedCredentialStoreError.self) {
            _ = try bad.getSecret(forKey: "arap.alice")
        }

        let hexKey = String(repeating: "ab", count: 32)
        let parsedHex = try EncryptedFileCredentialStore.parseSymmetricKey(hexKey)
        #expect(parsedHex.bitCount == 256)

        let b64Key = Data(repeating: 0x42, count: 32).base64EncodedString()
        let parsedB64 = try EncryptedFileCredentialStore.parseSymmetricKey(b64Key)
        #expect(parsedB64.bitCount == 256)
    }

    @Test("PBKDF2-HMAC-SHA256 gives the published results")
    func pbkdf2Vectors() {
        // RFC 7914 section 11, first 32 bytes of each output.
        let vectors: [(String, String, Int, String)] = [
            ("passwd", "salt", 1, "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc"),
            ("Password", "NaCl", 80_000, "4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56"),
        ]
        for (password, salt, iterations, expected) in vectors {
            let key = EncryptedFileCredentialStore.pbkdf2SHA256(
                password: Data(password.utf8), salt: Data(salt.utf8), iterations: iterations
            )
            #expect(key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } == expected)
        }
    }

    @Test("A passphrase vault uses PBKDF2, and one from an earlier version still opens")
    func passphraseVaultVersions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vault.enc")

        // Mode 0x01: HKDF-SHA256, written byte for byte as the earlier version did.
        let salt = Data(repeating: 7, count: 32)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data("pass".utf8)), salt: salt,
            info: Data("AfterTalk-EncryptedCredentialStore-v1".utf8), outputByteCount: 32
        )
        let header = Data("AFTCRED1".utf8) + Data([1, 1]) + salt
        let box = try ChaChaPoly.seal(Data(#"{"secrets":{"k":"old"},"version":1}"#.utf8), using: key, authenticating: header)
        try (header + Data(box.nonce) + box.ciphertext + box.tag).write(to: url)

        let store = EncryptedFileCredentialStore(vaultURL: url, keySource: .passphrase("pass"))
        #expect(try store.getSecret(forKey: "k") == "old")
        try store.setSecret("new", forKey: "k2")
        #expect(try Data(contentsOf: url)[9] == 2)
        let reopened = EncryptedFileCredentialStore(vaultURL: url, keySource: .passphrase("pass"))
        #expect(try reopened.getSecret(forKey: "k") == "old")
        #expect(try reopened.getSecret(forKey: "k2") == "new")
    }

    @Test("Two stores that write at the same time lose no secret")
    func concurrentWriters() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("vault.enc")
        let key = SymmetricKey(size: .bits256)
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<4 {
                group.addTask {
                    let store = EncryptedFileCredentialStore(vaultURL: url, keySource: .symmetricKey(key))
                    for n in 0..<10 { try? store.setSecret("v", forKey: "\(writer)-\(n)") }
                }
            }
        }
        let keys = try EncryptedFileCredentialStore(vaultURL: url, keySource: .symmetricKey(key)).listSecretKeys()
        #expect(keys.count == 40)
    }
}

#endif
