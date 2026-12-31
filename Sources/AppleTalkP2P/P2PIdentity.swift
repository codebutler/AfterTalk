// P2PIdentity.swift
// AppleTalkP2P
//
// Persistent Ed25519/X25519 node identity, Bech32 `aft1...` peer codes,
// short fingerprints (A7F2-91C4), passphrase-protected Export/Import,
// pure-Swift BIP-340 secp256k1 Nostr relay event signing, and NIP-13 PoW.

#if !os(WASI)

public import Foundation
public import Crypto
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#else

public import Foundation
import Utilities

#endif

// MARK: - Errors

public enum P2PIdentityError: Error, LocalizedError, Sendable {
    case invalidPeerCode(String)
    /// Has no copy of the input, because an invite link holds a one-time secret and errors get logged.
    case unreadablePeerReference
    /// A manual WebRTC pairing code of the Web Demo that cannot be read.
    case unreadablePairingCode
    case invalidKeyLength
    case invalidBackupFormat
    case wrongBackupPassphrase
    case signatureFailed
    /// An identity file exists but cannot be read or decoded; it is left untouched.
    case unreadableIdentityFile(String)
    case unavailableOnWASI(String)
    /// The peer is on another protocol version (`docs/P2P_PROTOCOL.md` §3.0).
    case incompatibleVersion(P2PVersionProblem)

    public var errorDescription: String? {
        switch self {
        case .invalidPeerCode(let s): return "Invalid AfterTalk peer code: '\(s)'"
        case .unreadablePeerReference: return "This is not a valid AfterTalk peer code or invite link."
        case .unreadablePairingCode: return "This is not a valid AfterTalk pairing code."
        case .invalidKeyLength: return "Expected a 32-byte Ed25519 key."
        case .invalidBackupFormat: return "Corrupted or unsupported identity backup file."
        case .wrongBackupPassphrase: return "Incorrect passphrase for identity backup."
        case .signatureFailed: return "Cryptographic signature operation failed."
        case .unreadableIdentityFile(let path):
            return "The P2P identity file '\(path)' cannot be read or is damaged. Restore it from a backup, or move it away to start with a new peer code."
        case .unavailableOnWASI(let msg): return msg
        case .incompatibleVersion(let problem): return problem.message
        }
    }
}

// MARK: - Bech32 Encoding (`aft1...`)

public enum Bech32 {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let charsetRev: [Character: UInt8] = {
        var map: [Character: UInt8] = [:]
        for (i, c) in charset.enumerated() { map[c] = UInt8(i) }
        return map
    }()
    private static let generator: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        var chk: UInt32 = 1
        for v in values {
            let b = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where ((b >> i) & 1) != 0 {
                chk ^= generator[i]
            }
        }
        return chk
    }

    private static func hrpExpand(_ hrp: String) -> [UInt8] {
        var ret: [UInt8] = []
        for u in hrp.utf8 { ret.append(u >> 5) }
        ret.append(0)
        for u in hrp.utf8 { ret.append(u & 31) }
        return ret
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int, pad: Bool) -> [UInt8]? {
        var acc = 0
        var bits = 0
        var ret: [UInt8] = []
        let maxv = (1 << to) - 1
        for value in data {
            acc = (acc << from) | Int(value)
            bits += from
            while bits >= to {
                bits -= to
                ret.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 {
                ret.append(UInt8((acc << (to - bits)) & maxv))
            }
        } else if bits >= from || ((acc << (to - bits)) & maxv) != 0 {
            return nil
        }
        return ret
    }

    public static func encode(hrp: String, data: Data) -> String {
        let words = convertBits(Array(data), from: 8, to: 5, pad: true) ?? []
        let values = hrpExpand(hrp) + words + [0, 0, 0, 0, 0, 0]
        let mod = polymod(values) ^ 1
        var checksum: [UInt8] = []
        for i in 0..<6 {
            checksum.append(UInt8((mod >> (5 * (5 - i))) & 31))
        }
        let combined = words + checksum
        return hrp + "1" + String(combined.map { charset[Int($0)] })
    }

    public static func decode(_ encoded: String) -> (hrp: String, data: Data)? {
        let lower = encoded.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let sep = lower.lastIndex(of: "1") else { return nil }
        let hrp = String(lower[..<sep])
        let dataPart = lower[lower.index(after: sep)...]
        guard !hrp.isEmpty, dataPart.count >= 6 else { return nil }

        var values: [UInt8] = []
        for ch in dataPart {
            guard let v = charsetRev[ch] else { return nil }
            values.append(v)
        }
        guard polymod(hrpExpand(hrp) + values) == 1 else { return nil }
        let payloadWords = Array(values.dropLast(6))
        guard let bytes = convertBits(payloadWords, from: 5, to: 8, pad: false) else { return nil }
        return (hrp, Data(bytes))
    }
}

// MARK: - Parsed Peer Code / Invite URI

public struct ParsedPeerReference: Equatable, Sendable {
    /// Lowercase 64-char hex Ed25519 public key (canonical Peer ID).
    public let peerID: String
    /// Raw 32-byte Ed25519 public key.
    public let signingPublicKey: Data
    /// Raw 32-byte X25519 encryption public key (included in full peer codes & invite URIs).
    public let encryptionPublicKey: Data?
    /// Optional single-use auto-approve invite token.
    public let inviteToken: String?
    /// Optional friendly display name hint carried in URI.
    public let displayNameHint: String?

    public init(
        peerID: String,
        signingPublicKey: Data,
        encryptionPublicKey: Data? = nil,
        inviteToken: String? = nil,
        displayNameHint: String? = nil
    ) {
        self.peerID = peerID
        self.signingPublicKey = signingPublicKey
        self.encryptionPublicKey = encryptionPublicKey
        self.inviteToken = inviteToken
        self.displayNameHint = displayNameHint
    }
}

#if !os(WASI)

// MARK: - NodeIdentity

/// Persistent cryptographic identity for an AfterTalk P2P node.
/// Stores a single 32-byte Ed25519 seed and deterministically derives the companion
/// X25519 encryption key via HKDF-SHA256 so backup/restore is a single key.
public struct NodeIdentity: Sendable, Equatable {
    /// 32-byte raw Ed25519 private seed.
    public let seed: Data
    /// 32-byte Ed25519 public key.
    public let signingPublicKey: Data
    /// 32-byte X25519 public key (for sealed Trust Inbox & pairwise signaling ECDH).
    public let encryptionPublicKey: Data

    /// Canonical lowercase hex peer ID (64 chars = Ed25519 public key hex).
    public var peerID: String { signingPublicKey.p2pHexString }

    /// Human-verifiable short fingerprint (e.g., `"A7F2-91C4"`).
    public var fingerprint: String { Self.fingerprint(for: signingPublicKey) }

    /// Compact Bech32 peer code (`aft1...`) encoding both 32-byte Ed25519 + 32-byte X25519 pubkeys.
    public var peerCode: String {
        var payload = Data()
        payload.append(signingPublicKey)
        payload.append(encryptionPublicKey)
        return Bech32.encode(hrp: "aft", data: payload)
    }

    /// Shareable URI (`aftertalk://peer/aft1...`).
    public var peerURI: String { "aftertalk://peer/\(peerCode)" }

    /// Deterministic collision-resistant virtual AppleTalk network (10000...64999)
    /// derived from `SHA-256(signingPublicKey)` for non-bridged P2P nodes.
    public var defaultVirtualNetwork: UInt16 {
        Self.defaultVirtualNetwork(for: signingPublicKey)
    }

    /// Deterministic virtual AppleTalk node ID (1...253) derived from `SHA-256(signingPublicKey)`.
    public var defaultVirtualNode: UInt8 {
        Self.defaultVirtualNode(for: signingPublicKey)
    }

    public init(seed: Data? = nil) throws {
        let rawSeed: Data
        if let seed {
            guard seed.count == 32 else { throw P2PIdentityError.invalidKeyLength }
            rawSeed = seed
        } else {
            let key = Curve25519.Signing.PrivateKey()
            rawSeed = key.rawRepresentation
        }
        let signing = try Curve25519.Signing.PrivateKey(rawRepresentation: rawSeed)
        let x25519Seed = Self.deriveEncryptionSeed(from: rawSeed)
        let agreement = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x25519Seed)
        self.seed = rawSeed
        self.signingPublicKey = signing.publicKey.rawRepresentation
        self.encryptionPublicKey = agreement.publicKey.rawRepresentation
    }

    public func signingPrivateKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    public func encryptionPrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.deriveEncryptionSeed(from: seed))
    }

    public func sign(_ message: Data) throws -> Data {
        let key = try signingPrivateKey()
        return try key.signature(for: message)
    }

    public static func verify(signature: Data, for message: Data, publicKey: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
    }

    /// Derive shared 32-byte pairwise symmetric key `K_AB = HKDF-SHA256(X25519(myPriv, peerEncPub), info)`.
    public func derivePairwiseKey(peerEncryptionPublicKey: Data, info: String = "aftertalk.pair.v1") throws -> SymmetricKey {
        let myKey = try encryptionPrivateKey()
        let theirKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEncryptionPublicKey)
        let secret = try myKey.sharedSecretFromKeyAgreement(with: theirKey)
        return secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("aftertalk.p2p.salt.v1".utf8),
            sharedInfo: Data(info.utf8),
            outputByteCount: 32
        )
    }

    /// X25519 ephemeral sealed box encryption (sender uses ephemeral keypair so relays
    /// cannot link sender identity; authenticated inner Ed25519 signature verifies sender).
    /// Wire format: `[32B ephemeral X25519 pub][12B nonce][ciphertext][16B GCM tag]`.
    public static func seal(plaintext: Data, toRecipientEncryptionKey recipientPub: Data) throws -> Data {
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let theirPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPub)
        let shared = try eph.sharedSecretFromKeyAgreement(with: theirPub)
        let sym = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: eph.publicKey.rawRepresentation + recipientPub,
            sharedInfo: Data("aftertalk.inbox.v1".utf8),
            outputByteCount: 32
        )
        let sealed = try AES.GCM.seal(plaintext, using: sym)
        var out = Data()
        out.append(eph.publicKey.rawRepresentation)
        out.append(sealed.combined!)
        return out
    }

    /// Decrypt an ephemeral X25519 sealed box produced by `seal(...)`.
    public func unseal(_ ciphertext: Data) throws -> Data {
        guard ciphertext.count > 32 + 12 + 16 else {
            throw P2PIdentityError.invalidBackupFormat
        }
        let ephPubData = Data(ciphertext.prefix(32))
        let combined = Data(ciphertext.dropFirst(32))
        let ephPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephPubData)
        let myKey = try encryptionPrivateKey()
        let shared = try myKey.sharedSecretFromKeyAgreement(with: ephPub)
        let sym = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: ephPubData + encryptionPublicKey,
            sharedInfo: Data("aftertalk.inbox.v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.SealedBox(combined: combined)
        return try AES.GCM.open(box, using: sym)
    }

    /// Build a single-use invite URI carrying our peer code and one-time auto-approve token.
    public func inviteURI(token: String, displayName: String? = nil) -> String {
        var comps = URLComponents()
        comps.scheme = "aftertalk"
        comps.host = "peer"
        comps.path = "/\(peerCode)"
        var items = [URLQueryItem(name: "invite", value: token)]
        if let displayName, !displayName.isEmpty {
            items.append(URLQueryItem(name: "name", value: displayName))
        }
        comps.queryItems = items
        return comps.string ?? "aftertalk://peer/\(peerCode)?invite=\(token)"
    }

    /// Parse a Bech32 peer code (`aft1...`), hex pubkey, or `aftertalk://peer/...` invite URI.
    public static func parsePeerReference(_ raw: String) throws -> ParsedPeerReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw P2PIdentityError.unreadablePeerReference }

        var codePart = trimmed
        var inviteToken: String?
        var nameHint: String?

        if trimmed.lowercased().hasPrefix("aftertalk://") {
            guard let comps = URLComponents(string: trimmed) else {
                throw P2PIdentityError.unreadablePeerReference
            }
            let pathToken = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if comps.host?.lowercased() == "peer" && !pathToken.isEmpty {
                codePart = pathToken
            } else if let host = comps.host, !host.isEmpty {
                codePart = host
            } else {
                throw P2PIdentityError.unreadablePeerReference
            }
            inviteToken = comps.queryItems?.first(where: { $0.name == "invite" })?.value
            nameHint = comps.queryItems?.first(where: { $0.name == "name" })?.value
        }

        if let decoded = Bech32.decode(codePart), decoded.hrp == "aft" {
            if decoded.data.count == 64 {
                let signPub = Data(decoded.data.prefix(32))
                let encPub = Data(decoded.data.suffix(32))
                return ParsedPeerReference(
                    peerID: signPub.p2pHexString,
                    signingPublicKey: signPub,
                    encryptionPublicKey: encPub,
                    inviteToken: inviteToken,
                    displayNameHint: nameHint
                )
            } else if decoded.data.count == 32 {
                let signPub = decoded.data
                return ParsedPeerReference(
                    peerID: signPub.p2pHexString,
                    signingPublicKey: signPub,
                    encryptionPublicKey: nil,
                    inviteToken: inviteToken,
                    displayNameHint: nameHint
                )
            }
        }

        if let hexData = Data(p2pHexString: codePart), hexData.count == 32 {
            return ParsedPeerReference(
                peerID: hexData.p2pHexString,
                signingPublicKey: hexData,
                encryptionPublicKey: nil,
                inviteToken: inviteToken,
                displayNameHint: nameHint
            )
        }

        throw P2PIdentityError.unreadablePeerReference
    }

    /// Short uppercase fingerprint `XXXX-XXXX` for visual verification.
    public static func fingerprint(for signingPublicKey: Data) -> String {
        let hash = Array(SHA256.hash(data: signingPublicKey))
        let hi = String(format: "%02X%02X", hash[0], hash[1])
        let lo = String(format: "%02X%02X", hash[2], hash[3])
        return "\(hi)-\(lo)"
    }

    public static func fingerprint(forPeerID peerID: String) -> String {
        if let data = Data(p2pHexString: peerID), data.count == 32 {
            return fingerprint(for: data)
        }
        return String(peerID.prefix(8)).uppercased()
    }

    /// Deterministic virtual AppleTalk network (10000...64999) for a peer's Ed25519 pubkey.
    public static func defaultVirtualNetwork(for signingPublicKey: Data) -> UInt16 {
        let hash = Array(SHA256.hash(data: Data("aftertalk.net.v1:".utf8) + signingPublicKey))
        let raw = (UInt16(hash[0]) << 8) | UInt16(hash[1])
        return 10000 + (raw % 55000)
    }

    /// Deterministic virtual AppleTalk node ID (1...253) for a peer's Ed25519 pubkey.
    public static func defaultVirtualNode(for signingPublicKey: Data) -> UInt8 {
        let hash = Array(SHA256.hash(data: Data("aftertalk.node.v1:".utf8) + signingPublicKey))
        return 1 + (hash[0] % 253)
    }

    // MARK: - Passphrase-Protected Export / Import (PBKDF2-HMAC-SHA256 + AES-256-GCM)

    private struct EncryptedIdentityBackup: Codable {
        let version: Int
        let kdf: String
        let iterations: Int
        let saltHex: String
        let ciphertextHex: String
        let fingerprint: String
    }

    public func exportEncryptedBackup(passphrase: String) throws -> Data {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let iterations = 100_000
        let key = Self.pbkdf2HMACSHA256(password: Data(passphrase.utf8), salt: salt, iterations: iterations, keyByteCount: 32)
        let sealed = try AES.GCM.seal(seed, using: SymmetricKey(data: key))
        let backup = EncryptedIdentityBackup(
            version: 1,
            kdf: "pbkdf2-hmac-sha256",
            iterations: iterations,
            saltHex: salt.p2pHexString,
            ciphertextHex: sealed.combined!.p2pHexString,
            fingerprint: fingerprint
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    public static func importEncryptedBackup(_ data: Data, passphrase: String) throws -> NodeIdentity {
        guard let backup = try? JSONDecoder().decode(EncryptedIdentityBackup.self, from: data),
              backup.version == 1,
              let salt = Data(p2pHexString: backup.saltHex),
              let combined = Data(p2pHexString: backup.ciphertextHex) else {
            throw P2PIdentityError.invalidBackupFormat
        }
        let key = pbkdf2HMACSHA256(
            password: Data(passphrase.utf8),
            salt: salt,
            iterations: max(1, min(backup.iterations, 1_000_000)),
            keyByteCount: 32
        )
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            let seed = try AES.GCM.open(box, using: SymmetricKey(data: key))
            return try NodeIdentity(seed: seed)
        } catch {
            throw P2PIdentityError.wrongBackupPassphrase
        }
    }

    // MARK: - Local File Persistence

    private struct StoredIdentityFile: Codable {
        static let currentVersion = 1

        let version: Int
        let seedHex: String
    }

    public static var defaultStorageURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("p2p_identity.json")
    }

    public static func loadOrCreate(at url: URL = defaultStorageURL) throws -> NodeIdentity {
        if FileManager.default.fileExists(atPath: url.path) {
            // Creating a new identity over an unreadable file would silently cut the user off
            // from every peer that trusts the old one.
            guard let data = try? Data(contentsOf: url),
                  let stored = try? JSONDecoder().decode(StoredIdentityFile.self, from: data),
                  stored.version == StoredIdentityFile.currentVersion,
                  let seed = Data(p2pHexString: stored.seedHex),
                  seed.count == 32 else {
                throw P2PIdentityError.unreadableIdentityFile(url.path)
            }
            return try NodeIdentity(seed: seed)
        }
        let identity = try NodeIdentity()
        try identity.save(to: url)
        return identity
    }

    public func save(to url: URL = defaultStorageURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stored = StoredIdentityFile(version: StoredIdentityFile.currentVersion, seedHex: seed.p2pHexString)
        let data = try JSONEncoder().encode(stored)
        try PrivateFile.write(data, to: url)
    }

    // MARK: - Helpers

    private static func deriveEncryptionSeed(from ed25519Seed: Data) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ed25519Seed),
            salt: Data("aftertalk.x25519.v1".utf8),
            info: Data("encryption-key".utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// RFC 2898 §5.2 / NIST SP 800-132 PBKDF2-HMAC-SHA256 key derivation.
    ///
    /// Uses Apple's hardware-accelerated `CCKeyDerivationPBKDF` on Darwin so 100,000-iteration
    /// backup export/import completes in ~15 ms even in unoptimized Debug builds instead of
    /// pinning a Swift cooperative thread for ~800 ms. Falls back to a zero-allocation
    /// SwiftCrypto HMAC-SHA256 implementation on Linux.
    public static func pbkdf2HMACSHA256(password: Data, salt: Data, iterations: Int, keyByteCount: Int) -> Data {
        guard iterations > 0, keyByteCount > 0 else { return Data() }
        #if canImport(CommonCrypto)
        var derivedBytes = [UInt8](repeating: 0, count: keyByteCount)
        let passwordBytes = [UInt8](password)
        let saltBytes = [UInt8](salt)
        let status: Int32 = passwordBytes.withUnsafeBytes { pwBuf in
            saltBytes.withUnsafeBytes { saltBuf in
                derivedBytes.withUnsafeMutableBytes { outBuf in
                    let pwPtr = pwBuf.bindMemory(to: Int8.self).baseAddress
                    let saltPtr = saltBuf.bindMemory(to: UInt8.self).baseAddress
                    let outPtr = outBuf.bindMemory(to: UInt8.self).baseAddress
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr,
                        passwordBytes.count,
                        saltPtr,
                        saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outPtr,
                        keyByteCount
                    )
                }
            }
        }
        if status == kCCSuccess {
            return Data(derivedBytes)
        }
        #endif

        let hashLen = 32
        let blocks = (keyByteCount + hashLen - 1) / hashLen
        let hmacKey = SymmetricKey(data: password)
        var derived = [UInt8]()
        derived.reserveCapacity(blocks * hashLen)
        var uBuf = [UInt8](repeating: 0, count: hashLen)
        var tBuf = [UInt8](repeating: 0, count: hashLen)

        for blockIndex in 1...blocks {
            var blockSalt = [UInt8](salt)
            let be = UInt32(blockIndex).bigEndian
            withUnsafeBytes(of: be) { blockSalt.append(contentsOf: $0) }
            let mac1 = HMAC<SHA256>.authenticationCode(for: blockSalt, using: hmacKey)
            mac1.withUnsafeBytes { raw in
                for i in 0..<hashLen {
                    let b = raw[i]
                    uBuf[i] = b
                    tBuf[i] = b
                }
            }
            if iterations > 1 {
                for _ in 2...iterations {
                    let mac = HMAC<SHA256>.authenticationCode(for: uBuf, using: hmacKey)
                    mac.withUnsafeBytes { raw in
                        for i in 0..<hashLen {
                            let b = raw[i]
                            uBuf[i] = b
                            tBuf[i] ^= b
                        }
                    }
                }
            }
            derived.append(contentsOf: tBuf)
        }
        return Data(derived.prefix(keyByteCount))
    }
}

// MARK: - NIP-13 Proof of Work (Anti-Spam for Directory & Trust Requests)

public enum NIP13PoW {
    /// Count leading zero bits in a 32-byte SHA-256 digest.
    public static func leadingZeroBits(in digest: Data) -> Int {
        var bits = 0
        for byte in digest {
            if byte == 0 {
                bits += 8
            } else {
                bits += byte.leadingZeroBitCount
                break
            }
        }
        return bits
    }

    /// Mine a lightweight nonce so `SHA256(payload + ":" + nonce)` has at least `difficulty` leading zero bits.
    /// At `difficulty = 12` (~4K hashes), takes < 5ms on modern CPUs; at `16` (~65K hashes), ~35ms.
    public static func mine(payload: Data, difficulty: Int) -> UInt64 {
        guard difficulty > 0 else { return 0 }
        var nonce: UInt64 = 0
        while true {
            var buf = payload
            buf.append(contentsOf: ":\(nonce)".utf8)
            let digest = Data(SHA256.hash(data: buf))
            if leadingZeroBits(in: digest) >= difficulty {
                return nonce
            }
            nonce &+= 1
        }
    }

    public static func verify(payload: Data, nonce: UInt64, difficulty: Int) -> Bool {
        guard difficulty > 0 else { return true }
        var buf = payload
        buf.append(contentsOf: ":\(nonce)".utf8)
        let digest = Data(SHA256.hash(data: buf))
        return leadingZeroBits(in: digest) >= difficulty
    }
}

// MARK: - Pure-Swift BIP-340 secp256k1 Schnorr Signer (Outer Nostr NIP-01 Relay Envelopes)

/// Minimal self-contained BIP-340 secp256k1 Schnorr signer for outer Nostr NIP-01 events
/// so real public Nostr relays (`wss://nos.lol`, `wss://relay.damus.io`, etc.) accept our
/// signaling events with zero external C dependencies.
public enum Secp256k1Schnorr {
    /// 256-bit unsigned integer stored as 4 little-endian `UInt64` limbs.
    struct U256: Equatable {
        var l0: UInt64
        var l1: UInt64
        var l2: UInt64
        var l3: UInt64

        static let zero = U256(0, 0, 0, 0)
        static let one = U256(1, 0, 0, 0)

        // secp256k1 field prime p = 2^256 - 2^32 - 977
        static let p = U256(0xFFFFFFFEFFFFFC2F, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF)
        // secp256k1 group order n
        static let n = U256(0xBFD25E8CD0364141, 0xBAAEDCE6AF48A03B, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF)
        // Generator G = (gx, gy)
        static let gx = U256(0x59F2815B16F81798, 0x029BFCDB2DCE28D9, 0x55A06295CE870B07, 0x79BE667EF9DCBBAC)
        static let gy = U256(0x9C47D08FFB10D4B8, 0xFD17B448A6855419, 0x5DA4FBFC0E1108A8, 0x483ADA7726A3C465)

        init(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64) {
            self.l0 = l0; self.l1 = l1; self.l2 = l2; self.l3 = l3
        }

        init(bigEndianBytes data: Data) {
            let b = Array(data.prefix(32))
            func load(_ off: Int) -> UInt64 {
                var v: UInt64 = 0
                for i in 0..<8 {
                    let idx = off + i
                    v = (v << 8) | UInt64(idx < b.count ? b[idx] : 0)
                }
                return v
            }
            self.l3 = load(0)
            self.l2 = load(8)
            self.l1 = load(16)
            self.l0 = load(24)
        }

        var bigEndianData: Data {
            var out = Data(count: 32)
            func store(_ v: UInt64, at off: Int) {
                for i in 0..<8 {
                    out[off + i] = UInt8((v >> ((7 - i) * 8)) & 0xFF)
                }
            }
            store(l3, at: 0)
            store(l2, at: 8)
            store(l1, at: 16)
            store(l0, at: 24)
            return out
        }

        var isZero: Bool { l0 == 0 && l1 == 0 && l2 == 0 && l3 == 0 }
        var isEven: Bool { (l0 & 1) == 0 }

        func bit(_ index: Int) -> Bool {
            let limb = index >> 6
            let shift = index & 63
            switch limb {
            case 0: return ((l0 >> shift) & 1) != 0
            case 1: return ((l1 >> shift) & 1) != 0
            case 2: return ((l2 >> shift) & 1) != 0
            case 3: return ((l3 >> shift) & 1) != 0
            default: return false
            }
        }

        static func >= (a: U256, b: U256) -> Bool {
            if a.l3 != b.l3 { return a.l3 > b.l3 }
            if a.l2 != b.l2 { return a.l2 > b.l2 }
            if a.l1 != b.l1 { return a.l1 > b.l1 }
            return a.l0 >= b.l0
        }

        static func addWithCarry(_ a: U256, _ b: U256) -> (U256, Bool) {
            let (r0, c0) = a.l0.addingReportingOverflow(b.l0)
            let (t1, c1a) = a.l1.addingReportingOverflow(b.l1)
            let (r1, c1b) = t1.addingReportingOverflow(c0 ? 1 : 0)
            let c1 = c1a || c1b
            let (t2, c2a) = a.l2.addingReportingOverflow(b.l2)
            let (r2, c2b) = t2.addingReportingOverflow(c1 ? 1 : 0)
            let c2 = c2a || c2b
            let (t3, c3a) = a.l3.addingReportingOverflow(b.l3)
            let (r3, c3b) = t3.addingReportingOverflow(c2 ? 1 : 0)
            return (U256(r0, r1, r2, r3), c3a || c3b)
        }

        static func subWithBorrow(_ a: U256, _ b: U256) -> (U256, Bool) {
            let (r0, b0) = a.l0.subtractingReportingOverflow(b.l0)
            let (t1, b1a) = a.l1.subtractingReportingOverflow(b.l1)
            let (r1, b1b) = t1.subtractingReportingOverflow(b0 ? 1 : 0)
            let b1 = b1a || b1b
            let (t2, b2a) = a.l2.subtractingReportingOverflow(b.l2)
            let (r2, b2b) = t2.subtractingReportingOverflow(b1 ? 1 : 0)
            let b2 = b2a || b2b
            let (t3, b3a) = a.l3.subtractingReportingOverflow(b.l3)
            let (r3, b3b) = t3.subtractingReportingOverflow(b2 ? 1 : 0)
            return (U256(r0, r1, r2, r3), b3a || b3b)
        }

        static func modAdd(_ a: U256, _ b: U256, mod m: U256) -> U256 {
            let (sum, carry) = addWithCarry(a, b)
            if carry || sum >= m {
                return subWithBorrow(sum, m).0
            }
            return sum
        }

        static func modSub(_ a: U256, _ b: U256, mod m: U256) -> U256 {
            let (diff, borrow) = subWithBorrow(a, b)
            if borrow {
                return addWithCarry(diff, m).0
            }
            return diff
        }

        /// Multiply `a * b mod m`.
        ///
        /// Fast path for secp256k1's field prime `p = 2^256 - 2^32 - 977` (SEC 2 v2 §2.4.1):
        /// computes the exact 512-bit schoolbook product via 16 `UInt64.multipliedFullWidth`
        /// limb products and folds the upper 256 bits using `2^256 ≡ 0x1_0000_03D1 (mod p)`.
        /// Eliminates ~256 iterations of bit-by-bit shift-add per field multiply (~40× faster
        /// in Debug builds so BIP-340 Nostr signing never stalls Swift's cooperative pool).
        static func modMul(_ a: U256, _ b: U256, mod m: U256) -> U256 {
            if m == U256.p {
                return mulModP(a, b)
            }
            var res = U256.zero
            var addend = a >= m ? subWithBorrow(a, m).0 : a
            for i in 0..<256 {
                if b.bit(i) {
                    res = modAdd(res, addend, mod: m)
                }
                addend = modAdd(addend, addend, mod: m)
            }
            return res
        }

        /// Exact 256×256 -> 512-bit multiply followed by secp256k1 prime `p = 2^256 - 2^32 - 977`
        /// pseudo-Mersenne reduction (`2^256 ≡ 0x1_0000_03D1 mod p`).
        private static func mulModP(_ a: U256, _ b: U256) -> U256 {
            let a0 = a.l0, a1 = a.l1, a2 = a.l2, a3 = a.l3
            let b0 = b.l0, b1 = b.l1, b2 = b.l2, b3 = b.l3

            // Row 0: a0 * b[0..3]
            let (m00h, p0) = a0.multipliedFullWidth(by: b0)
            let (m01h, m01l) = a0.multipliedFullWidth(by: b1)
            let (p1a, c01) = m01l.addingReportingOverflow(m00h)
            let (m02h, m02l) = a0.multipliedFullWidth(by: b2)
            let (s02, c02a) = m02l.addingReportingOverflow(m01h)
            let (p2a, c02b) = s02.addingReportingOverflow(c01 ? 1 : 0)
            let (m03h, m03l) = a0.multipliedFullWidth(by: b3)
            let (s03, c03a) = m03l.addingReportingOverflow(m02h)
            let (p3a, c03b) = s03.addingReportingOverflow((c02a ? 1 : 0) &+ (c02b ? 1 : 0))
            let p4a = m03h &+ (c03a ? 1 : 0) &+ (c03b ? 1 : 0)

            // Helper to accumulate a_i * b[0..3] into 5 limbs (r0, r1, r2, r3, r4)
            @inline(__always)
            func macRow(
                _ ai: UInt64,
                _ r0: UInt64, _ r1: UInt64, _ r2: UInt64, _ r3: UInt64
            ) -> (UInt64, UInt64, UInt64, UInt64, UInt64) {
                let (h0, l0) = ai.multipliedFullWidth(by: b0)
                let (o0, k0) = r0.addingReportingOverflow(l0)
                var carry = h0 &+ (k0 ? 1 : 0)

                let (h1, l1) = ai.multipliedFullWidth(by: b1)
                let (t1, k1a) = r1.addingReportingOverflow(l1)
                let (o1, k1b) = t1.addingReportingOverflow(carry)
                carry = h1 &+ (k1a ? 1 : 0) &+ (k1b ? 1 : 0)

                let (h2, l2) = ai.multipliedFullWidth(by: b2)
                let (t2, k2a) = r2.addingReportingOverflow(l2)
                let (o2, k2b) = t2.addingReportingOverflow(carry)
                carry = h2 &+ (k2a ? 1 : 0) &+ (k2b ? 1 : 0)

                let (h3, l3) = ai.multipliedFullWidth(by: b3)
                let (t3, k3a) = r3.addingReportingOverflow(l3)
                let (o3, k3b) = t3.addingReportingOverflow(carry)
                let o4 = h3 &+ (k3a ? 1 : 0) &+ (k3b ? 1 : 0)
                return (o0, o1, o2, o3, o4)
            }

            let (p1, p2b, p3b, p4b, p5a) = macRow(a1, p1a, p2a, p3a, p4a)
            let (p2, p3c, p4c, p5b, p6a) = macRow(a2, p2b, p3b, p4b, p5a)
            let (p3, p4, p5, p6, p7) = macRow(a3, p3c, p4c, p5b, p6a)

            // Fold upper 256 bits (p4..p7) * c where c = 2^32 + 977 = 0x1_0000_03D1
            let c: UInt64 = 0x1_0000_03D1
            let (fh0, fl0) = p4.multipliedFullWidth(by: c)
            let (s0, sc0) = p0.addingReportingOverflow(fl0)
            var fc = fh0 &+ (sc0 ? 1 : 0)

            let (fh1, fl1) = p5.multipliedFullWidth(by: c)
            let (t1, sc1a) = p1.addingReportingOverflow(fl1)
            let (s1, sc1b) = t1.addingReportingOverflow(fc)
            fc = fh1 &+ (sc1a ? 1 : 0) &+ (sc1b ? 1 : 0)

            let (fh2, fl2) = p6.multipliedFullWidth(by: c)
            let (t2, sc2a) = p2.addingReportingOverflow(fl2)
            let (s2, sc2b) = t2.addingReportingOverflow(fc)
            fc = fh2 &+ (sc2a ? 1 : 0) &+ (sc2b ? 1 : 0)

            let (fh3, fl3) = p7.multipliedFullWidth(by: c)
            let (t3, sc3a) = p3.addingReportingOverflow(fl3)
            let (s3, sc3b) = t3.addingReportingOverflow(fc)
            let ov = fh3 &+ (sc3a ? 1 : 0) &+ (sc3b ? 1 : 0)

            // Fold remaining overflow `ov * 2^256 ≡ ov * c (mod p)` (ov <= 2^33 -> ov*c < 2^66)
            let (ovH, ovL) = ov.multipliedFullWidth(by: c)
            let (r0, rc0) = s0.addingReportingOverflow(ovL)
            let (u1, rc1a) = s1.addingReportingOverflow(ovH)
            let (r1, rc1b) = u1.addingReportingOverflow(rc0 ? 1 : 0)
            let (r2, rc2) = s2.addingReportingOverflow((rc1a ? 1 : 0) &+ (rc1b ? 1 : 0))
            let (r3, rc3) = s3.addingReportingOverflow(rc2 ? 1 : 0)

            var res = U256(r0, r1, r2, r3)
            if rc3 {
                // Wrapped past 2^256: add `c` (cannot carry again since res < 2^66)
                res = addWithCarry(res, U256(c, 0, 0, 0)).0
            }
            if res >= U256.p {
                res = subWithBorrow(res, U256.p).0
            }
            return res
        }

        static func modPow(_ base: U256, exp: U256, mod m: U256) -> U256 {
            var result = U256.one
            var b = base >= m ? subWithBorrow(base, m).0 : base
            for i in 0..<256 {
                if exp.bit(i) {
                    result = modMul(result, b, mod: m)
                }
                b = modMul(b, b, mod: m)
            }
            return result
        }

        static func modInv(_ a: U256, mod m: U256) -> U256 {
            // Fermat's little theorem: a^(m - 2) mod m (valid since p and n are prime)
            let exp = subWithBorrow(m, U256(2, 0, 0, 0)).0
            return modPow(a, exp: exp, mod: m)
        }
    }

    struct JacobianPoint {
        var x: U256
        var y: U256
        var z: U256

        static let infinity = JacobianPoint(x: .zero, y: .one, z: .zero)
        var isInfinity: Bool { z.isZero }

        func double() -> JacobianPoint {
            if isInfinity || y.isZero { return .infinity }
            let p = U256.p
            let y2 = U256.modMul(y, y, mod: p)
            let s = U256.modMul(U256(4, 0, 0, 0), U256.modMul(x, y2, mod: p), mod: p)
            let m = U256.modMul(U256(3, 0, 0, 0), U256.modMul(x, x, mod: p), mod: p)
            let x3 = U256.modSub(U256.modMul(m, m, mod: p), U256.modAdd(s, s, mod: p), mod: p)
            let y4 = U256.modMul(y2, y2, mod: p)
            let y3 = U256.modSub(
                U256.modMul(m, U256.modSub(s, x3, mod: p), mod: p),
                U256.modMul(U256(8, 0, 0, 0), y4, mod: p),
                mod: p
            )
            let z3 = U256.modMul(U256(2, 0, 0, 0), U256.modMul(y, z, mod: p), mod: p)
            return JacobianPoint(x: x3, y: y3, z: z3)
        }

        func add(_ other: JacobianPoint) -> JacobianPoint {
            if isInfinity { return other }
            if other.isInfinity { return self }
            let p = U256.p
            let z1z1 = U256.modMul(z, z, mod: p)
            let z2z2 = U256.modMul(other.z, other.z, mod: p)
            let u1 = U256.modMul(x, z2z2, mod: p)
            let u2 = U256.modMul(other.x, z1z1, mod: p)
            let s1 = U256.modMul(y, U256.modMul(other.z, z2z2, mod: p), mod: p)
            let s2 = U256.modMul(other.y, U256.modMul(z, z1z1, mod: p), mod: p)
            if u1 == u2 {
                if s1 == s2 { return double() }
                return .infinity
            }
            let h = U256.modSub(u2, u1, mod: p)
            let r = U256.modSub(s2, s1, mod: p)
            let hh = U256.modMul(h, h, mod: p)
            let hhh = U256.modMul(h, hh, mod: p)
            let v = U256.modMul(u1, hh, mod: p)
            let x3 = U256.modSub(U256.modSub(U256.modMul(r, r, mod: p), hhh, mod: p), U256.modAdd(v, v, mod: p), mod: p)
            let y3 = U256.modSub(U256.modMul(r, U256.modSub(v, x3, mod: p), mod: p), U256.modMul(s1, hhh, mod: p), mod: p)
            let z3 = U256.modMul(h, U256.modMul(z, other.z, mod: p), mod: p)
            return JacobianPoint(x: x3, y: y3, z: z3)
        }

        func toAffine() -> (x: U256, y: U256)? {
            guard !isInfinity else { return nil }
            let p = U256.p
            let zInv = U256.modInv(z, mod: p)
            let zInv2 = U256.modMul(zInv, zInv, mod: p)
            let zInv3 = U256.modMul(zInv2, zInv, mod: p)
            return (U256.modMul(x, zInv2, mod: p), U256.modMul(y, zInv3, mod: p))
        }
    }

    private static let generator = JacobianPoint(x: .gx, y: .gy, z: .one)

    private static func scalarMulG(_ k: U256) -> (x: U256, y: U256)? {
        scalarMul(k, generator).toAffine()
    }

    private static func scalarMul(_ k: U256, _ point: JacobianPoint) -> JacobianPoint {
        var acc = JacobianPoint.infinity
        var base = point
        for i in 0..<256 {
            if k.bit(i) {
                acc = acc.add(base)
            }
            base = base.double()
        }
        return acc
    }

    /// Verifies a 64-byte BIP-340 Schnorr signature over a 32-byte message
    /// (BIP-340, "Verification").
    public static func verify(signature: Data, message32: Data, xOnlyPublicKey: Data) -> Bool {
        guard signature.count == 64, message32.count == 32, xOnlyPublicKey.count == 32 else { return false }
        let p = U256.p
        // P = lift_x(pubkey): y² = x³ + 7. Because p ≡ 3 (mod 4), a square root is c^((p+1)/4);
        // the point with the even y is the public key.
        let px = U256(bigEndianBytes: xOnlyPublicKey)
        guard !(px >= p) else { return false }
        let c = U256.modAdd(U256.modMul(U256.modMul(px, px, mod: p), px, mod: p), U256(7, 0, 0, 0), mod: p)
        let exponent = U256(0xFFFFFFFFBFFFFF0C, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, 0x3FFFFFFFFFFFFFFF)
        let root = U256.modPow(c, exp: exponent, mod: p)
        guard U256.modMul(root, root, mod: p) == c else { return false }
        let py = root.isEven ? root : U256.subWithBorrow(p, root).0

        let rBytes = Data(signature.prefix(32))
        let r = U256(bigEndianBytes: rBytes)
        let s = U256(bigEndianBytes: Data(signature.suffix(32)))
        guard !(r >= p), !(s >= U256.n) else { return false }

        // e = int(hash_BIP0340/challenge(r || P || m)) mod n; R = s⋅G - e⋅P.
        var e = U256(bigEndianBytes: taggedHash(
            tag: "BIP0340/challenge",
            data: rBytes + Data(xOnlyPublicKey) + Data(message32)
        ))
        if e >= U256.n { e = U256.subWithBorrow(e, U256.n).0 }
        let minusE = e.isZero ? e : U256.subWithBorrow(U256.n, e).0
        let sum = scalarMul(s, generator).add(scalarMul(minusE, JacobianPoint(x: px, y: py, z: .one)))
        guard let point = sum.toAffine() else { return false }
        return point.y.isEven && point.x == r
    }

    private static func taggedHash(tag: String, data: Data) -> Data {
        let tagHash = Data(SHA256.hash(data: Data(tag.utf8)))
        var buf = Data()
        buf.append(tagHash)
        buf.append(tagHash)
        buf.append(data)
        return Data(SHA256.hash(data: buf))
    }

    /// Derive a 32-byte x-only secp256k1 public key from a 32-byte secret key.
    public static func xOnlyPublicKey(fromSecret secret: Data) -> Data? {
        var d = U256(bigEndianBytes: secret)
        if d >= U256.n { d = U256.subWithBorrow(d, U256.n).0 }
        guard !d.isZero, let pt = scalarMulG(d) else { return nil }
        return pt.x.bigEndianData
    }

    /// Sign a 32-byte message hash (Nostr event ID) using BIP-340 Schnorr -> 64-byte signature.
    public static func sign(message32: Data, secretKey: Data, auxRand: Data = Data(repeating: 0, count: 32)) -> Data? {
        guard message32.count == 32, secretKey.count == 32 else { return nil }
        var d0 = U256(bigEndianBytes: secretKey)
        if d0 >= U256.n { d0 = U256.subWithBorrow(d0, U256.n).0 }
        guard !d0.isZero, let P = scalarMulG(d0) else { return nil }
        let d = P.y.isEven ? d0 : U256.subWithBorrow(U256.n, d0).0

        let auxHash = taggedHash(tag: "BIP0340/aux", data: auxRand)
        let dBytes = Array(d.bigEndianData)
        let aBytes = Array(auxHash)
        var t = Data(count: 32)
        for i in 0..<32 { t[i] = dBytes[i] ^ aBytes[i] }

        let pxBytes = P.x.bigEndianData
        let rand = taggedHash(tag: "BIP0340/nonce", data: t + pxBytes + message32)
        var k0 = U256(bigEndianBytes: rand)
        if k0 >= U256.n { k0 = U256.subWithBorrow(k0, U256.n).0 }
        guard !k0.isZero, let R = scalarMulG(k0) else { return nil }
        let k = R.y.isEven ? k0 : U256.subWithBorrow(U256.n, k0).0

        let rxBytes = R.x.bigEndianData
        let eHash = taggedHash(tag: "BIP0340/challenge", data: rxBytes + pxBytes + message32)
        var e = U256(bigEndianBytes: eHash)
        if e >= U256.n { e = U256.subWithBorrow(e, U256.n).0 }

        let s = U256.modAdd(k, U256.modMul(e, d, mod: U256.n), mod: U256.n)
        return rxBytes + s.bigEndianData
    }
}

#else

/// Pure-Swift FIPS 180-4 SHA-256 for WASI so `NodeIdentity.fingerprint(forPeerID:)`
/// and `defaultVirtualNetwork(for:)` match native macOS/Linux byte-for-byte without `Crypto`.
private func wasiSHA256(_ data: Data) -> [UInt8] {
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    var bytes = Array(data)
    let bitLen = UInt64(bytes.count) * 8
    bytes.append(0x80)
    while (bytes.count % 64) != 56 { bytes.append(0) }
    for shift in stride(from: 56, through: 0, by: -8) {
        bytes.append(UInt8((bitLen >> shift) & 0xff))
    }

    var h0: UInt32 = 0x6a09e667, h1: UInt32 = 0xbb67ae85, h2: UInt32 = 0x3c6ef372, h3: UInt32 = 0xa54ff53a
    var h4: UInt32 = 0x510e527f, h5: UInt32 = 0x9b05688c, h6: UInt32 = 0x1f83d9ab, h7: UInt32 = 0x5be0cd19

    @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    var w = [UInt32](repeating: 0, count: 64)
    for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
        for i in 0..<16 {
            let off = chunkStart + i * 4
            w[i] = (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ ((~e) & g)
            let t1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ maj
            h = g; g = f; f = e; e = d &+ t1
            d = c; c = b; b = a; a = t1 &+ t2
        }
        h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d
        h4 &+= e; h5 &+= f; h6 &+= g; h7 &+= h
    }

    var out = [UInt8]()
    out.reserveCapacity(32)
    for v in [h0, h1, h2, h3, h4, h5, h6, h7] {
        out.append(UInt8((v >> 24) & 0xff))
        out.append(UInt8((v >> 16) & 0xff))
        out.append(UInt8((v >> 8) & 0xff))
        out.append(UInt8(v & 0xff))
    }
    return out
}

public struct NodeIdentity: Sendable, Equatable {
    private struct PersistedWASIIdentity: Codable {
        static let currentVersion = 2

        var version: Int = Self.currentVersion
        /// Nil for an identity that the host did not supply.
        var seedHex: String?
        var peerID: String
        var encryptionPublicKeyHex: String
        var peerCode: String
        var fingerprint: String
        var defaultVirtualNetwork: UInt16
    }

    private static var wasiStorageURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("p2p_identity_wasi.json")
    }

    /// Real Ed25519 + X25519 identity injected by `aftertalk-host.mjs` (`p2p-crypto.mjs`)
    /// before `wasi_gui_init` so WASI displays the exact real cryptographic peer identity.
    public nonisolated(unsafe) static var hostInjectedIdentity: NodeIdentity?

    public let seedHex: String
    public let peerID: String
    public let encryptionPublicKeyHex: String
    public let peerCode: String
    public let fingerprint: String
    public let defaultVirtualNetwork: UInt16

    /// Deterministic virtual AppleTalk node ID (`1...253`) derived from `SHA-256("aftertalk.node.v1:" + pubkey)`
    /// (`docs/P2P_PROTOCOL.md` §2.1, matching native `NodeIdentity` and `p2p-crypto.mjs` byte-for-byte).
    public var defaultVirtualNode: UInt8 {
        if let pub = Data(p2pHexString: peerID), pub.count == 32 {
            return Self.defaultVirtualNode(for: pub)
        }
        return 1
    }

    public init(
        seedHex: String = "",
        peerID: String = "a7f291c4e1b08843f1c2d3e4a5b6c7d8e9f00112233445566778899aabbccdde",
        encryptionPublicKeyHex: String? = nil,
        peerCode: String? = nil,
        fingerprint: String? = nil,
        defaultVirtualNetwork: UInt16? = nil
    ) {
        let normalized = peerID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedEnc = (encryptionPublicKeyHex ?? normalized).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.seedHex = seedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.peerID = normalized
        self.encryptionPublicKeyHex = normalizedEnc
        if let peerCode, !peerCode.isEmpty {
            self.peerCode = peerCode
        } else if let pub = Data(p2pHexString: normalized), pub.count == 32,
                  let enc = Data(p2pHexString: normalizedEnc), enc.count == 32 {
            var payload = Data()
            payload.append(pub)
            payload.append(enc)
            self.peerCode = Bech32.encode(hrp: "aft", data: payload)
        } else {
            self.peerCode = "aft1\(normalized.prefix(32))"
        }
        if let fingerprint, !fingerprint.isEmpty {
            self.fingerprint = fingerprint
        } else {
            self.fingerprint = Self.fingerprint(forPeerID: normalized)
        }
        if let defaultVirtualNetwork, defaultVirtualNetwork >= 10000 {
            self.defaultVirtualNetwork = defaultVirtualNetwork
        } else if let pub = Data(p2pHexString: normalized), pub.count == 32 {
            self.defaultVirtualNetwork = Self.defaultVirtualNetwork(for: pub)
        } else {
            self.defaultVirtualNetwork = 24810
        }
    }

    public static func configureHostIdentity(
        seedHex: String,
        peerID: String,
        encryptionPublicKeyHex: String,
        peerCode: String,
        fingerprint: String,
        defaultVirtualNetwork: UInt16
    ) {
        let id = NodeIdentity(
            seedHex: seedHex,
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            peerCode: peerCode,
            fingerprint: fingerprint,
            defaultVirtualNetwork: defaultVirtualNetwork
        )
        hostInjectedIdentity = id
        try? id.save()
    }

    public static func loadOrCreate() throws -> NodeIdentity {
        if let injected = hostInjectedIdentity {
            try? injected.save()
            return injected
        }
        if let data = try? Data(contentsOf: wasiStorageURL),
           let decoded = try? JSONDecoder().decode(PersistedWASIIdentity.self, from: data),
           decoded.version == PersistedWASIIdentity.currentVersion, decoded.peerID.count == 64 {
            return NodeIdentity(
                seedHex: decoded.seedHex ?? "",
                peerID: decoded.peerID,
                encryptionPublicKeyHex: decoded.encryptionPublicKeyHex,
                peerCode: decoded.peerCode,
                fingerprint: decoded.fingerprint,
                defaultVirtualNetwork: decoded.defaultVirtualNetwork
            )
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        let hex = Data(bytes).p2pHexString
        let identity = NodeIdentity(peerID: hex)
        try? identity.save()
        return identity
    }

    public func save() throws {
        let url = Self.wasiStorageURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let stored = PersistedWASIIdentity(
            seedHex: seedHex.isEmpty ? nil : seedHex,
            peerID: peerID,
            encryptionPublicKeyHex: encryptionPublicKeyHex,
            peerCode: peerCode,
            fingerprint: fingerprint,
            defaultVirtualNetwork: defaultVirtualNetwork
        )
        if let data = try? encoder.encode(stored) {
            try data.write(to: url)
        }
    }

    public func exportEncryptedBackup(passphrase: String) throws -> Data {
        throw P2PIdentityError.unavailableOnWASI("Encrypted identity backup export requires the native desktop app.")
    }

    public static func importEncryptedBackup(_ data: Data, passphrase: String) throws -> NodeIdentity {
        throw P2PIdentityError.unavailableOnWASI("Encrypted identity backup import requires the native desktop app.")
    }

    /// Parse a Bech32 peer code (`aft1...`), hex pubkey, or `aftertalk://peer/...` invite URI.
    public static func parsePeerReference(_ raw: String) throws -> ParsedPeerReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw P2PIdentityError.unreadablePeerReference }

        var codePart = trimmed
        var inviteToken: String?
        var nameHint: String?

        if trimmed.lowercased().hasPrefix("aftertalk://") {
            guard let comps = URLComponents(string: trimmed) else {
                throw P2PIdentityError.unreadablePeerReference
            }
            let pathToken = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if comps.host?.lowercased() == "peer" && !pathToken.isEmpty {
                codePart = pathToken
            } else if let host = comps.host, !host.isEmpty {
                codePart = host
            } else {
                throw P2PIdentityError.unreadablePeerReference
            }
            inviteToken = comps.queryItems?.first(where: { $0.name == "invite" })?.value
            nameHint = comps.queryItems?.first(where: { $0.name == "name" })?.value
        }

        if let decoded = Bech32.decode(codePart), decoded.hrp == "aft" {
            if decoded.data.count == 64 {
                let signPub = Data(decoded.data.prefix(32))
                let encPub = Data(decoded.data.suffix(32))
                return ParsedPeerReference(
                    peerID: signPub.p2pHexString,
                    signingPublicKey: signPub,
                    encryptionPublicKey: encPub,
                    inviteToken: inviteToken,
                    displayNameHint: nameHint
                )
            } else if decoded.data.count == 32 {
                return ParsedPeerReference(
                    peerID: decoded.data.p2pHexString,
                    signingPublicKey: decoded.data,
                    encryptionPublicKey: nil,
                    inviteToken: inviteToken,
                    displayNameHint: nameHint
                )
            }
        }

        if let hexData = Data(p2pHexString: codePart), hexData.count == 32 {
            return ParsedPeerReference(
                peerID: hexData.p2pHexString,
                signingPublicKey: hexData,
                encryptionPublicKey: nil,
                inviteToken: inviteToken,
                displayNameHint: nameHint
            )
        }

        throw P2PIdentityError.unreadablePeerReference
    }

    /// Short uppercase fingerprint `XXXX-XXXX` derived from `SHA-256(signingPublicKey)` (matching native!).
    public static func fingerprint(for signingPublicKey: Data) -> String {
        let hash = wasiSHA256(signingPublicKey)
        let hi = String(format: "%02X%02X", hash[0], hash[1])
        let lo = String(format: "%02X%02X", hash[2], hash[3])
        return "\(hi)-\(lo)"
    }

    public static func fingerprint(forPeerID peerID: String) -> String {
        if let data = Data(p2pHexString: peerID), data.count == 32 {
            return fingerprint(for: data)
        }
        let clean = peerID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if clean.count >= 8 {
            return "\(clean.prefix(4))-\(clean.dropFirst(4).prefix(4))"
        }
        return clean
    }

    /// Deterministic virtual AppleTalk network (10000...64999) derived from `SHA-256("aftertalk.net.v1:" + pubkey)`.
    public static func defaultVirtualNetwork(for signingPublicKey: Data) -> UInt16 {
        var input = Data("aftertalk.net.v1:".utf8)
        input.append(signingPublicKey)
        let hash = wasiSHA256(input)
        let raw = (UInt16(hash[0]) << 8) | UInt16(hash[1])
        return 10000 + (raw % 55000)
    }

    /// Deterministic virtual AppleTalk node ID (`1...253`) derived from `SHA-256("aftertalk.node.v1:" + pubkey)`.
    public static func defaultVirtualNode(for signingPublicKey: Data) -> UInt8 {
        var input = Data("aftertalk.node.v1:".utf8)
        input.append(signingPublicKey)
        let hash = wasiSHA256(input)
        return 1 + (hash[0] % 253)
    }
}

#endif

// MARK: - Deterministic Browser Display Name (Swift <-> JS Cross-Language Parity)

public extension NodeIdentity {
    /// Deterministic default display name for this node identity in browser `/demo/`
    /// sessions (e.g., `"AfterTalk-A7F2"`).
    var defaultBrowserDisplayName: String {
        Self.defaultBrowserDisplayName(fingerprint: fingerprint)
    }

    /// Derives a concise, deterministic, 14-byte ASCII display name (`"AfterTalk-<4HEX>"`)
    /// from an identity's short hex fingerprint (e.g., `"A7F2-91C4"` -> `"AfterTalk-A7F2"`).
    ///
    /// Byte-for-byte identical to `defaultBrowserDisplayName(fingerprint)` in
    /// `scripts/wasm/demo/p2p-crypto.mjs`:
    /// 1. Strips all non-hex ASCII characters and uppercases the fingerprint (`"a7f2-91c4"` -> `"A7F2"`).
    /// 2. Takes the first 4 uppercase hex digits (right-padding with `'0'` if fewer than 4 hex digits).
    /// 3. Formats as `"AfterTalk-<4HEX>"` (14 ASCII bytes, well within the 31-byte AppleTalk
    ///    NBP/AFP name limit in *Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4 and *AFP 2.1* §3).
    static func defaultBrowserDisplayName(fingerprint: String) -> String {
        // Strip non-hex ASCII bytes and uppercase without Foundation/regex overhead.
        var hexBytes: [UInt8] = []
        hexBytes.reserveCapacity(4)
        for b in fingerprint.utf8 {
            if hexBytes.count == 4 { break }
            if b >= 0x30 && b <= 0x39 {
                hexBytes.append(b)
            } else if b >= 0x41 && b <= 0x46 {
                hexBytes.append(b)
            } else if b >= 0x61 && b <= 0x66 {
                hexBytes.append(b - 32)
            }
        }
        while hexBytes.count < 4 {
            hexBytes.append(0x30) // '0'
        }

        let suffix = String(decoding: hexBytes, as: UTF8.self)
        return "AfterTalk-\(suffix)"
    }
}

// MARK: - Hex Data Helpers

public extension Data {
    var p2pHexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(p2pHexString hex: String) {
        // Only the digits 0-9, a-f and A-F. `UInt8(_:radix:)` also takes a sign ("+a"), which
        // would give one key several textual peer IDs.
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: return byte - 0x30
            case 0x41...0x46: return byte - 0x41 + 10
            case 0x61...0x66: return byte - 0x61 + 10
            default: return nil
            }
        }
        let digits = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let high = digit(digits[i]), let low = digit(digits[i + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        self = bytes
    }

    /// Decodes a 32-byte key only from its canonical spelling, 64 lowercase hex digits. Peer IDs
    /// are compared as strings (blocklist, trust store), so a signed message must use this one.
    init?(canonicalPeerID hex: String) {
        guard let bytes = Data(p2pHexString: hex), bytes.count == 32, bytes.p2pHexString == hex else { return nil }
        self = bytes
    }
}

// MARK: - Private Files

/// Writes files holding secrets (identity seed, invite tokens).
enum PrivateFile {
    /// Replaces `url` atomically with a file only the owner can read (mode 0600). The mode is
    /// set when the temporary file is created, so the contents are never readable by others.
    static func write(_ data: Data, to url: URL) throws {
        #if os(WASI)
        try data.writeAtomicallyIfSupported(to: url)
        #else
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        func failure(_ operation: String) -> CocoaError {
            CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: url.path,
                NSLocalizedDescriptionKey: "Could not \(operation) '\(url.path)': \(String(cString: strerror(errno)))",
            ])
        }
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("create") }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else { throw failure("replace") }
        } catch {
            unlink(temporary.path)
            throw error
        }
        #endif
    }
}
