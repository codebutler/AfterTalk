// P2PIdentity.swift
// AppleTalkP2P
//
// The persistent identity of a node (its keys are `NodeKeys` in HybridCrypto), Bech32 `aft1...`
// peer codes, passphrase-protected Export/Import, and pure-Swift BIP-340 secp256k1 signing of Nostr
// relay events.

#if !os(WASI)

public import Foundation
import Crypto
public import HybridCrypto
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
    /// A peer's public keys have not been found yet.
    case missingPeerKeys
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
        case .invalidKeyLength: return "Expected a 32-byte seed."
        case .invalidBackupFormat: return "Corrupted or unsupported identity backup file."
        case .wrongBackupPassphrase: return "Incorrect passphrase for identity backup."
        case .missingPeerKeys: return "The keys of this peer have not been found yet."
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
    /// Canonical peer ID, 64 lowercase hex digits.
    public let peerID: String
    /// False for a bare peer ID, which is how entries of the public Directory are named.
    public let isPeerCode: Bool
    /// Optional single-use auto-approve invite token.
    public let inviteToken: String?
    /// Optional friendly display name hint carried in URI.
    public let displayNameHint: String?

    public init(peerID: String, isPeerCode: Bool, inviteToken: String? = nil, displayNameHint: String? = nil) {
        self.peerID = peerID
        self.isPeerCode = isPeerCode
        self.inviteToken = inviteToken
        self.displayNameHint = displayNameHint
    }
}

#if !os(WASI)

// MARK: - NodeIdentity

/// The persistent identity of an AfterTalk node: one 32-byte seed, from which all its keys follow
/// (`NodeKeys`), so that a backup holds a single secret.
public struct NodeIdentity: Sendable, Equatable {
    public let seed: Data
    public let keys: NodeKeys
    /// The hash of the public keys, as 64 lowercase hex digits (`docs/P2P_PROTOCOL.md` §2.1).
    public let peerID: String

    /// Human-verifiable short fingerprint (e.g., `"A7F2-91C4"`).
    public var fingerprint: String { Self.fingerprint(for: keys.publicKeys.id) }
    /// Compact Bech32 peer code (`aft1...`), which holds the peer ID.
    public var peerCode: String { Self.peerCode(for: keys.publicKeys.id) }
    /// Deterministic collision-resistant virtual AppleTalk network (10000...64999) for a node that
    /// is not bridged.
    public var defaultVirtualNetwork: UInt16 { Self.defaultVirtualNetwork(for: keys.publicKeys.id) }
    /// Deterministic virtual AppleTalk node ID (1...253).
    public var defaultVirtualNode: UInt8 { Self.defaultVirtualNode(for: keys.publicKeys.id) }

    /// - Parameter seed: Nil for a new random identity.
    public init(seed: Data? = nil) throws {
        let seed = seed ?? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        guard seed.count == 32 else { throw P2PIdentityError.invalidKeyLength }
        self.seed = seed
        keys = try NodeKeys(seed: seed)
        peerID = keys.publicKeys.peerID
    }

    public static func == (lhs: NodeIdentity, rhs: NodeIdentity) -> Bool {
        lhs.peerID == rhs.peerID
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

/// The identity of the browser build. The page's JavaScript (`p2p-crypto.mjs`) keeps the keys; Swift
/// knows only the peer ID and what follows from it.
public struct NodeIdentity: Sendable, Equatable {
    /// Set by `aftertalk-host.mjs` before `wasi_gui_init`.
    public nonisolated(unsafe) static var hostInjectedIdentity: NodeIdentity?

    public let peerID: String

    /// The bytes of the peer ID. A page without P2P support shows an ID of zeros.
    private var id: Data { Data(canonicalPeerID: peerID) ?? Data(count: 32) }
    public var fingerprint: String { Self.fingerprint(for: id) }
    public var peerCode: String { Self.peerCode(for: id) }
    public var defaultVirtualNetwork: UInt16 { Self.defaultVirtualNetwork(for: id) }
    public var defaultVirtualNode: UInt8 { Self.defaultVirtualNode(for: id) }

    public init(peerID: String) {
        self.peerID = peerID.lowercased()
    }

    public static func loadOrCreate() throws -> NodeIdentity {
        hostInjectedIdentity ?? NodeIdentity(peerID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }).p2pHexString)
    }

    public func exportEncryptedBackup(passphrase: String) throws -> Data {
        throw P2PIdentityError.unavailableOnWASI("Encrypted identity backup export requires the native desktop app.")
    }

    public static func importEncryptedBackup(_ data: Data, passphrase: String) throws -> NodeIdentity {
        throw P2PIdentityError.unavailableOnWASI("Encrypted identity backup import requires the native desktop app.")
    }
}

#endif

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
