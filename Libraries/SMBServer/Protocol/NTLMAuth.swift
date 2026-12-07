// NTLMAuth.swift
// SMBServer
//
// Pure-Swift, cross-platform NTLMSSP / NTLMv2 authentication helpers
// Reference: [MS-NLMP] Sections 2.2.1, 3.3.2

import Foundation

/// Authentication configuration for the SMB server
public enum SMBAuthConfiguration: Sendable, Equatable {
    /// Allow guest/anonymous authentication (only appropriate on loopback or explicitly opted in)
    case guest
    /// Require NTLMv2 authentication matching the given username and password
    case credentials(username: String, password: String)
}

/// Pure-Swift NTLMv2 cryptography and message parsing/building
public enum NTLMAuth {
    /// NTLMSSP signature ("NTLMSSP\0")
    public static let signature: [UInt8] = [0x4E, 0x54, 0x4C, 0x4D, 0x53, 0x53, 0x50, 0x00]

    /// Parsed NTLMSSP_AUTHENTICATE (Type 3) fields
    public struct AuthenticateMessage: Sendable {
        public let lmResponse: Data
        public let ntResponse: Data
        public let domain: String
        public let username: String
        public let workstation: String
        public let encryptedSessionKey: Data
        public let flags: UInt32
    }

    /// Generate an 8-byte cryptographically secure random server challenge
    public static func generateServerChallenge() -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }

    /// Generate a non-zero 64-bit cryptographically secure random session ID
    public static func generateSessionId() -> UInt64 {
        var rng = SystemRandomNumberGenerator()
        var id: UInt64 = 0
        repeat {
            id = UInt64.random(in: 1...UInt64.max, using: &rng)
        } while id == 0 || id == UInt64.max
        return id
    }

    /// Build an NTLMSSP_CHALLENGE (Type 2) message per [MS-NLMP] 2.2.1.2
    public static func buildChallengeMessage(
        serverChallenge: Data,
        serverName: String,
        domainName: String = "WORKGROUP",
        timestamp: UInt64? = nil
    ) -> Data {
        let resolvedTimestamp = timestamp ?? SMB2NegotiateResponse.currentFileTime()
        var challenge = Data()
        challenge.append(contentsOf: signature)
        appendUInt32LE(2, to: &challenge) // Type 2: CHALLENGE_MESSAGE

        let targetNameData = domainName.data(using: .utf16LittleEndian) ?? Data()
        let computerNameData = serverName.data(using: .utf16LittleEndian) ?? Data()

        // Fixed header size is 56 bytes (includes 8-byte Version field)
        let headerSize: UInt32 = 56
        let targetNameOffset: UInt32 = headerSize
        appendUInt16LE(UInt16(targetNameData.count), to: &challenge)
        appendUInt16LE(UInt16(targetNameData.count), to: &challenge)
        appendUInt32LE(targetNameOffset, to: &challenge)

        // Negotiate flags:
        // UNICODE (0x00000001) | REQUEST_TARGET (0x00000004) | NTLM (0x00000200) |
        // TARGET_TYPE_SERVER (0x00020000) | EXTENDED_SESSIONSECURITY (0x00080000) |
        // TARGET_INFO (0x00800000) | VERSION (0x02000000) | 128 (0x20000000) | KEY_EXCH (0x40000000)
        // Note: Do NOT set NEGOTIATE_SIGN / ALWAYS_SIGN unless message signing is active
        let flags: UInt32 = 0x628A_0205
        appendUInt32LE(flags, to: &challenge)

        // ServerChallenge (8 bytes)
        if serverChallenge.count == 8 {
            challenge.append(serverChallenge)
        } else {
            var padded = Data(serverChallenge.prefix(8))
            if padded.count < 8 { padded.append(Data(count: 8 - padded.count)) }
            challenge.append(padded)
        }

        // Reserved (8 bytes)
        challenge.append(contentsOf: [UInt8](repeating: 0, count: 8))

        // TargetInfo AV_PAIRs per [MS-NLMP] 2.2.2.1:
        // MsvAvNbComputerName (1), MsvAvNbDomainName (2), MsvAvTimestamp (7), MsvAvEOL (0)
        var targetInfo = Data()
        appendAVPair(id: 1, value: computerNameData, to: &targetInfo)
        appendAVPair(id: 2, value: targetNameData, to: &targetInfo)
        var ts = Data()
        appendUInt64LE(resolvedTimestamp, to: &ts)
        appendAVPair(id: 7, value: ts, to: &targetInfo)
        appendAVPair(id: 0, value: Data(), to: &targetInfo)

        let targetInfoOffset = targetNameOffset + UInt32(targetNameData.count)
        appendUInt16LE(UInt16(targetInfo.count), to: &challenge)
        appendUInt16LE(UInt16(targetInfo.count), to: &challenge)
        appendUInt32LE(targetInfoOffset, to: &challenge)

        // Version (8 bytes)
        challenge.append(0x06)
        challenge.append(0x01)
        appendUInt16LE(7600, to: &challenge)
        challenge.append(contentsOf: [0x00, 0x00, 0x00])
        challenge.append(0x0F) // NTLMSSP_REVISION_W2K3

        challenge.append(targetNameData)
        challenge.append(targetInfo)
        return challenge
    }

    /// Parse an NTLMSSP_AUTHENTICATE (Type 3) message per [MS-NLMP] 2.2.1.3
    public static func parseAuthenticateMessage(_ data: Data) -> AuthenticateMessage? {
        // Minimum Type 3 fixed header is 64 bytes (signature 8 + type 4 + 6*8 field descriptors + flags 4)
        guard data.count >= 64 else { return nil }
        guard data.prefix(8) == Data(signature) else { return nil }
        guard readUInt32LE(data, at: 8) == 3 else { return nil }

        guard let lmResponse = readField(data, descriptorOffset: 12),
              let ntResponse = readField(data, descriptorOffset: 20),
              let domainData = readField(data, descriptorOffset: 28),
              let userData = readField(data, descriptorOffset: 36),
              let workstationData = readField(data, descriptorOffset: 44),
              let sessionKeyData = readField(data, descriptorOffset: 52) else {
            return nil
        }

        let flags = readUInt32LE(data, at: 60)
        let isUnicode = (flags & 0x0000_0001) != 0

        let encoding: String.Encoding = isUnicode ? .utf16LittleEndian : .isoLatin1
        let domain = String(data: domainData, encoding: encoding) ?? ""
        let username = String(data: userData, encoding: encoding) ?? ""
        let workstation = String(data: workstationData, encoding: encoding) ?? ""

        return AuthenticateMessage(
            lmResponse: lmResponse,
            ntResponse: ntResponse,
            domain: domain,
            username: username,
            workstation: workstation,
            encryptedSessionKey: sessionKeyData,
            flags: flags
        )
    }

    /// Verify an NTLMv2 response per [MS-NLMP] Section 3.3.2 in constant time
    public static func verifyNTLMv2(
        message: AuthenticateMessage,
        serverChallenge: Data,
        expectedUsername: String,
        expectedPassword: String
    ) -> Bool {
        // Username comparison (case-insensitive per Windows/NTLM semantics)
        guard message.username.caseInsensitiveCompare(expectedUsername) == .orderedSame else {
            return false
        }
        // NTLMv2 NTChallengeResponse must contain at least 16-byte NTProofStr + 28-byte NTLMv2_CLIENT_CHALLENGE
        guard serverChallenge.count == 8, message.ntResponse.count >= 16 + 28 else {
            return false
        }

        let providedProof = message.ntResponse.prefix(16)
        let clientBlob = message.ntResponse.dropFirst(16)

        // Verify client blob RespType == 1 and HiRespType == 1
        guard clientBlob.count >= 2,
              clientBlob[clientBlob.startIndex] == 0x01,
              clientBlob[clientBlob.startIndex + 1] == 0x01 else {
            return false
        }

        // Compute NTOWFv2(Passwd, User, UserDom) = HMAC_MD5(MD4(UNICODE(Passwd)), UNICODE(UPPER(User) + UserDom))
        let ntHash = md4(expectedPassword.data(using: .utf16LittleEndian) ?? Data())
        let userAndDomain = (message.username.uppercased() + message.domain).data(using: .utf16LittleEndian) ?? Data()
        let responseKeyNT = hmacMD5(key: ntHash, message: userAndDomain)

        var challengeAndBlob = Data(capacity: 8 + clientBlob.count)
        challengeAndBlob.append(serverChallenge)
        challengeAndBlob.append(clientBlob)
        let expectedProof = hmacMD5(key: responseKeyNT, message: challengeAndBlob)

        return constantTimeEqual(Data(providedProof), expectedProof)
    }

    /// Compute an NTLMv2 NTChallengeResponse (useful for testing)
    public static func computeNTLMv2Response(
        username: String,
        password: String,
        domain: String,
        serverChallenge: Data,
        clientBlob: Data
    ) -> Data {
        let ntHash = md4(password.data(using: .utf16LittleEndian) ?? Data())
        let userAndDomain = (username.uppercased() + domain).data(using: .utf16LittleEndian) ?? Data()
        let responseKeyNT = hmacMD5(key: ntHash, message: userAndDomain)

        var challengeAndBlob = Data(capacity: serverChallenge.count + clientBlob.count)
        challengeAndBlob.append(serverChallenge)
        challengeAndBlob.append(clientBlob)
        let proof = hmacMD5(key: responseKeyNT, message: challengeAndBlob)

        var out = Data(capacity: 16 + clientBlob.count)
        out.append(proof)
        out.append(clientBlob)
        return out
    }

    /// Constant-time comparison of two equal-length byte sequences
    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= (x ^ y)
        }
        return diff == 0
    }

    // MARK: - Pure-Swift MD4 (RFC 1320)

    public static func md4(_ input: Data) -> Data {
        var msg = [UInt8](input)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 0, to: 64, by: 8) {
            msg.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var a: UInt32 = 0x67452301
        var b: UInt32 = 0xEFCDAB89
        var c: UInt32 = 0x98BADCFE
        var d: UInt32 = 0x10325476

        @inline(__always) func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
        @inline(__always) func f(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (~x & z) }
        @inline(__always) func g(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (x & z) | (y & z) }
        @inline(__always) func h(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { x ^ y ^ z }

        var x = [UInt32](repeating: 0, count: 16)
        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            for i in 0..<16 {
                let o = chunkStart + i * 4
                x[i] = UInt32(msg[o]) | (UInt32(msg[o + 1]) << 8) | (UInt32(msg[o + 2]) << 16) | (UInt32(msg[o + 3]) << 24)
            }
            let aa = a, bb = b, cc = c, dd = d

            // Round 1
            let r1Shifts: [UInt32] = [3, 7, 11, 19]
            for i in 0..<16 {
                let s = r1Shifts[i % 4]
                switch i % 4 {
                case 0: a = rotl(a &+ f(b, c, d) &+ x[i], s)
                case 1: d = rotl(d &+ f(a, b, c) &+ x[i], s)
                case 2: c = rotl(c &+ f(d, a, b) &+ x[i], s)
                default: b = rotl(b &+ f(c, d, a) &+ x[i], s)
                }
            }
            // Round 2
            let r2Order = [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]
            let r2Shifts: [UInt32] = [3, 5, 9, 13]
            for i in 0..<16 {
                let s = r2Shifts[i % 4]
                let k = r2Order[i]
                switch i % 4 {
                case 0: a = rotl(a &+ g(b, c, d) &+ x[k] &+ 0x5A827999, s)
                case 1: d = rotl(d &+ g(a, b, c) &+ x[k] &+ 0x5A827999, s)
                case 2: c = rotl(c &+ g(d, a, b) &+ x[k] &+ 0x5A827999, s)
                default: b = rotl(b &+ g(c, d, a) &+ x[k] &+ 0x5A827999, s)
                }
            }
            // Round 3
            let r3Order = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]
            let r3Shifts: [UInt32] = [3, 9, 11, 15]
            for i in 0..<16 {
                let s = r3Shifts[i % 4]
                let k = r3Order[i]
                switch i % 4 {
                case 0: a = rotl(a &+ h(b, c, d) &+ x[k] &+ 0x6ED9EBA1, s)
                case 1: d = rotl(d &+ h(a, b, c) &+ x[k] &+ 0x6ED9EBA1, s)
                case 2: c = rotl(c &+ h(d, a, b) &+ x[k] &+ 0x6ED9EBA1, s)
                default: b = rotl(b &+ h(c, d, a) &+ x[k] &+ 0x6ED9EBA1, s)
                }
            }

            a = a &+ aa; b = b &+ bb; c = c &+ cc; d = d &+ dd
        }

        var out = Data(capacity: 16)
        appendUInt32LE(a, to: &out)
        appendUInt32LE(b, to: &out)
        appendUInt32LE(c, to: &out)
        appendUInt32LE(d, to: &out)
        return out
    }

    // MARK: - Pure-Swift MD5 (RFC 1321) + HMAC-MD5 (RFC 2104)

    public static func md5(_ input: Data) -> Data {
        let s: [UInt32] = [
            7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,
            5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,
            4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,
            6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21
        ]
        let k: [UInt32] = [
            0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
            0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
            0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
            0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
            0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
            0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
            0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
            0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391
        ]

        var msg = [UInt8](input)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 0, to: 64, by: 8) {
            msg.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var a0: UInt32 = 0x67452301
        var b0: UInt32 = 0xEFCDAB89
        var c0: UInt32 = 0x98BADCFE
        var d0: UInt32 = 0x10325476

        var m = [UInt32](repeating: 0, count: 16)
        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            for i in 0..<16 {
                let o = chunkStart + i * 4
                m[i] = UInt32(msg[o]) | (UInt32(msg[o + 1]) << 8) | (UInt32(msg[o + 2]) << 16) | (UInt32(msg[o + 3]) << 24)
            }
            var a = a0, b = b0, c = c0, d = d0
            for i in 0..<64 {
                let f: UInt32
                let g: Int
                if i < 16 {
                    f = (b & c) | (~b & d)
                    g = i
                } else if i < 32 {
                    f = (d & b) | (~d & c)
                    g = (5 * i + 1) % 16
                } else if i < 48 {
                    f = b ^ c ^ d
                    g = (3 * i + 5) % 16
                } else {
                    f = c ^ (b | ~d)
                    g = (7 * i) % 16
                }
                let temp = a &+ f &+ k[i] &+ m[g]
                a = d
                d = c
                c = b
                b = b &+ ((temp << s[i]) | (temp >> (32 - s[i])))
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }

        var out = Data(capacity: 16)
        appendUInt32LE(a0, to: &out)
        appendUInt32LE(b0, to: &out)
        appendUInt32LE(c0, to: &out)
        appendUInt32LE(d0, to: &out)
        return out
    }

    public static func hmacMD5(key: Data, message: Data) -> Data {
        var k = key.count > 64 ? [UInt8](md5(key)) : [UInt8](key)
        if k.count < 64 {
            k.append(contentsOf: [UInt8](repeating: 0, count: 64 - k.count))
        }
        let iPad = k.map { $0 ^ 0x36 }
        let oPad = k.map { $0 ^ 0x5C }

        var inner = Data(iPad)
        inner.append(message)
        let innerHash = md5(inner)

        var outer = Data(oPad)
        outer.append(innerHash)
        return md5(outer)
    }

    // MARK: - Private Binary Helpers

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 0, to: 64, by: 8) {
            data.append(UInt8((value >> shift) & 0xFF))
        }
    }

    private static func appendAVPair(id: UInt16, value: Data, to data: inout Data) {
        appendUInt16LE(id, to: &data)
        appendUInt16LE(UInt16(value.count), to: &data)
        data.append(value)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readField(_ data: Data, descriptorOffset: Int) -> Data? {
        guard descriptorOffset + 8 <= data.count else { return nil }
        let length = Int(readUInt16LE(data, at: descriptorOffset))
        let offset = Int(readUInt32LE(data, at: descriptorOffset + 4))
        if length == 0 { return Data() }
        guard offset >= 0, length <= data.count, offset <= data.count - length else { return nil }
        let start = data.startIndex + offset
        return Data(data[start..<(start + length)])
    }
}
