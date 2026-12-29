// SelfSignedTLSCertificate.swift
// AfterTalkDaemon
//
// Pure-Swift RFC 5280 X.509 v3 self-signed ECDSA P-256 TLS certificate and
// PKCS#8 private key generator for air-gapped LAN HTTPS/WSS fallback.
//
// Specifications cited:
// - ITU-T X.690 / ISO/IEC 8825-1: ASN.1 Distinguished Encoding Rules (DER)
// - RFC 5280 Section 4.1: X.509 v3 Certificate & TBSCertificate layout
// - RFC 5280 Section 4.2.1.6: Subject Alternative Name (dNSName [2], iPAddress [7])
// - RFC 5280 Section 4.2.1.9: Basic Constraints (cA = FALSE)
// - RFC 5480 Section 2.1.1: Uncompressed EC P-256 SubjectPublicKeyInfo
// - RFC 5758 Section 3.2: ecdsa-with-SHA256 OID (1.2.840.10045.4.3.2)

#if !os(WASI)

public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Crypto
public import NIOSSL

/// A persisted or ephemeral self-signed X.509 v3 ECDSA P-256 TLS identity
/// paired with its copyable SHA-256 certificate fingerprint for certificate pinning.
public struct SelfSignedTLSIdentity: Sendable, Equatable {
    /// ASN.1 DER bytes of the X.509 v3 certificate.
    public let certificateDER: Data
    /// PEM-encoded X.509 certificate (`-----BEGIN CERTIFICATE-----`).
    public let certificatePEM: String
    /// PEM-encoded ECDSA P-256 private key (`-----BEGIN PRIVATE KEY-----`).
    public let privateKeyPEM: String
    /// Uppercase colon-separated SHA-256 digest of `certificateDER` (e.g. `AB:CD:...`).
    public let sha256Fingerprint: String
    /// Short 8-hex-char fingerprint (`ABCD-EF12`) matching AfterTalk display style.
    public let shortFingerprint: String

    public init(certificateDER: Data, privateKeyPEM: String) {
        self.certificateDER = certificateDER
        self.certificatePEM = Self.wrapPEM(label: "CERTIFICATE", der: certificateDER)
        self.privateKeyPEM = privateKeyPEM
        let digest = Data(SHA256.hash(data: certificateDER))
        self.sha256Fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
        let first4 = digest.prefix(4).map { String(format: "%02X", $0) }.joined()
        self.shortFingerprint = "\(first4.prefix(4))-\(first4.suffix(4))"
    }

    /// Builds a `NIOSSL` server `TLSConfiguration` using this self-signed identity.
    public func makeServerTLSConfiguration() throws -> TLSConfiguration {
        let cert = try NIOSSLCertificate(bytes: [UInt8](certificateDER), format: .der)
        let key = try NIOSSLPrivateKey(bytes: [UInt8](privateKeyPEM.utf8), format: .pem)
        return TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(cert)],
            privateKey: .privateKey(key)
        )
    }

    /// Generates a new RFC 5280 X.509 v3 self-signed ECDSA P-256 certificate valid
    /// for `validityDays` (default 5 years) with optional DNS and IP SAN entries.
    public static func generate(
        commonName: String = "AfterTalk Daemon",
        sanDNSNames: [String] = ["localhost", "aftertalk.local"],
        sanIPv4Addresses: [String] = ["127.0.0.1"],
        validityDays: Int = 1825
    ) throws -> SelfSignedTLSIdentity {
        let privateKey = P256.Signing.PrivateKey()
        let certDER = try buildX509v3CertificateDER(
            privateKey: privateKey,
            commonName: commonName,
            sanDNSNames: sanDNSNames,
            sanIPv4Addresses: sanIPv4Addresses,
            validityDays: validityDays
        )
        return SelfSignedTLSIdentity(
            certificateDER: certDER,
            privateKeyPEM: privateKey.pemRepresentation
        )
    }

    /// Loads an existing PEM cert+key pair from disk, or generates and saves a new one
    /// with `0600` permissions on the private key so the pinned fingerprint remains stable
    /// across daemon restarts.
    public static func loadOrCreate(
        certPath: URL,
        keyPath: URL,
        commonName: String,
        sanDNSNames: [String] = ["localhost", "aftertalk.local"],
        sanIPv4Addresses: [String] = ["127.0.0.1"]
    ) throws -> SelfSignedTLSIdentity {
        let fm = FileManager.default
        if fm.fileExists(atPath: certPath.path), fm.fileExists(atPath: keyPath.path) {
            let certPEM = try String(contentsOf: certPath, encoding: .utf8)
            let keyPEM = try String(contentsOf: keyPath, encoding: .utf8)
            if let der = unwrapPEM(certPEM) {
                return SelfSignedTLSIdentity(certificateDER: der, privateKeyPEM: keyPEM)
            }
        }
        let fresh = try generate(
            commonName: commonName,
            sanDNSNames: sanDNSNames,
            sanIPv4Addresses: sanIPv4Addresses
        )
        try fm.createDirectory(at: certPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: keyPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(fresh.certificatePEM.utf8).write(to: certPath, options: .atomic)
        try Data(fresh.privateKeyPEM.utf8).write(to: keyPath, options: .atomic)
        #if os(macOS) || os(Linux)
        _ = chmod(keyPath.path, mode_t(0o600))
        #endif
        return fresh
    }

    /// Normalizes a SHA-256 fingerprint string (stripping colons/spaces/hyphens and uppercasing)
    /// for constant-time comparison during TLS certificate pinning.
    public static func normalizeFingerprint(_ raw: String) -> String {
        raw.uppercased().filter { ("0"..."9").contains($0) || ("A"..."F").contains($0) }
    }

    /// Computes the normalized uppercase colon-separated SHA-256 fingerprint of a `NIOSSLCertificate`.
    public static func sha256Fingerprint(of certificate: NIOSSLCertificate) throws -> String {
        let der = try Data(certificate.toDERBytes())
        return Data(SHA256.hash(data: der)).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    // MARK: - PEM Helpers

    private static func wrapPEM(label: String, der: Data) -> String {
        let b64 = der.base64EncodedString()
        var lines: [String] = ["-----BEGIN \(label)-----"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let next = b64.index(idx, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<next]))
            idx = next
        }
        lines.append("-----END \(label)-----")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func unwrapPEM(_ pem: String) -> Data? {
        let body = pem
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Data(base64Encoded: body)
    }

    // MARK: - Minimal RFC 5280 / X.690 ASN.1 DER Encoder

    /// Builds a DER-encoded X.509 v3 `Certificate` per RFC 5280 Section 4.1:
    /// ```
    /// Certificate ::= SEQUENCE {
    ///   tbsCertificate       TBSCertificate,
    ///   signatureAlgorithm   AlgorithmIdentifier,
    ///   signatureValue       BIT STRING
    /// }
    /// ```
    private static func buildX509v3CertificateDER(
        privateKey: P256.Signing.PrivateKey,
        commonName: String,
        sanDNSNames: [String],
        sanIPv4Addresses: [String],
        validityDays: Int
    ) throws -> Data {
        // Random positive 16-byte serial number (RFC 5280 Section 4.1.2.2: high bit cleared).
        var serial = Data(count: 16)
        for i in 0..<16 { serial[i] = UInt8.random(in: 0...255) }
        serial[0] &= 0x7F
        if serial[0] == 0 { serial[0] = 0x01 }

        // ecdsa-with-SHA256 OID: 1.2.840.10045.4.3.2 (RFC 5758 Section 3.2)
        let ecdsaSHA256Alg = derSequence([derOID([1, 2, 840, 10045, 4, 3, 2])])

        // Subject / Issuer DN: CN=<commonName>
        let cnAttr = derSequence([
            derOID([2, 5, 4, 3]), // id-at-commonName
            derUTF8String(commonName),
        ])
        let dn = derSequence([derSet([cnAttr])])

        // Validity: now - 5 minutes .. now + validityDays (UTCTime per RFC 5280 Section 4.1.2.5.1)
        let now = Date()
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(TimeInterval(max(1, validityDays) * 86_400))
        let validity = derSequence([
            derUTCTime(notBefore),
            derUTCTime(notAfter),
        ])

        // SubjectPublicKeyInfo for P-256 uncompressed point (0x04 || X || Y) per RFC 5480 Section 2.1.1
        let spkiAlg = derSequence([
            derOID([1, 2, 840, 10045, 2, 1]),    // id-ecPublicKey
            derOID([1, 2, 840, 10045, 3, 1, 7]), // secp256r1 (prime256v1)
        ])
        var uncompressedPoint = Data([0x04])
        uncompressedPoint.append(privateKey.publicKey.rawRepresentation)
        let spki = derSequence([spkiAlg, derBitString(uncompressedPoint)])

        // Extensions [3] EXPLICIT SEQUENCE OF Extension
        var extensions: [Data] = []

        // BasicConstraints (2.5.29.19): cA = FALSE (critical = TRUE)
        let basicConstraints = derSequence([
            derOID([2, 5, 29, 19]),
            derBoolean(true),
            derOctetString(derSequence([])),
        ])
        extensions.append(basicConstraints)

        // SubjectAlternativeName (2.5.29.17): dNSName [2] / iPAddress [7]
        var sanEntries: [Data] = []
        for dns in sanDNSNames where !dns.isEmpty {
            sanEntries.append(derTag(0x82, content: Data(dns.utf8)))
        }
        for ip in sanIPv4Addresses {
            let parts = ip.split(separator: ".").compactMap { UInt8($0) }
            if parts.count == 4 {
                sanEntries.append(derTag(0x87, content: Data(parts)))
            }
        }
        if !sanEntries.isEmpty {
            let sanExt = derSequence([
                derOID([2, 5, 29, 17]),
                derOctetString(derSequence(sanEntries)),
            ])
            extensions.append(sanExt)
        }

        // TBSCertificate
        let versionV3 = derTag(0xA0, content: derInteger(Data([0x02]))) // v3 = 2
        let extensionsWrapper = derTag(0xA3, content: derSequence(extensions))
        let tbs = derSequence([
            versionV3,
            derInteger(serial),
            ecdsaSHA256Alg,
            dn,
            validity,
            dn,
            spki,
            extensionsWrapper,
        ])

        // Sign TBSCertificate with ECDSA P-256 SHA-256 (DER-encoded signature)
        let signature = try privateKey.signature(for: tbs).derRepresentation

        return derSequence([
            tbs,
            ecdsaSHA256Alg,
            derBitString(signature),
        ])
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 {
            return Data([UInt8(count)])
        }
        var lenBytes: [UInt8] = []
        var n = count
        while n > 0 {
            lenBytes.insert(UInt8(n & 0xFF), at: 0)
            n >>= 8
        }
        return Data([UInt8(0x80 | lenBytes.count)] + lenBytes)
    }

    private static func derTag(_ tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private static func derSequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTag(0x30, content: body)
    }

    private static func derSet(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTag(0x31, content: body)
    }

    private static func derBoolean(_ value: Bool) -> Data {
        derTag(0x01, content: Data([value ? 0xFF : 0x00]))
    }

    private static func derInteger(_ unsignedBigEndian: Data) -> Data {
        var bytes = unsignedBigEndian
        while bytes.count > 1 && bytes.first == 0x00 {
            bytes.removeFirst()
        }
        if let first = bytes.first, (first & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTag(0x02, content: bytes)
    }

    private static func derBitString(_ bytes: Data) -> Data {
        var content = Data([0x00]) // 0 unused bits
        content.append(bytes)
        return derTag(0x03, content: content)
    }

    private static func derOctetString(_ bytes: Data) -> Data {
        derTag(0x04, content: bytes)
    }

    private static func derUTF8String(_ string: String) -> Data {
        derTag(0x0C, content: Data(string.utf8))
    }

    private static func derOID(_ components: [UInt32]) -> Data {
        precondition(components.count >= 2)
        var body = Data([UInt8(components[0] * 40 + components[1])])
        for comp in components.dropFirst(2) {
            var chunks: [UInt8] = [UInt8(comp & 0x7F)]
            var v = comp >> 7
            while v > 0 {
                chunks.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                v >>= 7
            }
            body.append(contentsOf: chunks)
        }
        return derTag(0x06, content: body)
    }

    private static func derUTCTime(_ date: Date) -> Data {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let yr = (comps.year ?? 2026) % 100
        let str = String(
            format: "%02d%02d%02d%02d%02d%02dZ",
            yr,
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
        return derTag(0x17, content: Data(str.utf8))
    }
}

#endif
