// SelfSignedTLSCertificate.swift
// AfterTalkDaemon
//
// Pure-Swift RFC 5280 X.509 v3 self-signed ECDSA P-384 TLS certificate and
// PKCS#8 private key generator for LAN HTTPS/WSS fallback.
//
// Specifications cited:
// - ITU-T X.690 / ISO/IEC 8825-1: ASN.1 Distinguished Encoding Rules (DER)
// - RFC 5280 Section 4.1: X.509 v3 Certificate & TBSCertificate layout
// - RFC 5280 Section 4.2.1.6: Subject Alternative Name (dNSName [2], iPAddress [7])
// - RFC 5280 Section 4.2.1.9: Basic Constraints (cA = FALSE)
// - RFC 5480 Section 2.1.1: Uncompressed EC P-384 SubjectPublicKeyInfo
// - RFC 5758 Section 3.2: ecdsa-with-SHA384 OID (1.2.840.10045.4.3.3)

#if !os(WASI)

public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Crypto
import HybridCrypto
public import NIOSSL

/// Parsed X.509 v3 leaf certificate metadata extracted from ASN.1 DER bytes
/// for Trust-On-First-Use (TOFU) certificate inspection (RFC 5280 Section 4.1).
public struct TLSCertificateSummary: Sendable, Equatable {
    /// Uppercase colon-separated SHA-256 fingerprint of the DER certificate.
    public let sha256Fingerprint: String
    /// Subject Common Name (`id-at-commonName`, OID `2.5.4.3`), if present.
    public let subjectCommonName: String?
    /// Issuer Common Name (`id-at-commonName`, OID `2.5.4.3`), if present.
    public let issuerCommonName: String?
    /// Human-readable public key / signature algorithm (e.g. `"ECDSA P-384"`).
    public let publicKeyAlgorithm: String?
    /// Validity start date formatted for display (`notBefore`, RFC 5280 Section 4.1.2.5).
    public let validFrom: String?
    /// Validity expiration date formatted for display (`notAfter`, RFC 5280 Section 4.1.2.5).
    public let validUntil: String?
    /// Colon-separated uppercase hexadecimal serial number (RFC 5280 Section 4.1.2.2).
    public let serialNumber: String?
    /// Whether the certificate's raw Issuer DN matches its Subject DN.
    public let isSelfSigned: Bool

    public init(
        sha256Fingerprint: String,
        subjectCommonName: String? = nil,
        issuerCommonName: String? = nil,
        publicKeyAlgorithm: String? = nil,
        validFrom: String? = nil,
        validUntil: String? = nil,
        serialNumber: String? = nil,
        isSelfSigned: Bool = true
    ) {
        self.sha256Fingerprint = sha256Fingerprint
        self.subjectCommonName = subjectCommonName
        self.issuerCommonName = issuerCommonName
        self.publicKeyAlgorithm = publicKeyAlgorithm
        self.validFrom = validFrom
        self.validUntil = validUntil
        self.serialNumber = serialNumber
        self.isSelfSigned = isSelfSigned
    }
}

/// A persisted or ephemeral self-signed X.509 v3 ECDSA P-384 TLS identity
/// paired with its copyable SHA-256 certificate fingerprint for certificate pinning.
public struct SelfSignedTLSIdentity: Sendable, Equatable {
    /// ASN.1 DER bytes of the X.509 v3 certificate.
    public let certificateDER: Data
    /// PEM-encoded X.509 certificate (`-----BEGIN CERTIFICATE-----`).
    public let certificatePEM: String
    /// PEM-encoded ECDSA P-384 private key (`-----BEGIN PRIVATE KEY-----`).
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
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(cert)],
            privateKey: .privateKey(key)
        )
        configuration.preferHybridKeyExchange()
        return configuration
    }

    /// Generates a new RFC 5280 X.509 v3 self-signed ECDSA P-384 certificate valid
    /// for `validityDays` (default 5 years) with optional DNS and IP SAN entries.
    public static func generate(
        commonName: String = "AfterTalk Daemon",
        sanDNSNames: [String] = ["localhost", "aftertalk.local"],
        sanIPv4Addresses: [String] = ["127.0.0.1"],
        validityDays: Int = 1825
    ) throws -> SelfSignedTLSIdentity {
        // The largest margin that every browser accepts in a self-signed certificate. Post-quantum
        // certificates have no such support yet, and the admin handshake inside is hybrid.
        let privateKey = P384.Signing.PrivateKey()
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
    ///
    /// Throws when there is a certificate that can't be used. A new one in its place would look like an
    /// attack to every client that trusts the old one, so that is for the owner to decide.
    public static func loadOrCreate(
        certPath: URL,
        keyPath: URL,
        commonName: String,
        sanDNSNames: [String] = ["localhost", "aftertalk.local"],
        sanIPv4Addresses: [String] = ["127.0.0.1"]
    ) throws -> SelfSignedTLSIdentity {
        let fm = FileManager.default
        if fm.fileExists(atPath: certPath.path) {
            guard fm.fileExists(atPath: keyPath.path), let der = unwrapPEM(try String(contentsOf: certPath, encoding: .utf8)) else {
                throw DaemonError.operationFailed(
                    "The certificate '\(certPath.path)' or its key '\(keyPath.path)' is missing or damaged. "
                    + "Restore both files, or delete both to make a new certificate, which clients have to trust again."
                )
            }
            return SelfSignedTLSIdentity(certificateDER: der, privateKeyPEM: try String(contentsOf: keyPath, encoding: .utf8))
        }
        let fresh = try generate(
            commonName: commonName,
            sanDNSNames: sanDNSNames,
            sanIPv4Addresses: sanIPv4Addresses
        )
        try fm.createDirectory(at: certPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: keyPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The certificate comes last: a key alone means that this was interrupted, and is replaced.
        try writePrivately(Data(fresh.privateKeyPEM.utf8), to: keyPath)
        try Data(fresh.certificatePEM.utf8).write(to: certPath, options: .atomic)
        return fresh
    }

    /// Replaces `url` with a file that nobody else can read at any moment: the mode is set as it is created.
    private static func writePrivately(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw DaemonError.operationFailed("Could not create '\(url.path)': \(String(cString: strerror(errno)))")
        }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else {
                throw DaemonError.operationFailed("Could not write '\(url.path)': \(String(cString: strerror(errno)))")
            }
        } catch {
            unlink(temporary.path)
            throw error
        }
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

    /// Parses leaf X.509 certificate metadata (Subject/Issuer CN, serial number,
    /// validity dates, public key algorithm, self-signed status, and SHA-256 fingerprint)
    /// directly from a `NIOSSLCertificate` using a strict ASN.1 DER TLV walker
    /// (ITU-T X.690 / RFC 5280 Section 4.1).
    public static func summarizeCertificate(_ certificate: NIOSSLCertificate) throws -> TLSCertificateSummary {
        let der = try Data(certificate.toDERBytes())
        return summarizeCertificateDER(der)
    }

    /// Parses RFC 5280 Section 4.1 `Certificate` / `TBSCertificate` ASN.1 DER fields
    /// into a `TLSCertificateSummary`, falling back gracefully to fingerprint-only on
    /// truncated or exotic certificates.
    public static func summarizeCertificateDER(_ der: Data) -> TLSCertificateSummary {
        let fp = Data(SHA256.hash(data: der)).map { String(format: "%02X", $0) }.joined(separator: ":")

        // Top-level Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
        var outer = DERReader(data: der)
        guard let certSeq = outer.readTLV(expectedTag: 0x30) else {
            return TLSCertificateSummary(sha256Fingerprint: fp)
        }
        var certBody = DERReader(data: certSeq.value)
        guard let tbsSeq = certBody.readTLV(expectedTag: 0x30) else {
            return TLSCertificateSummary(sha256Fingerprint: fp)
        }

        // TBSCertificate ::= SEQUENCE {
        //   version         [0] EXPLICIT Version DEFAULT v1,
        //   serialNumber        CertificateSerialNumber,
        //   signature           AlgorithmIdentifier,
        //   issuer              Name,
        //   validity            Validity,
        //   subject             Name,
        //   subjectPublicKeyInfo SubjectPublicKeyInfo,
        //   ...
        // } (RFC 5280 Section 4.1)
        var tbs = DERReader(data: tbsSeq.value)
        if tbs.peekTag() == 0xA0 {
            _ = tbs.readTLV() // Optional explicit [0] version tag
        }

        // 1. serialNumber (INTEGER, tag 0x02)
        let serialHex: String? = tbs.readTLV(expectedTag: 0x02).map { elem in
            var bytes = Array(elem.value)
            if bytes.count > 1 && bytes[0] == 0x00 { bytes.removeFirst() }
            return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        }

        // 2. signature AlgorithmIdentifier (SEQUENCE, tag 0x30)
        _ = tbs.readTLV(expectedTag: 0x30)

        // 3. issuer Name (SEQUENCE, tag 0x30)
        let issuerTLV = tbs.readTLV(expectedTag: 0x30)
        let issuerCN = issuerTLV.flatMap { extractCommonName(fromNameDER: $0.value) }

        // 4. validity SEQUENCE { notBefore Time, notAfter Time } (RFC 5280 Section 4.1.2.5)
        var validFromStr: String?
        var validUntilStr: String?
        if let validityTLV = tbs.readTLV(expectedTag: 0x30) {
            var vr = DERReader(data: validityTLV.value)
            if let nb = vr.readTLV() { validFromStr = formatASN1Time(tag: nb.tag, value: nb.value) }
            if let na = vr.readTLV() { validUntilStr = formatASN1Time(tag: na.tag, value: na.value) }
        }

        // 5. subject Name (SEQUENCE, tag 0x30)
        let subjectTLV = tbs.readTLV(expectedTag: 0x30)
        let subjectCN = subjectTLV.flatMap { extractCommonName(fromNameDER: $0.value) }
        let isSelfSigned: Bool = {
            if let issuerRaw = issuerTLV?.value, let subjectRaw = subjectTLV?.value {
                return issuerRaw == subjectRaw
            }
            return true
        }()

        // 6. subjectPublicKeyInfo SEQUENCE { algorithm AlgorithmIdentifier, subjectPublicKey BIT STRING }
        var keyAlg: String?
        if let spkiTLV = tbs.readTLV(expectedTag: 0x30) {
            var sr = DERReader(data: spkiTLV.value)
            if let algSeq = sr.readTLV(expectedTag: 0x30) {
                keyAlg = describePublicKeyAlgorithm(algSeq.value)
            }
        }

        return TLSCertificateSummary(
            sha256Fingerprint: fp,
            subjectCommonName: subjectCN,
            issuerCommonName: issuerCN,
            publicKeyAlgorithm: keyAlg,
            validFrom: validFromStr,
            validUntil: validUntilStr,
            serialNumber: serialHex,
            isSelfSigned: isSelfSigned
        )
    }

    // MARK: - Minimal RFC 5280 / X.690 ASN.1 DER Reader

    /// Strict single-pass ASN.1 DER TLV cursor (ITU-T X.690 Section 8.1).
    private struct DERReader {
        let data: Data
        var offset: Int

        init(data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        func peekTag() -> UInt8? {
            guard offset < data.endIndex else { return nil }
            return data[offset]
        }

        mutating func readTLV(expectedTag: UInt8? = nil) -> (tag: UInt8, value: Data)? {
            guard offset < data.endIndex else { return nil }
            let tag = data[offset]
            if let expectedTag, tag != expectedTag { return nil }
            var idx = offset + 1
            guard idx < data.endIndex else { return nil }

            // Length octets (ITU-T X.690 Section 8.1.3)
            let lenByte = data[idx]
            idx += 1
            let length: Int
            if (lenByte & 0x80) == 0 {
                length = Int(lenByte)
            } else {
                let count = Int(lenByte & 0x7F)
                guard count > 0 && count <= 4 && idx + count <= data.endIndex else { return nil }
                var acc = 0
                for _ in 0..<count {
                    acc = (acc << 8) | Int(data[idx])
                    idx += 1
                }
                length = acc
            }

            guard length >= 0 && idx + length <= data.endIndex else { return nil }
            let val = data[idx..<(idx + length)]
            offset = idx + length
            return (tag, val)
        }
    }

    /// Extracts the `id-at-commonName` (OID `2.5.4.3`, DER `55 04 03`) string from an X.509 `Name` SEQUENCE.
    private static func extractCommonName(fromNameDER nameData: Data) -> String? {
        let cnOIDBytes = Data([0x55, 0x04, 0x03])
        var rdnReader = DERReader(data: nameData)
        while let rdnSet = rdnReader.readTLV(expectedTag: 0x31) {
            var setReader = DERReader(data: rdnSet.value)
            while let atv = setReader.readTLV(expectedTag: 0x30) {
                var atvReader = DERReader(data: atv.value)
                if let oid = atvReader.readTLV(expectedTag: 0x06),
                   oid.value == cnOIDBytes,
                   let val = atvReader.readTLV(),
                   let str = String(data: val.value, encoding: .utf8),
                   !str.isEmpty {
                    return str
                }
            }
        }
        return nil
    }

    /// Maps common RFC 5480 / RFC 3279 / RFC 8410 SubjectPublicKeyInfo OIDs to readable labels.
    private static func describePublicKeyAlgorithm(_ algData: Data) -> String? {
        var r = DERReader(data: algData)
        guard let algOID = r.readTLV(expectedTag: 0x06) else { return nil }
        let paramOID = r.readTLV(expectedTag: 0x06)?.value

        // id-ecPublicKey (1.2.840.10045.2.1)
        if algOID.value == Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) {
            if paramOID == Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]) {
                return "ECDSA P-256"
            }
            if paramOID == Data([0x2B, 0x81, 0x04, 0x00, 0x22]) {
                return "ECDSA P-384"
            }
            return "ECDSA"
        }
        // rsaEncryption (1.2.840.113549.1.1.1)
        if algOID.value == Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) {
            return "RSA"
        }
        // id-Ed25519 (1.3.101.112)
        if algOID.value == Data([0x2B, 0x65, 0x70]) {
            return "Ed25519"
        }
        return "X.509 Key"
    }

    /// Parses RFC 5280 Section 4.1.2.5 `UTCTime` (`0x17`, `YYMMDDHHMMSSZ`) or
    /// `GeneralizedTime` (`0x18`, `YYYYMMDDHHMMSSZ`) into a concise date string (`MMM d, yyyy`).
    private static func formatASN1Time(tag: UInt8, value: Data) -> String? {
        guard let raw = String(data: value, encoding: .ascii) else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        if tag == 0x17 {
            parser.dateFormat = "yyMMddHHmmss'Z'"
        } else if tag == 0x18 {
            parser.dateFormat = "yyyyMMddHHmmss'Z'"
        } else {
            return nil
        }
        guard let date = parser.date(from: raw) else { return nil }
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        out.dateFormat = "MMM d, yyyy"
        return out.string(from: date)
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
        privateKey: P384.Signing.PrivateKey,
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

        // ecdsa-with-SHA384 OID: 1.2.840.10045.4.3.3 (RFC 5758 Section 3.2)
        let ecdsaSHA384Alg = derSequence([derOID([1, 2, 840, 10045, 4, 3, 3])])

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

        // SubjectPublicKeyInfo for P-384 uncompressed point (0x04 || X || Y) per RFC 5480 Section 2.1.1
        let spkiAlg = derSequence([
            derOID([1, 2, 840, 10045, 2, 1]),    // id-ecPublicKey
            derOID([1, 3, 132, 0, 34]),          // secp384r1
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
            ecdsaSHA384Alg,
            dn,
            validity,
            dn,
            spki,
            extensionsWrapper,
        ])

        // Sign TBSCertificate with ECDSA P-384 and SHA-384 (DER-encoded signature)
        let signature = try privateKey.signature(for: tbs).derRepresentation

        return derSequence([
            tbs,
            ecdsaSHA384Alg,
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
