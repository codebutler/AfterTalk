// DHXAuthTests.swift
// AfterTalk Tests
//
// Comprehensive unit tests for BigUInt, CAST128, DHX2Auth, DHCAST128Auth,
// and full end-to-end mock server handshakes through AFPClient.

import Testing
import Foundation
@testable import AFPProtocol
import Utilities

#if canImport(CommonCrypto)
import CommonCrypto
#endif

// MARK: - Hex Helpers

private func hexBytes(_ hex: String) -> [UInt8] {
    let cleaned = hex.filter { !$0.isWhitespace }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(cleaned.count / 2)
    var idx = cleaned.startIndex
    while idx < cleaned.endIndex {
        let next = cleaned.index(idx, offsetBy: 2)
        bytes.append(UInt8(cleaned[idx..<next], radix: 16)!)
        idx = next
    }
    return bytes
}

private func toHex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

// RFC 2409 Oakley Group 2 (1024-bit safe prime, g = 2)
private let rfc2409Prime1024: [UInt8] = hexBytes("""
    FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
    29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
    EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
    E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
    EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE65381
    FFFFFFFF FFFFFFFF
    """)

// RFC 3526 Group 14 (2048-bit safe prime, g = 2)
private let rfc3526Prime2048: [UInt8] = hexBytes("""
    FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1
    29024E08 8A67CC74 020BBEA6 3B139B22 514A0879 8E3404DD
    EF9519B3 CD3A431B 302B0A6D F25F1437 4FE1356D 6D51C245
    E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED
    EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE45B3D
    C2007CB8 A163BF05 98DA4836 1C55D39A 69163FA8 FD24CF5F
    83655D23 DCA3AD96 1C62F356 208552BB 9ED52907 7096966D
    670C354E 4ABC9804 F1746C08 CA18217C 32905E46 2E36CE3B
    E39E772C 180E8603 9B2783A2 EC07A28F B5C55DF0 6F4C52C9
    DE2BCBF6 95581718 3995497C EA956AE5 15D22618 98FA0510
    15728E5A 8AACAA68 FFFFFFFF FFFFFFFF
    """)

// MARK: - BigUInt Tests

@Suite("BigUInt Modular Arithmetic Tests")
struct BigUIntTests {

    @Test("Small modular exponentiation test vectors")
    func smallModPowVectors() {
        // 4^13 mod 497 = 445 (classic Schneier textbook vector)
        #expect(BigUInt(4).modularPow(BigUInt(13), modulus: BigUInt(497)) == BigUInt(445))
        // 2^100 mod 1000000007 = 976371285
        #expect(BigUInt(2).modularPow(BigUInt(100), modulus: BigUInt(1_000_000_007)) == BigUInt(976_371_285))
        // Even modulus fallback: 3^25 mod 1000 = 847288609443 mod 1000 = 443
        #expect(BigUInt(3).modularPow(BigUInt(25), modulus: BigUInt(1000)) == BigUInt(443))
        // Edge cases
        #expect(BigUInt(7).modularPow(BigUInt(0), modulus: BigUInt(13)) == BigUInt(1))
        #expect(BigUInt(0).modularPow(BigUInt(5), modulus: BigUInt(13)) == BigUInt(0))
        #expect(BigUInt(5).modularPow(BigUInt(3), modulus: BigUInt(1)) == BigUInt(0))
    }

    @Test("128-bit DHCAST128 prime Diffie-Hellman agreement and Fermat's Little Theorem")
    func dhcast128PrimeAgreement() {
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)
        // Fermat's Little Theorem: g^(p-1) mod p == 1 for prime p
        #expect(g.modularPow(p.subtracting(BigUInt(1)), modulus: p) == BigUInt(1))

        let ra = BigUInt(bigEndianBytes: hexBytes("1234567890ABCDEF1122334455667788"))
        let rb = BigUInt(bigEndianBytes: hexBytes("0FEDCBA98765432199AABBCCDDEEFF01"))
        let ma = g.modularPow(ra, modulus: p)
        let mb = g.modularPow(rb, modulus: p)
        let ka = mb.modularPow(ra, modulus: p)
        let kb = ma.modularPow(rb, modulus: p)
        #expect(ka == kb)
        #expect(!ka.isZero)
    }

    @Test("1024-bit Oakley Group 2 Diffie-Hellman agreement")
    func oakley1024Agreement() {
        let p = BigUInt(bigEndianBytes: rfc2409Prime1024)
        let g = BigUInt(2)
        // Fermat's Little Theorem on 1024-bit prime
        #expect(g.modularPow(p.subtracting(BigUInt(1)), modulus: p) == BigUInt(1))

        let ra = BigUInt(bigEndianBytes: Array(repeating: 0x5A, count: 128))
        let rb = BigUInt(bigEndianBytes: Array(repeating: 0x3C, count: 128))
        let ma = g.modularPow(ra, modulus: p)
        let mb = g.modularPow(rb, modulus: p)
        #expect(mb.modularPow(ra, modulus: p) == ma.modularPow(rb, modulus: p))
        #expect(ma.bigEndianBytes(paddedTo: 128).count == 128)
    }

    @Test("2048-bit RFC 3526 Group 14 Diffie-Hellman agreement")
    func rfc3526Group14Agreement() {
        let p = BigUInt(bigEndianBytes: rfc3526Prime2048)
        let g = BigUInt(2)
        let ra = BigUInt(bigEndianBytes: hexBytes("7F" + String(repeating: "A5", count: 255)))
        let rb = BigUInt(bigEndianBytes: hexBytes("55" + String(repeating: "3C", count: 255)))
        let ma = g.modularPow(ra, modulus: p)
        let mb = g.modularPow(rb, modulus: p)
        #expect(mb.modularPow(ra, modulus: p) == ma.modularPow(rb, modulus: p))
        #expect(ma.bigEndianBytes(paddedTo: 256).count == 256)
    }

    /// Values computed with Python's `pow`: DHCAST128 (128-bit) and DHX2 (1024-bit).
    @Test("Known answers for the AFP Diffie-Hellman groups")
    func diffieHellmanKnownAnswers() {
        let p128 = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)
        let exponent = BigUInt(bigEndianBytes: hexBytes("1234567890ABCDEF1122334455667788"))
        #expect(toHex(g.modularPow(exponent, modulus: p128).bigEndianBytes(paddedTo: 16))
            == "9fbde84245a794d70b7a2326939cc44c")
        // A result shorter than the modulus keeps its leading zeros when padded, and only then.
        let short = g.modularPow(BigUInt(635), modulus: p128)
        #expect(toHex(short.bigEndianBytes(paddedTo: 16)) == "003939472bc36ca6e63a13aa4e222905")
        #expect(toHex(short.minimalBigEndianBytes()) == "3939472bc36ca6e63a13aa4e222905")

        let p1024 = BigUInt(bigEndianBytes: rfc2409Prime1024)
        let ra = BigUInt(bigEndianBytes: Array(repeating: 0x5A, count: 128))
        #expect(toHex(BigUInt(2).modularPow(ra, modulus: p1024).bigEndianBytes(paddedTo: 128)) == """
            16b7fff8d04e6a9fe2a07659d1efd29c34096cf2562145a88c20ad5421db8926\
            87e36b5803a2d5f758ab3303fd86c21e177e6f1f1996d473376d49c63a29c2d2\
            2ffbbbcde1d5c13481f96b7d30916ff18c2911563acabc834dc98fefb24a9c75\
            3cf519ef27e456269f9f72b4410a7e71a9a896a06d871d4a4c620d3ccfc66da1
            """)
    }

    @Test("Big-endian byte padding preserves leading zeros")
    func bigEndianPadding() {
        let v = BigUInt(0x0102)
        let padded = v.bigEndianBytes(paddedTo: 8)
        #expect(padded == [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x02])
        #expect(BigUInt(bigEndianBytes: padded) == v)
    }

    @Test("128-bit big-endian nonce increment carry propagation")
    func incrementBigEndian128Carry() {
        // Simple increment
        let simple = hexBytes("00000000000000000000000000000001")
        #expect(BigUInt.incrementBigEndian128(simple) == hexBytes("00000000000000000000000000000002"))

        // Multi-byte carry across middle boundary
        let carryMid = hexBytes("0123456789ABCDEFFFFFFFFFFFFFFFFF")
        #expect(BigUInt.incrementBigEndian128(carryMid) == hexBytes("0123456789ABCDF00000000000000000"))

        // Single-byte rollover
        let carryOne = hexBytes("000000000000000000000000000000FF")
        #expect(BigUInt.incrementBigEndian128(carryOne) == hexBytes("00000000000000000000000000000100"))

        // Full 128-bit wrap
        let allFF = Array(repeating: UInt8(0xFF), count: 16)
        #expect(BigUInt.incrementBigEndian128(allFF) == Array(repeating: UInt8(0x00), count: 16))
    }
}

// MARK: - CAST-128 Tests

@Suite("CAST-128 RFC 2144 Tests")
struct CAST128Tests {

    @Test("RFC 2144 Appendix B.1 official test vectors (128-bit, 80-bit, 40-bit)")
    func rfc2144AppendixB1() throws {
        let plaintext = hexBytes("01 23 45 67 89 AB CD EF")

        // 128-bit key (16 rounds)
        let key128 = hexBytes("01 23 45 67 12 34 56 78 23 45 67 89 34 56 78 9A")
        let expected128 = hexBytes("23 8B 4F E5 84 7E 44 B2")
        let ct128 = try CAST128.encryptBlock(plaintext, key: key128)
        #expect(ct128 == expected128)
        #expect(try CAST128.decryptBlock(ct128, key: key128) == plaintext)

        // 80-bit key (12 rounds)
        let key80 = hexBytes("01 23 45 67 12 34 56 78 23 45")
        let expected80 = hexBytes("EB 6A 71 1A 2C 02 27 1B")
        let ct80 = try CAST128.encryptBlock(plaintext, key: key80)
        #expect(ct80 == expected80)
        #expect(try CAST128.decryptBlock(ct80, key: key80) == plaintext)

        // 40-bit key (12 rounds)
        let key40 = hexBytes("01 23 45 67 12")
        let expected40 = hexBytes("7A C8 16 D1 6E 9B 30 2E")
        let ct40 = try CAST128.encryptBlock(plaintext, key: key40)
        #expect(ct40 == expected40)
        #expect(try CAST128.decryptBlock(ct40, key: key40) == plaintext)
    }

    @Test("CAST-128-CBC round-trip with Apple C2SIV and S2CIV")
    func cbcRoundTripWithAppleIVs() throws {
        #expect(String(bytes: DHXConstants.c2sIV, encoding: .ascii) == "LWallace")
        #expect(String(bytes: DHXConstants.s2cIV, encoding: .ascii) == "CJalbert")

        let key = hexBytes("0123456789ABCDEF1032547698BADCFE")
        let plaintext = (0..<272).map { UInt8($0 & 0xFF) } // exact DHX2 Stage 3 payload size

        let ctC2S = try CAST128.encryptCBC(plaintext, key: key, iv: DHXConstants.c2sIV)
        #expect(ctC2S.count == 272)
        #expect(ctC2S != plaintext)
        #expect(try CAST128.decryptCBC(ctC2S, key: key, iv: DHXConstants.c2sIV) == plaintext)

        // Different IV must produce different ciphertext
        let ctS2C = try CAST128.encryptCBC(plaintext, key: key, iv: DHXConstants.s2cIV)
        #expect(ctS2C != ctC2S)
        #expect(try CAST128.decryptCBC(ctS2C, key: key, iv: DHXConstants.s2cIV) == plaintext)
    }

    #if canImport(CommonCrypto)
    @Test("CAST-128-CBC matches Apple CommonCrypto kCCAlgorithmCAST byte-for-byte")
    func cbcMatchesCommonCrypto() throws {
        let key = hexBytes("0123456712345678234567893456789A")
        let iv = DHXConstants.c2sIV
        let plaintext = (0..<80).map { UInt8(($0 * 17 + 3) & 0xFF) }

        let pureSwiftCT = try CAST128.encryptCBC(plaintext, key: key, iv: iv)

        var ccOut = [UInt8](repeating: 0, count: plaintext.count)
        var outLen = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmCAST),
            CCOptions(0), // CBC mode, no padding
            key, key.count,
            iv,
            plaintext, plaintext.count,
            &ccOut, ccOut.count,
            &outLen
        )
        #expect(status == kCCSuccess)
        #expect(outLen == plaintext.count)
        #expect(pureSwiftCT == ccOut)
    }
    #endif

    @Test("CAST-128 rejects invalid key, IV, and block sizes")
    func rejectsInvalidParameters() {
        let validKey = Array(repeating: UInt8(0x11), count: 16)
        let validIV = DHXConstants.c2sIV
        let validData = Array(repeating: UInt8(0x22), count: 16)

        #expect(throws: CAST128.CipherError.invalidKeySize(4)) {
            _ = try CAST128.encryptCBC(validData, key: [1, 2, 3, 4], iv: validIV)
        }
        #expect(throws: CAST128.CipherError.invalidKeySize(17)) {
            _ = try CAST128.encryptCBC(validData, key: Array(repeating: 0, count: 17), iv: validIV)
        }
        #expect(throws: CAST128.CipherError.invalidIVSize(16)) {
            _ = try CAST128.encryptCBC(validData, key: validKey, iv: Array(repeating: 0, count: 16))
        }
        #expect(throws: CAST128.CipherError.invalidBlockSize(15)) {
            _ = try CAST128.encryptCBC(Array(repeating: 0, count: 15), key: validKey, iv: validIV)
        }
    }
}

// MARK: - Mock DHX2 / DHCAST128 Server State Machines

/// Spec-faithful mock DHX2 server matching Netatalk `uams_dhx2_pam.c`.
final class MockDHX2Server: @unchecked Sendable {
    let expectedUsername: String
    let expectedPassword: String
    let expectedVersion: String
    let expectLoginExt: Bool
    let primeBytes: [UInt8]
    let generator: UInt32
    let serverPrivateKey: BigUInt
    let sessionID: UInt16
    let serverNonce: [UInt8]
    var tamperClientNonce = false
    var tamperStage2ID = false

    private var stage = 0
    private var derivedKey: [UInt8] = []
    private(set) var receivedUsername: String?
    private(set) var receivedPassword: String?
    private(set) var authenticated = false

    init(
        expectedUsername: String,
        expectedPassword: String,
        expectedVersion: String = "AFP2.2",
        expectLoginExt: Bool = false,
        primeBytes: [UInt8] = rfc2409Prime1024,
        generator: UInt32 = 2,
        serverPrivateKey: [UInt8] = hexBytes("2A" + String(repeating: "7E", count: 127)),
        sessionID: UInt16 = 0x1337,
        serverNonce: [UInt8] = hexBytes("00112233445566778899AABBCCDDEEFF")
    ) {
        self.expectedUsername = expectedUsername
        self.expectedPassword = expectedPassword
        self.expectedVersion = expectedVersion
        self.expectLoginExt = expectLoginExt
        self.primeBytes = primeBytes
        self.generator = generator
        self.serverPrivateKey = BigUInt(bigEndianBytes: serverPrivateKey)
        self.sessionID = sessionID
        self.serverNonce = serverNonce
    }

    func handle(_ cmd: Data) throws -> Data {
        let bytes = Array(cmd)
        guard !bytes.isEmpty else { throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }

        switch stage {
        case 0:
            return try handleStage1(bytes)
        case 1:
            return try handleStage2(bytes)
        case 2:
            return try handleStage3(bytes)
        default:
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
    }

    private func handleStage1(_ bytes: [UInt8]) throws -> Data {
        var idx = 0
        if expectLoginExt {
            guard bytes.count >= 6, bytes[0] == AFPCommand.loginExt.rawValue, bytes[1] == 0, bytes[2] == 0, bytes[3] == 0 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            idx = 4
        } else {
            guard bytes[0] == AFPCommand.login.rawValue else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            idx = 1
        }

        // AFPVersion Pascal string
        let vLen = Int(bytes[idx]); idx += 1
        let version = String(bytes: bytes[idx..<(idx + vLen)], encoding: .utf8)!
        idx += vLen
        guard version == expectedVersion else {
            throw AFPError.afpError(code: AFPResultCode.badVersNum.rawValue)
        }

        // UAM Pascal string
        let uamLen = Int(bytes[idx]); idx += 1
        let uam = String(bytes: bytes[idx..<(idx + uamLen)], encoding: .utf8)!
        idx += uamLen
        guard uam == "DHX2" else {
            throw AFPError.afpError(code: AFPResultCode.badUAM.rawValue)
        }

        if expectLoginExt {
            // Typed UTF-8 username: type=3, len(2), bytes
            guard bytes[idx] == 3 else { throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }
            idx += 1
            let nameLen = Int((UInt16(bytes[idx]) << 8) | UInt16(bytes[idx + 1]))
            idx += 2
            receivedUsername = String(bytes: bytes[idx..<(idx + nameLen)], encoding: .utf8)
            idx += nameLen
            // Empty directory service name: type=3, len=0
            guard idx + 3 <= bytes.count, bytes[idx] == 3, bytes[idx + 1] == 0, bytes[idx + 2] == 0 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
        } else {
            // Pascal username (+ optional even pad)
            let nameLen = Int(bytes[idx]); idx += 1
            receivedUsername = String(bytes: bytes[idx..<(idx + nameLen)], encoding: .utf8)
            idx += nameLen
            // Verify packet is padded to even boundary
            guard bytes.count % 2 == 0 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
        }

        guard receivedUsername == expectedUsername else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        // Compute Mb = g^Rb mod p
        let p = BigUInt(bigEndianBytes: primeBytes)
        let g = BigUInt(UInt64(generator))
        let mb = g.modularPow(serverPrivateKey, modulus: p).bigEndianBytes(paddedTo: primeBytes.count)

        var reply = Data()
        reply.append(UInt8(sessionID >> 8))
        reply.append(UInt8(sessionID & 0xFF))
        reply.append(UInt8((generator >> 24) & 0xFF))
        reply.append(UInt8((generator >> 16) & 0xFF))
        reply.append(UInt8((generator >> 8) & 0xFF))
        reply.append(UInt8(generator & 0xFF))
        let len16 = UInt16(primeBytes.count)
        reply.append(UInt8(len16 >> 8))
        reply.append(UInt8(len16 & 0xFF))
        reply.append(contentsOf: primeBytes)
        reply.append(contentsOf: mb)

        stage = 1
        throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply)
    }

    private func handleStage2(_ bytes: [UInt8]) throws -> Data {
        let keyLen = primeBytes.count
        guard bytes.count == 2 + 2 + keyLen + 16,
              bytes[0] == AFPCommand.loginCont.rawValue,
              bytes[1] == 0
        else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let id = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        guard id == sessionID else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let maBytes = Array(bytes[4..<(4 + keyLen)])
        let encClientNonce = Array(bytes[(4 + keyLen)..<(4 + keyLen + 16)])

        let p = BigUInt(bigEndianBytes: primeBytes)
        let ma = BigUInt(bigEndianBytes: maBytes)
        let shared = ma.modularPow(serverPrivateKey, modulus: p).bigEndianBytes(paddedTo: keyLen)
        derivedKey = MD5Hash.hash(shared)

        let clientNonce = try CAST128.decryptCBC(encClientNonce, key: derivedKey, iv: DHXConstants.c2sIV)
        var clientNoncePlus1 = BigUInt.incrementBigEndian128(clientNonce)
        if tamperClientNonce {
            clientNoncePlus1[15] ^= 0x01
        }

        let replyPlaintext = clientNoncePlus1 + serverNonce
        let replyCiphertext = try CAST128.encryptCBC(replyPlaintext, key: derivedKey, iv: DHXConstants.s2cIV)

        let id2: UInt16 = tamperStage2ID ? (sessionID &+ 99) : (sessionID &+ 1)
        var reply = Data()
        reply.append(UInt8(id2 >> 8))
        reply.append(UInt8(id2 & 0xFF))
        reply.append(contentsOf: replyCiphertext)

        stage = 2
        throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply)
    }

    private func handleStage3(_ bytes: [UInt8]) throws -> Data {
        guard bytes.count == 2 + 2 + 16 + 256,
              bytes[0] == AFPCommand.loginCont.rawValue,
              bytes[1] == 0
        else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let id2 = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        guard id2 == (sessionID &+ 1) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let ciphertext = Array(bytes[4..<(4 + 272)])
        let plaintext = try CAST128.decryptCBC(ciphertext, key: derivedKey, iv: DHXConstants.c2sIV)
        let returnedServerNoncePlus1 = Array(plaintext[0..<16])
        let expectedServerNoncePlus1 = BigUInt.incrementBigEndian128(serverNonce)
        guard returnedServerNoncePlus1 == expectedServerNoncePlus1 else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let passwordField = Array(plaintext[16..<272])
        guard let nulIndex = passwordField.firstIndex(of: 0) else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }
        let password = String(bytes: passwordField[0..<nulIndex], encoding: .utf8) ?? ""
        receivedPassword = password

        guard password == expectedPassword else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        authenticated = true
        stage = 3
        return Data()
    }
}

/// Spec-faithful mock DHCAST128 server matching Netatalk `uams_dhx_pam.c`.
final class MockDHCAST128Server: @unchecked Sendable {
    let expectedUsername: String
    let expectedPassword: String
    let expectedVersion: String
    let expectLoginExt: Bool
    let serverPrivateKey: BigUInt
    let sessionID: UInt16
    let serverNonce: [UInt8]

    private var stage = 0
    private var derivedKey: [UInt8] = []
    private(set) var receivedUsername: String?
    private(set) var receivedPassword: String?
    private(set) var authenticated = false

    init(
        expectedUsername: String,
        expectedPassword: String,
        expectedVersion: String = "AFP2.2",
        expectLoginExt: Bool = false,
        serverPrivateKey: [UInt8] = hexBytes("5566778899AABBCCDDEEFF0011223344"),
        sessionID: UInt16 = 0x4242,
        serverNonce: [UInt8] = hexBytes("AABBCCDDEEFF001122334455667788FF")
    ) {
        self.expectedUsername = expectedUsername
        self.expectedPassword = expectedPassword
        self.expectedVersion = expectedVersion
        self.expectLoginExt = expectLoginExt
        self.serverPrivateKey = BigUInt(bigEndianBytes: serverPrivateKey)
        self.sessionID = sessionID
        self.serverNonce = serverNonce
    }

    func handle(_ cmd: Data) throws -> Data {
        let bytes = Array(cmd)
        guard !bytes.isEmpty else { throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }

        switch stage {
        case 0:
            return try handleStage1(bytes)
        case 1:
            return try handleStage2(bytes)
        default:
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
    }

    private func handleStage1(_ bytes: [UInt8]) throws -> Data {
        var idx = 0
        if expectLoginExt {
            guard bytes.count >= 6, bytes[0] == AFPCommand.loginExt.rawValue, bytes[1] == 0, bytes[2] == 0, bytes[3] == 0 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            idx = 4
        } else {
            guard bytes[0] == AFPCommand.login.rawValue else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            idx = 1
        }

        let vLen = Int(bytes[idx]); idx += 1
        let version = String(bytes: bytes[idx..<(idx + vLen)], encoding: .utf8)!
        idx += vLen
        guard version == expectedVersion else {
            throw AFPError.afpError(code: AFPResultCode.badVersNum.rawValue)
        }

        let uamLen = Int(bytes[idx]); idx += 1
        let uam = String(bytes: bytes[idx..<(idx + uamLen)], encoding: .utf8)!
        idx += uamLen
        guard uam == "DHCAST128" else {
            throw AFPError.afpError(code: AFPResultCode.badUAM.rawValue)
        }

        if expectLoginExt {
            guard bytes[idx] == 3 else { throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }
            idx += 1
            let nameLen = Int((UInt16(bytes[idx]) << 8) | UInt16(bytes[idx + 1]))
            idx += 2
            receivedUsername = String(bytes: bytes[idx..<(idx + nameLen)], encoding: .utf8)
            idx += nameLen
            guard bytes[idx] == 3, bytes[idx + 1] == 0, bytes[idx + 2] == 0 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            idx += 3
        } else {
            let nameLen = Int(bytes[idx]); idx += 1
            receivedUsername = String(bytes: bytes[idx..<(idx + nameLen)], encoding: .utf8)
            idx += nameLen
        }

        // Pad to even offset before Ma (16 bytes)
        if idx % 2 != 0 {
            guard bytes[idx] == 0 else { throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }
            idx += 1
        }

        guard bytes.count == idx + 16 else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        guard receivedUsername == expectedUsername else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let maBytes = Array(bytes[idx..<(idx + 16)])
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)
        let mb = g.modularPow(serverPrivateKey, modulus: p).bigEndianBytes(paddedTo: 16)
        derivedKey = BigUInt(bigEndianBytes: maBytes).modularPow(serverPrivateKey, modulus: p).bigEndianBytes(paddedTo: 16)

        // Encrypt serverNonce(16) || zeroServerSig(16) with K and S2CIV
        let blockPlaintext = serverNonce + Array(repeating: UInt8(0), count: 16)
        let blockCiphertext = try CAST128.encryptCBC(blockPlaintext, key: derivedKey, iv: DHXConstants.s2cIV)

        var reply = Data()
        reply.append(UInt8(sessionID >> 8))
        reply.append(UInt8(sessionID & 0xFF))
        reply.append(contentsOf: mb)
        reply.append(contentsOf: blockCiphertext)

        stage = 1
        throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply)
    }

    private func handleStage2(_ bytes: [UInt8]) throws -> Data {
        guard bytes.count == 2 + 2 + 80,
              bytes[0] == AFPCommand.loginCont.rawValue,
              bytes[1] == 0
        else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let id = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        guard id == sessionID else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let ciphertext = Array(bytes[4..<(4 + 80)])
        let plaintext = try CAST128.decryptCBC(ciphertext, key: derivedKey, iv: DHXConstants.c2sIV)
        let returnedNoncePlus1 = Array(plaintext[0..<16])
        guard returnedNoncePlus1 == BigUInt.incrementBigEndian128(serverNonce) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let passwordField = Array(plaintext[16..<80])
        let end = passwordField.firstIndex(of: 0) ?? passwordField.count
        let password = String(bytes: passwordField[0..<end], encoding: .utf8) ?? ""
        receivedPassword = password

        guard password == expectedPassword else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        authenticated = true
        stage = 2
        return Data()
    }
}

// MARK: - End-to-End AFPClient Handshake Tests

@Suite("DHX2 & DHCAST128 End-to-End AFPClient Tests")
struct DHXClientHandshakeTests {

    @Test("Full DHX2 handshake over AFP 2.2 (Netatalk 3/4 default) with long password")
    func dhx2HandshakeAFP22() async throws {
        let server = MockDHX2Server(
            expectedUsername: "alice",
            expectedPassword: "super-long-netatalk-password-beyond-8-chars!",
            expectedVersion: "AFP2.2",
            expectLoginExt: false
        )
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2", "AFPX03", "AFP3.1", "AFP3.2", "AFP3.3", "AFP3.4"],
                uams: ["No User Authent", "Cleartxt Passwrd", "DHCAST128", "DHX2"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "alice", password: "super-long-netatalk-password-beyond-8-chars!")

        #expect(server.authenticated)
        #expect(server.receivedUsername == "alice")
        #expect(server.receivedPassword == "super-long-netatalk-password-beyond-8-chars!")
        let commands = await transport.sentCommands
        #expect(commands.count == 3)
        #expect(commands[0][0] == AFPCommand.login.rawValue)
        #expect(commands[1][0] == AFPCommand.loginCont.rawValue)
        #expect(commands[2][0] == AFPCommand.loginCont.rawValue)
    }

    @Test("Full DHX2 handshake over AFP 3.4 using FPLoginExt (AFP 3.x-only server)")
    func dhx2HandshakeAFP34LoginExt() async throws {
        let server = MockDHX2Server(
            expectedUsername: "bob",
            expectedPassword: "macOS-AFP34-Password!",
            expectedVersion: "AFP3.4",
            expectLoginExt: true
        )
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFPX03", "AFP3.1", "AFP3.2", "AFP3.3", "AFP3.4"],
                uams: ["DHX2"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "bob", password: "macOS-AFP34-Password!")

        #expect(server.authenticated)
        #expect(server.receivedUsername == "bob")
        #expect(server.receivedPassword == "macOS-AFP34-Password!")
        let commands = await transport.sentCommands
        #expect(commands.count == 3)
        #expect(commands[0][0] == AFPCommand.loginExt.rawValue)
    }

    @Test("DHX2 rejects server that returns wrong clientNonce+1")
    func dhx2RejectsTamperedClientNonce() async throws {
        let server = MockDHX2Server(
            expectedUsername: "alice",
            expectedPassword: "secret",
            expectedVersion: "AFP2.2"
        )
        server.tamperClientNonce = true

        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["DHX2"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "alice", password: "secret")
        }
        #expect(!server.authenticated)
        // Client must abort before sending Stage 3 password!
        let commands = await transport.sentCommands
        #expect(commands.count == 2)
    }

    @Test("DHX2 rejects server that returns wrong continuation ID2")
    func dhx2RejectsWrongStage2ID() async throws {
        let server = MockDHX2Server(
            expectedUsername: "alice",
            expectedPassword: "secret",
            expectedVersion: "AFP2.2"
        )
        server.tamperStage2ID = true

        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["DHX2"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "alice", password: "secret")
        }
        #expect((await transport.sentCommands).count == 2)
    }

    @Test("DHX2 rejects wrong password with kFPUserNotAuth")
    func dhx2WrongPassword() async throws {
        let server = MockDHX2Server(
            expectedUsername: "alice",
            expectedPassword: "correct-password"
        )
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["DHX2"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "alice", password: "wrong-password")
        }
        #expect(!server.authenticated)
    }

    @Test("DHX2 parseStage1Reply rejects undersized prime and invalid Mb")
    func dhx2RejectsInvalidStage1Params() {
        // Undersized prime (len = 16 < 64)
        var shortPrime = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x10])
        shortPrime.append(contentsOf: DHXConstants.dhcast128PrimeBytes)
        shortPrime.append(contentsOf: [UInt8](repeating: 0x02, count: 16))
        #expect(throws: AFPError.self) {
            _ = try DHX2Auth.parseStage1Reply(shortPrime)
        }

        // Invalid Mb == 1 (trivial small subgroup)
        var badMb = Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x80])
        badMb.append(contentsOf: rfc2409Prime1024)
        var one128 = [UInt8](repeating: 0, count: 128)
        one128[127] = 1
        badMb.append(contentsOf: one128)
        #expect(throws: AFPError.self) {
            _ = try DHX2Auth.parseStage1Reply(badMb)
        }
    }

    @Test("Full DHCAST128 handshake over AFP 2.2 (Classic Mac OS 9 TCP/IP & Netatalk)")
    func dhcast128HandshakeAFP22() async throws {
        let server = MockDHCAST128Server(
            expectedUsername: "classic",
            expectedPassword: "mac-os-9-dhcast-password-1234",
            expectedVersion: "AFP2.2",
            expectLoginExt: false
        )
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["Cleartxt Passwrd", "2-Way Randnum exchange", "DHCAST128"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "classic", password: "mac-os-9-dhcast-password-1234")

        #expect(server.authenticated)
        #expect(server.receivedUsername == "classic")
        #expect(server.receivedPassword == "mac-os-9-dhcast-password-1234")
        let commands = await transport.sentCommands
        #expect(commands.count == 2)
        #expect(commands[0][0] == AFPCommand.login.rawValue)
        #expect(commands[1][0] == AFPCommand.loginCont.rawValue)
    }

    @Test("Full DHCAST128 handshake over AFP 3.4 using FPLoginExt")
    func dhcast128HandshakeAFP34LoginExt() async throws {
        let server = MockDHCAST128Server(
            expectedUsername: "eve",
            expectedPassword: "dhcast128-afp34-password",
            expectedVersion: "AFP3.4",
            expectLoginExt: true
        )
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP3.4"],
                uams: ["DHCAST128"]
            )
        )
        await transport.setCommandHandler { cmd in try server.handle(cmd) }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "eve", password: "dhcast128-afp34-password")

        #expect(server.authenticated)
        #expect(server.receivedUsername == "eve")
        #expect(server.receivedPassword == "dhcast128-afp34-password")
        let commands = await transport.sentCommands
        #expect(commands.count == 2)
        #expect(commands[0][0] == AFPCommand.loginExt.rawValue)
    }

    @Test("Raw-byte AFPClient.login(method:user:password:) supports .dhx2 and .dhcast128")
    func rawLoginMethodDHX2AndDHCAST128() async throws {
        // DHX2 via AFPLoginMethod
        let dhx2Server = MockDHX2Server(expectedUsername: "rawuser", expectedPassword: "rawpassword-dhx2")
        let dhx2Transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(versions: ["AFP2.2"], uams: ["DHX2"])
        )
        await dhx2Transport.setCommandHandler { cmd in try dhx2Server.handle(cmd) }
        let dhx2Client = AFPClient(transport: dhx2Transport)
        try await dhx2Client.connect()
        try await dhx2Client.login(method: .dhx2, user: Array("rawuser".utf8), password: Array("rawpassword-dhx2".utf8))
        #expect(dhx2Server.authenticated)

        // DHCAST128 via AFPLoginMethod
        let dhxServer = MockDHCAST128Server(expectedUsername: "rawuser", expectedPassword: "rawpassword-dhx")
        let dhxTransport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(versions: ["AFP2.2"], uams: ["DHCAST128"])
        )
        await dhxTransport.setCommandHandler { cmd in try dhxServer.handle(cmd) }
        let dhxClient = AFPClient(transport: dhxTransport)
        try await dhxClient.connect()
        try await dhxClient.login(method: .dhcast128, user: Array("rawuser".utf8), password: Array("rawpassword-dhx".utf8))
        #expect(dhxServer.authenticated)
    }
}
