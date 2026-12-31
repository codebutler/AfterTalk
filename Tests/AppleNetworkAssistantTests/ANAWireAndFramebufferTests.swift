// ANAWireAndFramebufferTests.swift
// AppleNetworkAssistantTests
//
// Byte-accurate unit tests verifying the authentic ANA 3.6–4.0 & ARD 1.0–1.2
// `NetCommander` wire protocol:
// - `Hash32` (PROC_600.bin `FUN_10006554`), MD5 (RFC 1321), SHA-1 (FIPS 180-4),
//   AES-128-ECB (FIPS 197), and 512-bit Diffie-Hellman `"DHEX"` key derivation
// - 4-byte datagram envelope, `0x0000` RPC replies, authentic `Int16` status codes
// - All 4 auth tiers (`0x012D`, `0x006E`, `0x0001`->`100`+"Mike", `0x0001`->`1`)
// - Unauthenticated `0x15`->`0x06` (42 B) & `0x14`->`0x01` (226 B) beacons
// - Admin & File Copy opcodes (`0x1E`, `0x1F`, `0x3D`, `0x16`, `0x42`, `0x0C`, `0x1388`, `0x29`/`0x0F`/`0x02`/`0x2B`)
// - Screen sharing `0x23` (542 B), all `0x03` 32×32 adaptive-palette RGB555 tile modes +
//   4,001-slot cache + `0xFFFF` trailer + Classic 1/2/4/8-bit rects & dynamic CLUT (`sub=5`)
// - 32-packet selective-repeat ARQ (`0x05` ACK `0x10` / NACK `0x12` bitmask)
// - Unified `0x20` input events (40 B cleartext & 48 B AES-128-ECB, QuickDraw `Point (v,h)`, 16 B `KeyMap`)

import Foundation
import Testing
import TestSupport
@testable import AppleNetworkAssistant
import AppleTalkCore
import Utilities

private func hexData(_ hex: String) -> Data {
    let digits = hex.compactMap { $0.hexDigitValue }
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
}

@Suite("Authentic NetCommander Crypto, Wire Codecs & Tile/ARQ Engine")
struct ANAWireAndFramebufferTests {

    // MARK: - Cryptography (Hash32, MD5, SHA-1, AES-128-ECB, 512-bit DH)

    @Test func hash32ExactBehaviorAndChallengeResponse() {
        #expect(ANACrypto.hash32([]) == 0)
        let xyzzy = ANACrypto.classicPasswordHash("xyzzy")
        #expect(xyzzy != 0 && xyzzy != 1)
        // Deterministic across repeated invocations.
        #expect(ANACrypto.classicPasswordHash("xyzzy") == xyzzy)
        #expect(ANACrypto.classicPasswordHash("different") != xyzzy)

        // Challenge-response matches manual Hash32(be32(challenge ^ pwHash)).
        let challenge: UInt32 = 0x1234_5678
        let resp = ANACrypto.classicChallengeResponse(challenge: challenge, password: "xyzzy")
        let xored = challenge ^ xyzzy
        let manual = ANACrypto.hash32([
            UInt8((xored >> 24) & 0xFF), UInt8((xored >> 16) & 0xFF),
            UInt8((xored >> 8) & 0xFF), UInt8(xored & 0xFF),
        ])
        #expect(resp == manual)
    }

    @Test func md5Sha1AndAES128ECBKnownTestVectors() throws {
        // RFC 1321 MD5 test vectors
        let md5Empty = MD5Hash.hash(Data()).map { String(format: "%02x", $0) }.joined()
        #expect(md5Empty == "d41d8cd98f00b204e9800998ecf8427e")
        let md5ABC = MD5Hash.hash(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(md5ABC == "900150983cd24fb0d6963f7d28e17f72")
        let md5Msg = MD5Hash.hash(Data("message digest".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(md5Msg == "f96b697d7cb7938d525a2f31aaf161d0")

        // FIPS 180-4 SHA-1("abc")
        let shaABC = SHA1Hash.hash(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(shaABC == "a9993e364706816aba3e25717850c26c9cd0d89d")

        // FIPS 197 Appendix B AES-128 Cipher Example
        let key = Data([
            0x2B, 0x7E, 0x15, 0x16, 0x28, 0xAE, 0xD2, 0xA6,
            0xAB, 0xF7, 0x15, 0x88, 0x09, 0xCF, 0x4F, 0x3C,
        ])
        let pt = Data([
            0x32, 0x43, 0xF6, 0xA8, 0x88, 0x5A, 0x30, 0x8D,
            0x31, 0x31, 0x98, 0xA2, 0xE0, 0x37, 0x07, 0x34,
        ])
        let expectedCT = Data([
            0x39, 0x25, 0x84, 0x1D, 0x02, 0xDC, 0x09, 0xFB,
            0xDC, 0x11, 0x85, 0x97, 0x19, 0x6A, 0x0B, 0x32,
        ])
        let aes = try #require(ANACrypto.AES128ECB(key: key))
        let ct = try #require(aes.encryptECB(pt))
        #expect(ct == expectedCT)
        let recovered = try #require(aes.decryptECB(ct))
        #expect(recovered == pt)
    }

    /// Values computed with Python's `pow` and `hashlib`. Both public keys and the shared secret
    /// cover the two ways a number shorter than 64 bytes is written: public keys are padded on the
    /// left, and the secret on the right before MD5 (`Remote Desktop` `FUN_00016f6c`).
    @Test func ard12DiffieHellmanKnownAnswers() {
        let agentPrivate = hexData("34af85f5107debb35e42a987f195aa4b3ebbbc7b60cbd6c7ba65d67d971af3b83a5f560271b1cdc9b0291b7976ee202299d4437d10cb81715e461e9f6617357bd71d29169f8cdfbe7406c70a39c8b9c7a2b43f28d177d8474859f35b862350ab373cb24d7cbc3dfc442f93b6706c202e07a1feef2b087ce8067e8d7b13146514")
        let agentPublic = hexData("00e7afdfb0744ca469a4ec4b9d19b1322179cf91544cd4125d47359566526cdb5418406d1d94062713e0c248e5e0d52df2724a70eda69e1a67a1480b1e582cef")
        let adminPrivate = hexData("67fe1f6ba1ad35716d369fc4893691c54c69eecbe8bd7c5eb575b889446e8ff336e5e6a3553b63ac9878a4b2168caab7fb9f0aa4b03f567ea6cc1298a3dc11e744d6f3fd4c885db026f2241fce5059a0afad917fc5f6d0e8ec5279e4d141376091653edc0c11836a3f5ac6c31b588679f7a3b833de1f2180bda4aa230995d23b")
        let adminPublic = hexData("946f98b9d0a73377802287aeb0c098fec984d27188d41160fc47ace03d907be95d6d3bdb501813fa8e33b39733385ee759598df38d9f6a1776b0aaf36631b665")
        // The shared secret is 63 bytes long.
        let sessionKey = hexData("da1671ffab00ac28d7b26dff359b0670")

        #expect(ANACrypto.DiffieHellman.computePublicKey(privateKey: agentPrivate) == agentPublic)
        #expect(ANACrypto.DiffieHellman.computePublicKey(privateKey: adminPrivate) == adminPublic)
        #expect(ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: agentPublic, privateKey: adminPrivate) == sessionKey)
        #expect(ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: adminPublic, privateKey: agentPrivate) == sessionKey)
        // A public key of zero gives a secret of zero, hashed as 64 zero bytes.
        #expect(ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: Data(count: 64), privateKey: agentPrivate)
            == MD5Hash.hash(Data(count: 64)))
    }

    @Test func ard12DiffieHellman512BitSharedAESKeyAgreement() throws {
        #expect(ANACrypto.DiffieHellman.primeBytes.count == 64)
        #expect(ANACrypto.DiffieHellman.defaultGenerator == 23)

        let alice = ANACrypto.DiffieHellman.generateKeyPair()
        let bob = ANACrypto.DiffieHellman.generateKeyPair()
        #expect(alice.publicKey.count == 64)
        #expect(bob.publicKey.count == 64)

        let aliceKey = ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: bob.publicKey, privateKey: alice.privateKey)
        let bobKey = ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: alice.publicKey, privateKey: bob.privateKey)
        #expect(aliceKey.count == 16)
        #expect(aliceKey == bobKey)

        // Verify 128-byte DHEX credential encryption/decryption round-trip.
        let aliceCipher = try #require(ANACrypto.AES128ECB(key: aliceKey))
        let bobCipher = try #require(ANACrypto.AES128ECB(key: bobKey))
        let encCreds = try ANAWireCodec.encryptDHEXCredentials(username: "labadmin", password: "secret!", cipher: aliceCipher)
        #expect(encCreds.count == 128)
        let decCreds = try ANAWireCodec.decryptDHEXCredentials(encCreds, cipher: bobCipher)
        #expect(decCreds.username == "labadmin")
        #expect(decCreds.password == "secret!")
    }

    // MARK: - 4-Byte Envelope, Auth Tiers & Discovery/Status Beacons

    @Test func datagramEnvelopeAndRPCReplyRoundTrip() throws {
        let replyDgram = ANAWireCodec.makeStatusReplyDatagram(echoedOpcode: ANAOpcodes.powerControl, status: .unauthenticated)
        let wire = try ANAWireCodec.encodeDatagram(replyDgram, maxPayloadSize: ANAConstants.maxDDPPayloadSize)
        // Exact 4-byte header: [0x00, 0x00, 0x00, 0x04] + [0x00, 0x3D, 0xE6, 0xF7] (-6409)
        #expect(wire == Data([0x00, 0x00, 0x00, 0x04, 0x00, 0x3D, 0xE6, 0xF7]))

        let decoded = try ANAWireCodec.decodeDatagram(wire)
        #expect(decoded.handlerID == 0x0000)
        let rpc = try ANAWireCodec.decodeRPCReply(decoded.payload)
        #expect(rpc.echoedOpcode == ANAOpcodes.powerControl)
        #expect(rpc.statusCode == .unauthenticated)
    }

    @Test func allFourAuthTiersWireExactLengths() throws {
        // Tier 1 DHEX: 0x7D01 = 24 B, reply = 88 B, 0x7D00 = 226 B
        let dhexReq = ANAWireCodec.encodeAuthChallengeRequest(.dhex)
        #expect(dhexReq.count == 24)
        #expect(dhexReq[0] == 0x01 && dhexReq[1] == 0x2D)
        #expect(Data(dhexReq[2..<6]) == Data("DHEX".utf8))
        #expect(try ANAWireCodec.decodeAuthChallengeRequest(dhexReq) == .dhex)

        let pub = Data(repeating: 0xAB, count: 64)
        let dhexRep = ANAWireCodec.encodeAuthChallengeReply(.dhex(generator: 23, serverPublicKey: pub))
        #expect(dhexRep.count == 88)
        #expect(try ANAWireCodec.decodeAuthChallengeReply(dhexRep, requested: .dhex) == .dhex(generator: 23, serverPublicKey: pub))

        let dhexLogin = ANAWireCodec.encodeAuthLoginRequest(.dhex(
            clientPublicKey: pub,
            encryptedCredentials: Data(repeating: 0x33, count: 128),
            adminName: "Admin Mac"
        ))
        #expect(dhexLogin.count == 226)
        if case .dhex(let ma, let enc, let admin) = try ANAWireCodec.decodeAuthLoginRequest(dhexLogin) {
            #expect(ma == pub && enc.count == 128 && admin == "Admin Mac")
        } else {
            Issue.record("Expected DHEX login")
        }

        // Tier 2 ARD 1.0: 0x7D01 = 34 B, reply = 12 B, 0x7D00 = 100 B
        let ard10Req = ANAWireCodec.encodeAuthChallengeRequest(.ard10(username: "eric"))
        #expect(ard10Req.count == 34)
        #expect(try ANAWireCodec.decodeAuthChallengeRequest(ard10Req) == .ard10(username: "eric"))
        let ard10Rep = ANAWireCodec.encodeAuthChallengeReply(.ard10(salt: [0x61, 0x62], challenge: Data(repeating: 0x11, count: 8)))
        #expect(ard10Rep.count == 12)
        let ard10Login = ANAWireCodec.encodeAuthLoginRequest(.ard10(
            username: "eric",
            sha1Digest: Data(repeating: 0x22, count: 20),
            adminName: "Admin",
            adminAppleTalk: 0x0064_1527,
            adminIPv4: 0xC0A8_0105
        ))
        #expect(ard10Login.count == 100)

        // Tier 3 Classic ANA 4.0: 0x7D01 = 2 B, reply = 6 B (ver 100), 0x7D00 = 68 B with "Mike"
        let classicReq = ANAWireCodec.encodeAuthChallengeRequest(.classic)
        #expect(classicReq == Data([0x00, 0x01]))
        let classicRep = ANAWireCodec.encodeAuthChallengeReply(.classic(version: 100, challenge: 0xCAFE_BABE))
        #expect(classicRep.count == 6)
        let v100Login = ANAWireCodec.encodeAuthLoginRequest(.classic(
            candidateHashes: [0x1111_2222, 0, 0, 0],
            adminName: "Teacher",
            adminAppleTalk: 0,
            adminIPv4: 0,
            hasMikeTrailer: true
        ))
        #expect(v100Login.count == 68)
        #expect(Data(v100Login[64..<68]) == Data("Mike".utf8))

        // Tier 4 Classic ANA 3.x: 0x7D00 = 64 B without "Mike"
        let v1Login = ANAWireCodec.encodeAuthLoginRequest(.classic(
            candidateHashes: [0x1111_2222, 0, 0, 0],
            adminName: "Teacher",
            adminAppleTalk: 0,
            adminIPv4: 0,
            hasMikeTrailer: false
        ))
        #expect(v1Login.count == 64)

        // Login Reply: 56 B across all tiers
        let loginReply = ANALoginReply(
            status: .ok,
            matchedAuthHash: 0x1111_2222,
            appleTalkAddress: AppleTalkAddress(network: 100, node: 21, socket: 0x27),
            ipv4Address: 0xC0A8_0A15,
            macAddress: [0x00, 0x0A, 0x95, 0xAA, 0xBB, 0xCC],
            zoneName: "Computer Lab",
            capabilityFlags: 0x401B
        )
        let loginReplyBytes = ANAWireCodec.encodeLoginReply(loginReply)
        #expect(loginReplyBytes.count == 56)
        #expect(try ANAWireCodec.decodeLoginReply(loginReplyBytes) == loginReply)
    }

    @Test func discoveryBeaconsStatusAndAdminOpcodesExactLengths() throws {
        // 0x06 Discovery Reply: 42 B
        let disc = ANADiscoveryReply(ipv4Address: 0xC0A8_0115, subnetMask: 0xFFFF_FF00, computerName: "Mac9 Lab")
        let discWire = ANAWireCodec.encodeDiscoveryReply(disc)
        #expect(discWire.count == 42)
        #expect(try ANAWireCodec.decodeDiscoveryReply(discWire) == disc)

        // 0x01 Workstation Status: 226 B (ARD 1.2) and 222 B (Classic ANA 4.0.3 structVersion 0x002C)
        let status = ANAWorkstationStatus(
            activity: .screenLocked,
            frontmostApplication: "SimpleText",
            currentUser: "student",
            computerName: "PowerMac G3",
            zoneName: "Lab",
            privileges: .allAdmin,
            idleTicks: 1200,
            clientVersion: 0x0403_8000,
            macAddress: [0x00, 0x0A, 0x95, 1, 2, 3],
            osVersionBCD: 0x0000_0922
        )
        let statusWire = ANAWireCodec.encodeWorkstationStatus(status)
        #expect(statusWire.count == 226)
        let decodedStatus = try ANAWireCodec.decodeWorkstationStatus(statusWire)
        #expect(decodedStatus == status)
        #expect(decodedStatus.formattedOSVersion == "Mac OS 9.2.2")
        #expect(decodedStatus.formattedClientVersion == "4.0.3")

        // Classic Mac OS 8.1 ANA 4.0.3 `0x01` reply is 222 bytes (omits trailing 4-byte osVersionBCD)
        let classicStatusWire = Data(statusWire.prefix(ANAConstants.classicStatusReplySize))
        #expect(classicStatusWire.count == 222)
        let decodedClassicStatus = try ANAWireCodec.decodeWorkstationStatus(classicStatusWire)
        #expect(decodedClassicStatus.computerName == "PowerMac G3")
        #expect(decodedClassicStatus.currentUser == "student")
        #expect(decodedClassicStatus.macAddress == [0x00, 0x0A, 0x95, 1, 2, 3])
        #expect(decodedClassicStatus.osVersionBCD == 0)

        // Authentic Classic Mac OS `Network Assistant Security` uppercases password before Hash32
        // (verified live in Mac OS 8.1 `Network Assistant Preferences` 'mcp ' 1000 +0x118).
        #expect(ANACrypto.classicPasswordHash("AFTPASS1") == 0xF145_BF53)
        #expect(ANACrypto.classicPasswordHash("aftpass1") != ANACrypto.classicPasswordHash("AFTPASS1"))

        // 0x1F Lock / Unlock Screen Curtain: exact 578-byte (0x242) struct verified against
        // Classic `Network Assistant Startup` v4.0.3 `INIT 26` (`@ 0x14c0..0x1518` & `Handler_0x1f @ 0x23ac`):
        // +0x000 locked flag, +0x001 alignment pad (0x00), +0x002 Str255 main text, +0x102 Str255 prefix, +0x202 Str63 PICT name.
        let lockMsg = "Screen locked by Administrator."
        let lockWire = ANAWireCodec.encodeLockScreen(ANAScreenLockRequest(locked: true, curtainMessage: lockMsg))
        #expect(lockWire.count == ANAConstants.lockScreenPacketSize)
        #expect(lockWire.count == 578)
        #expect(lockWire.count <= ANAConstants.maxDDPPayloadSize)
        #expect(lockWire[0] == 0x01)
        #expect(lockWire[1] == 0x00) // alignment pad so 'S' is at +3, NOT +2!
        #expect(lockWire[2] == UInt8(lockMsg.count))
        #expect(lockWire[3] == UInt8(ascii: "S"))
        #expect(lockWire[0x102] == 0x00)
        #expect(lockWire[0x202] == 0x00)
        #expect(try ANAWireCodec.decodeLockScreen(lockWire) == ANAScreenLockRequest(locked: true, curtainMessage: lockMsg))

        // Long curtain message (>255 B) splits across +0x102 (first 255 B) and +0x002 (remainder) + optional PICT name at +0x202
        let longMsg = String(repeating: "A", count: 255) + "TailMessage"
        let longWire = ANAWireCodec.encodeLockScreen(
            ANAScreenLockRequest(locked: true, curtainMessage: longMsg, pictureName: "Lock Screen Picture")
        )
        #expect(longWire.count == 578)
        #expect(longWire[0x102] == 255)
        #expect(longWire[0x002] == 11)
        #expect(longWire[0x202] == 19)
        let decodedLong = try ANAWireCodec.decodeLockScreen(longWire)
        #expect(decodedLong == ANAScreenLockRequest(locked: true, curtainMessage: longMsg, pictureName: "Lock Screen Picture"))

        // Unlock payload has byte 0 == 0x00 and zeroed body
        let unlockWire = ANAWireCodec.encodeLockScreen(ANAScreenLockRequest(locked: false))
        #expect(unlockWire.count == 578)
        #expect(unlockWire[0] == 0x00)
        #expect(try ANAWireCodec.decodeLockScreen(unlockWire) == ANAScreenLockRequest(locked: false))

        // 0x3D Power Control: 4 B, action at +2..+3
        for action in ANAPowerAction.allCases {
            let wire = ANAWireCodec.encodePowerControl(action)
            #expect(wire.count == 4)
            #expect(try ANAWireCodec.decodePowerControl(wire) == action)
        }

        // 0x42 Open Application / Item: 602 B
        let openReq = ANAOpenItemRequest(applicationName: "ClarisWorks", path: "Macintosh HD:ClarisWorks", transactionID: 7)
        let openWire = ANAWireCodec.encodeOpenItem(openReq)
        #expect(openWire.count == 602)
        #expect(try ANAWireCodec.decodeOpenItem(openWire) == openReq)

        // 0x1388 Wake-on-LAN: 106 B (4 B header + 6×0xFF + 16×MAC)
        let wol = try ANAWireCodec.encodeWakeOnLAN(macAddress: [0x00, 0x0A, 0x95, 0x11, 0x22, 0x33])
        #expect(wol.count == 106)
        #expect(Array(wol[4..<10]) == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        #expect(Array(wol[10..<16]) == [0x00, 0x0A, 0x95, 0x11, 0x22, 0x33])

        // File Copy opcodes: 0x29 (506 B), 0x28 (1098 B), 0x0F (22 B + data), 0x2A (20 B), 0x02 (28/34 B), 0x2B (572 B)
        let fcCtrl = ANAFileCopyControl(subcommand: 8, destinationPath: "Macintosh HD:Desktop Folder:")
        let fcCtrlWire = ANAWireCodec.encodeFileCopyControl(fcCtrl)
        #expect(fcCtrlWire.count == 506)
        #expect(try ANAWireCodec.decodeFileCopyControl(fcCtrlWire).destinationPath == "Macintosh HD:Desktop Folder:")

        #expect(ANAWireCodec.encodeFileTransferStart(sessionID: 9, clientIndex: 0).count == 1098)
        let blk = ANAFileTransferBlock(
            subcommand: 7, sessionID: 9, blockSequence: 12, windowID: 1,
            packetIndex: 3, maxPacketIndex: 15, forkType: 2, payload: Data("Hello Mac!".utf8)
        )
        let blkWire = ANAWireCodec.encodeFileTransferBlock(blk)
        #expect(blkWire.count == 32)
        #expect(try ANAWireCodec.decodeFileTransferBlock(blkWire) == blk)
        #expect(ANAWireCodec.encodeFileTransferProbe(sessionID: 9, windowID: 1, maxPacketIndex: 15).count == 20)

        let ftAck = ANAFileTransferAck(sessionID: 9, windowID: 1, status: .nack, missingBitmask: 0x0000_0005)
        let ftAckWire = ANAWireCodec.encodeFileTransferAck(ftAck)
        #expect(ftAckWire.count == 28)
        #expect(try ANAWireCodec.decodeFileTransferAck(ftAckWire) == ftAck)

        let prog = ANAFileCopyProgress(kind: 1, currentFileName: "ReadMe.txt", itemCount: 3, bytesCopied: 4096)
        let progWire = ANAWireCodec.encodeFileCopyProgress(prog)
        #expect(progWire.count == 572)
        #expect(try ANAWireCodec.decodeFileCopyProgress(progWire) == prog)
    }

    // MARK: - Unified 0x20 Input Events (40 B Cleartext & 48 B AES-128-ECB)

    @Test("0x1E message layout matches Network Assistant 4.0 on Mac OS 9.0.4")
    func sendMessageMatchesRealAdmin() throws {
        let payload = try ANAWireCodec.encodeSendMessage(
            ANAMessageRequest(senderComputerName: "PowerMac G3 (OS 9)", body: "Hello from the real admin")
        )
        #expect(payload.count == 0x140)
        #expect(payload[0] == 0)
        // The strings as captured, each with its length byte.
        #expect(payload[0x20..<0x33] == Data([0x12]) + Data("PowerMac G3 (OS 9)".utf8))
        #expect(payload[0x40..<0x5A] == Data([0x19]) + Data("Hello from the real admin".utf8))

        let twoLines = try ANAWireCodec.encodeSendMessage(ANAMessageRequest(body: "One\nTwo"))
        #expect(twoLines[0x41..<0x48] == Data("One\rTwo".utf8))
        _ = try ANAWireCodec.encodeSendMessage(ANAMessageRequest(body: String(repeating: "x", count: 255)))
        #expect(throws: ANAWireError.self) {
            try ANAWireCodec.encodeSendMessage(ANAMessageRequest(body: String(repeating: "x", count: 256)))
        }
    }

    @Test("0x17 report from client 3.6.1 on Mac OS 8.1 decodes to what Network Assistant 4.0 showed")
    func systemInformationMatchesRealReport() throws {
        // Start of the captured report. The rest is not decoded.
        let hex =
            "c00000ff0810800002000000000000000089037000107d2100111fe7000501e0" +
            "02800020b82100000000000000003c3080000000001400000000000000000000" +
            "00000000001500000000000000000000000001010000000000c1000000000000" +
            "0000000005b40000013700000020000000120000000000000000000000000000" +
            "000000000000000000000000000072f201fc72e8000feef40000000000000000" +
            "000000000000013080000130800002fefd00000d97350000"
        var payload = Data()
        var rest = Substring(hex)
        while !rest.isEmpty {
            payload.append(try #require(UInt8(rest.prefix(2), radix: 16)))
            rest = rest.dropFirst(2)
        }
        #expect(throws: ANAWireError.self) { try ANAWireCodec.decodeSystemInformation(payload) }
        payload.append(Data(count: ANAConstants.systemInfoReplySize - payload.count))

        let info = try ANAWireCodec.decodeSystemInformation(payload)
        #expect(info.systemVersion == 0x0810)
        #expect(info.memoryBytes == 32 << 20)
        #expect(info.processorName == "68040")
        #expect(info.screenWidth == 640)
        #expect(info.screenHeight == 480)
        #expect(info.colorDepth == 32)
        #expect(try ANAWireCodec.decodeSystemInformation(ANAWireCodec.encodeSystemInformation(info)) == info)
    }

    @Test("0x3A Hard Disk report round-trips and rejects a count larger than its data")
    func hardDiskReport() throws {
        let volumes = [
            ANAVolumeInformation(name: "Macintosh HD", totalKilobytes: 73_719, freeKilobytes: 32_049),
            ANAVolumeInformation(name: "Unix", totalKilobytes: 1_048_560, freeKilobytes: 1_048_560),
        ]
        var payload = ANAWireCodec.encodeHardDiskReport(volumes)
        #expect(payload.count == 166) // As sent by clients 3.6.1 and 4.0.3 for these two volumes
        #expect(try ANAWireCodec.decodeHardDiskReport(payload) == volumes)
        payload[5] = 3
        #expect(throws: ANAWireError.self) { try ANAWireCodec.decodeHardDiskReport(payload) }
    }

    @Test func inputEventCleartextAndAES128ECBEncrypted() throws {
        let ev = ANAInputEvent.key(
            kind: .keyDown,
            adbKeyCode: ANAKeyEvent.adbKeyCode(forASCII: UInt8(ascii: "s")),
            macRomanChar: UInt8(ascii: "s"),
            location: ANAQuickDrawPoint(x: 320, y: 180),
            modifiers: [.command, .shift],
            sequence: 42
        )
        // Cleartext: 40 B, QuickDraw Point (v=180 at +8..+9, h=320 at +10..+11)
        let clearWire = try ANAWireCodec.encodeInputEvent(ev, cipher: nil)
        #expect(clearWire.count == 40)
        #expect(ANAWireCodec.readBE16(clearWire, at: 8) == 180)
        #expect(ANAWireCodec.readBE16(clearWire, at: 10) == 320)
        #expect(ANAWireCodec.readBE16(clearWire, at: 16) == 0x0080) // btnState UP
        let decClear = try ANAWireCodec.decodeInputEvent(clearWire, cipher: nil)
        #expect(decClear == ev)
        #expect(decClear.keyMap.modifiers.contains(.command))
        #expect(decClear.keyMap.modifiers.contains(.shift))
        #expect(decClear.adbKeyCode == 0x01)

        // ARD 1.2 DHEX AES-128-ECB encrypted: 48 B (3 × 16 B blocks)
        let aes = try #require(ANACrypto.AES128ECB(key: Data(repeating: 0x42, count: 16)))
        let encWire = try ANAWireCodec.encodeInputEvent(ev, cipher: aes)
        #expect(encWire.count == 48)
        #expect(encWire.prefix(40) != clearWire)
        let decEnc = try ANAWireCodec.decodeInputEvent(encWire, cipher: aes)
        #expect(decEnc == ev)
    }

    // MARK: - 32×32 Adaptive-Palette RGB555 Tile Codec, 4,001-Slot Cache & Classic CLUT/Rects

    @Test func all32x32TileModesCacheHitPartialEdgeAndMissingTrailer() throws {
        let screenW = 80 // 3 tiles wide: 32, 32, 16 (tests partial right-edge clipping!)
        let screenH = 40 // 2 tiles tall: 32, 8 (tests partial bottom-edge clipping!)
        var cache = ANATileCache()

        // 1. Fast solid (1 color) on tile 0 (32x32)
        let solidPx = [UInt16](repeating: 0x7C00, count: 32 * 32)
        let fastSolidData = try ANATileCodec.encodeTile(tileIndex: 0, width: 32, height: 32, rgb555: solidPx)
        #expect(fastSolidData.count == 6) // word0(0x8000) + color + 0xFFFF
        let dec0 = try ANATileCodec.decodeTileStream(fastSolidData, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(dec0.count == 1 && dec0[0].mode == .fastSolid && dec0[0].rgb555 == solidPx)
        #expect(cache.populatedCount == 0) // Solid tiles are never cached!

        // 2. Explicit solid (`word1 == 1`)
        let expSolidData = try ANATileCodec.encodeTile(tileIndex: 0, width: 32, height: 32, rgb555: solidPx, forceExplicitSolid: true)
        #expect(expSolidData.count == 8)
        let decExp = try ANATileCodec.decodeTileStream(expSolidData, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(decExp[0].mode == .explicitSolid && decExp[0].rgb555 == solidPx)

        // 3. 1-bpp (2 colors) cached into slot 10
        let px1bpp = (0..<(32 * 32)).map { ($0 & 1) == 0 ? UInt16(0x7FFF) : UInt16(0x001F) }
        let d1 = try ANATileCodec.encodeTile(tileIndex: 1, width: 32, height: 32, rgb555: px1bpp, cacheSlot: 10)
        let dec1 = try ANATileCodec.decodeTileStream(d1, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(dec1[0].mode == .palettized1bpp(slot: 10) && dec1[0].rgb555 == px1bpp)

        // 4. Cache hit on slot 10 applied to tile 0!
        let hitData = try ANATileCodec.encodeTile(tileIndex: 0, width: 32, height: 32, rgb555: px1bpp, cacheHitSlot: 10)
        #expect(hitData.count == 8)
        let decHit = try ANATileCodec.decodeTileStream(hitData, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(decHit[0].mode == .cacheHit(slot: 10) && decHit[0].rgb555 == px1bpp)

        // 5. 2-bpp (4 colors) on partial right-edge tile 2 (16×32) cached into slot 20
        let px2bpp: [UInt16] = (0..<(16 * 32)).map { (i: Int) -> UInt16 in UInt16((i % 4) * 0x0421) }
        let d2 = try ANATileCodec.encodeTile(tileIndex: 2, width: 16, height: 32, rgb555: px2bpp, cacheSlot: 20)
        let dec2 = try ANATileCodec.decodeTileStream(d2, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(dec2[0].width == 16 && dec2[0].height == 32 && dec2[0].rgb555 == px2bpp)

        // 6. 4-bpp (12 colors) on partial bottom-edge tile 3 (32×8) cached into slot 30
        let px4bpp: [UInt16] = (0..<(32 * 8)).map { (i: Int) -> UInt16 in UInt16((i % 12) * 0x0421) }
        let d4 = try ANATileCodec.encodeTile(tileIndex: 3, width: 32, height: 8, rgb555: px4bpp, cacheSlot: 30)
        let dec4 = try ANATileCodec.decodeTileStream(d4, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(dec4[0].mode == .palettized4bpp(slot: 30, colors: 12) && dec4[0].rgb555 == px4bpp)

        // 7. 7-bit + bit-7 repeat-2x RLE (30 colors) on tile 0 cached into slot 40
        let px7bit: [UInt16] = (0..<(32 * 32)).map { (i: Int) -> UInt16 in
            let idx = (i / 2) % 30
            return UInt16(idx * 0x0210)
        }
        let d7 = try ANATileCodec.encodeTile(tileIndex: 0, width: 32, height: 32, rgb555: px7bit, cacheSlot: 40)
        let dec7 = try ANATileCodec.decodeTileStream(d7, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(dec7[0].mode == .palettized7bitRLE(slot: 40, colors: 30) && dec7[0].rgb555 == px7bit)

        // 8. Raw bit-15 2-pixel RLE RGB555 (>128 colors, `word1 == 0`) cached into slot 4000 (top slot!)
        let pxRaw: [UInt16] = (0..<(32 * 32)).map { (i: Int) -> UInt16 in
            let v = ((i / 2) * 37) & 0x7FFF
            return UInt16(v)
        }
        let dRaw = try ANATileCodec.encodeTile(tileIndex: 1, width: 32, height: 32, rgb555: pxRaw, cacheSlot: 4000)
        let decRaw = try ANATileCodec.decodeTileStream(dRaw, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        #expect(decRaw[0].mode == .rawBit15RLE(slot: 4000) && decRaw[0].rgb555 == pxRaw)

        // 9. Corrupt trailer (not 0xFFFF) MUST throw missingTileTrailer
        var corrupt = fastSolidData
        corrupt[corrupt.count - 1] = 0xFE
        #expect(throws: ANAWireError.missingTileTrailer(0xFFFE)) {
            _ = try ANATileCodec.decodeTileStream(corrupt, screenWidth: screenW, screenHeight: screenH, cache: &cache)
        }
    }

    @Test func classicCLUTAndLegacyRectCompositing() throws {
        var fb = try ANAFramebuffer(width: 32, height: 16)
        // Update CLUT (planar R[0..3], G[0..3], B[0..3] per live Mac OS 8.1 ANA 4.0.3 `0x03 sub=5`):
        // index 0 = white (255,255,255), index 1 = magenta (255,0,255), index 2 = green (0,255,0), index 3 = black (0,0,0).
        let customCLUT = Data([
            255, 255, 0, 0,   // R[0..3]
            255, 0, 255, 0,   // G[0..3]
            255, 255, 0, 0,   // B[0..3]
        ])
        let clutPkt = ANAScreenPacket.clutUpdate(
            sessionID: 1, frameSeq: 1, chunkIndex: 0, lastChunkIndex: 0,
            depth: 2, isColor: true, ctSeed: 99, rgbBytes: customCLUT
        )
        _ = try fb.apply(clutPkt)

        // Apply 2-bpp Classic rect (`0x03 sub=2`, depthShift=2 -> `pixels >> 2` = 2-bit per `PROC_500.bin`):
        // byte 0x1B = 00_01_10_11 -> indices 0,1,2,3
        let rectPkt = ANAScreenPacket.legacyRect(
            subType: 2, sessionID: 1, chunkIndex: 0, isLargeMTU: false,
            frameSeq: 2, packetIndex: 0, lastPacketIndex: 0,
            rect: ANAQuickDrawRect(x: 0, y: 0, width: 4, height: 1),
            rowBytes: 1, endOfFrame: true, depthShift: 2, cursor: .hidden,
            pixelData: Data([0x1B])
        )
        _ = try fb.apply(rectPkt)
        let p1 = try #require(fb.pixel(x: 1, y: 0))
        #expect(p1.r == 255 && p1.g == 0 && p1.b == 255)
        let p2 = try #require(fb.pixel(x: 2, y: 0))
        #expect(p2.r == 0 && p2.g == 255 && p2.b == 0)
    }

    // MARK: - 32-Packet Sliding-Window Selective-Repeat ARQ (`0x05`)

    @Test func selectiveRepeatARQOutOfOrderAndNACKBitmask() throws {
        var arq = ANAScreenARQReceiver(sessionID: 50)

        // Packet 1 arrives in order -> delivered immediately + ACK(1)
        let r1 = arq.receive(sequence: 1, tileData: Data([1]))
        #expect(r1.orderedPayloads.map(\.seq) == [1])
        #expect(r1.response?.status == .ack && r1.response?.sequence == 1)

        // Packets 2 and 3 are dropped; packet 4 arrives out of order -> NACK(seq=4, missing=[2, 3])
        // Bit d = 1 << d represents seq - d: missing 3 -> d=1 (0x02), missing 2 -> d=2 (0x04) => mask 0x06!
        let r4 = arq.receive(sequence: 4, tileData: Data([4]))
        #expect(r4.orderedPayloads.isEmpty)
        let nack = try #require(r4.response)
        #expect(nack.status == .nack)
        #expect(nack.sequence == 4)
        #expect(nack.missingBitmask == 0x0000_0006)
        #expect(nack.missingSequences == [2, 3])

        // Wire round-trip of 22-byte 0x05 NACK packet
        let nackWire = ANAWireCodec.encodeARQPacket(nack)
        #expect(nackWire.count == 22)
        #expect(try ANAWireCodec.decodeARQPacket(nackWire) == nack)

        // Packet 2 arrives -> delivered [2], still missing [3] (bit 1 -> mask 0x02)
        let r2 = arq.receive(sequence: 2, tileData: Data([2]))
        #expect(r2.orderedPayloads.map(\.seq) == [2])
        #expect(r2.response?.status == .nack && r2.response?.missingSequences == [3])

        // Packet 3 arrives -> drains [3, 4] in strict order + cumulative ACK(4)!
        let r3 = arq.receive(sequence: 3, tileData: Data([3]))
        #expect(r3.orderedPayloads.map(\.seq) == [3, 4])
        #expect(r3.response?.status == .ack && r3.response?.sequence == 4)
    }
    #if !os(WASI)
    @Test func udpClientBindPortPrefersStatic3283ForRemoteClassicWorkstations() throws {
        // Classic Mac PROC 600 FUN_10004a6c always replies to static UDP 3283 -> non-loopback
        // remote targets on port 3283 must prefer binding local port 3283.
        let remoteIP = try #require(ANANetAddress.parseIPv4("192.168.105.2"))
        #expect(ANAUDPSocket.preferredClientBindPort(remoteIPv4: remoteIP, remotePort: 3283) == 3283)
        // Loopback targets keep ephemeral port 0 so local mock tests never collide.
        let loopbackIP = try #require(ANANetAddress.parseIPv4("127.0.0.1"))
        #expect(ANAUDPSocket.preferredClientBindPort(remoteIPv4: loopbackIP, remotePort: 3283) == 0)
        // Non-standard remote ports keep ephemeral port 0 unless an explicit bindPort is given.
        #expect(ANAUDPSocket.preferredClientBindPort(remoteIPv4: remoteIP, remotePort: 13283) == 0)
        #expect(ANAUDPSocket.preferredClientBindPort(remoteIPv4: remoteIP, remotePort: 13283, explicitBindPort: 4444) == 4444)
    }

    @Test func udpLocalIPv4ForRoutingResolvesNonZeroInterfaceAddress() throws {
        // Classic Mac PROC 501 sends screen-sharing UDP packets to the observerAddress carried in
        // 0x23 sub=1, so routing to loopback must resolve 127.0.0.1 rather than 0.0.0.0.
        let loopback = try #require(ANANetAddress.parseIPv4("127.0.0.1"))
        let routed = ANAUDPSocket.localIPv4ForRouting(to: loopback, port: ANAConstants.udpPort)
        #expect(routed == loopback)
    }
    #endif

    @Test func classicPlanarCLUTMultiChunkLegacyRectAndPNG() throws {
        // Verify Classic ANA 4.0.3 2-chunk DDP planar CLUT (chunk 0 = R[0..<256]+G[0..<256],
        // chunk 1 = B[0..<256]), depthShift (0 == 8-bit indexed), multi-chunk chunkIndex scanline span,
        // and WASI-safe PNG export.
        var rPlane = [UInt8](repeating: 0, count: 256)
        var gPlane = [UInt8](repeating: 0, count: 256)
        var bPlane = [UInt8](repeating: 0, count: 256)
        rPlane[1] = 0x00; gPlane[1] = 0xFF; bPlane[1] = 0x00
        rPlane[2] = 0x10; gPlane[2] = 0x20; bPlane[2] = 0xF0

        var rgChunk = Data()
        rgChunk.append(contentsOf: rPlane)
        rgChunk.append(contentsOf: gPlane)

        let clutChunk0 = ANAScreenPacket.clutUpdate(
            sessionID: 50,
            frameSeq: 1,
            chunkIndex: 0,
            lastChunkIndex: 1,
            depth: 8,
            isColor: true,
            ctSeed: 1,
            rgbBytes: rgChunk
        )
        let clutChunk1 = ANAScreenPacket.clutUpdate(
            sessionID: 50,
            frameSeq: 1,
            chunkIndex: 1,
            lastChunkIndex: 1,
            depth: 8,
            isColor: true,
            ctSeed: 1,
            rgbBytes: Data(bPlane)
        )

        // 300x2 8-bit rect = 600 bytes split across 2 DDP chunks (512B + 88B) so chunk 1 starts mid-scanline at byte 512 (row 1 col 212)!
        var fb2 = try ANAFramebuffer(width: 300, height: 2)
        _ = try fb2.apply(clutChunk0)
        _ = try fb2.apply(clutChunk1)
        let rect = ANAQuickDrawRect(x: 0, y: 0, width: 300, height: 2)
        let chunk0 = ANAScreenPacket.legacyRect(
            subType: 2,
            sessionID: 50,
            chunkIndex: 0,
            isLargeMTU: false,
            frameSeq: 2,
            packetIndex: 0,
            lastPacketIndex: 1,
            rect: rect,
            rowBytes: 300,
            endOfFrame: false,
            depthShift: 0, // 8-bit indexed per PROC_500.bin @ 0x1fd4
            cursor: ANAQuickDrawPoint(x: 0, y: 0),
            pixelData: Data(repeating: 1, count: 512)
        )
        #expect(try fb2.apply(chunk0) > 0)

        // Chunk 1 starts at byte offset 512 (row 1 col 212) and fills remaining 88 pixels
        let chunk1 = ANAScreenPacket.legacyRect(
            subType: 2,
            sessionID: 50,
            chunkIndex: 1,
            isLargeMTU: false,
            frameSeq: 2,
            packetIndex: 1,
            lastPacketIndex: 1,
            rect: rect,
            rowBytes: 300,
            endOfFrame: true,
            depthShift: 0,
            cursor: ANAQuickDrawPoint(x: 0, y: 0),
            pixelData: Data(repeating: 2, count: 88)
        )
        #expect(try fb2.apply(chunk1) > 0)

        let pRow0 = try #require(fb2.pixel(x: 0, y: 0))
        #expect(pRow0.r == 0 && pRow0.g == 255 && pRow0.b == 0)
        let pRow1Col212 = try #require(fb2.pixel(x: 212, y: 1))
        #expect(pRow1Col212.r == 0x10 && pRow1Col212.g == 0x20 && pRow1Col212.b == 0xF0)

        let png = try #require(fb2.toPNG())
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(png.count > 64)

        // Verify start control always sets byte +23 (capture-bounds init) and keeps byte +25 = 0
        // (color mode; non-zero forces 1-bit B&W Floyd-Steinberg dithering in PROC_501 FUN_100054a8).
        let legacyStart = ANAScreenShareControl.start(
            sessionID: 50,
            controlMode: .observe,
            bounds: ANAQuickDrawRect(x: 0, y: 0, width: 640, height: 480),
            useTileProtocol: false
        )
        let encoded = ANAWireCodec.encodeScreenControl(legacyStart)
        #expect(encoded[23] == 1)
        #expect(encoded[24] == 0)
        #expect(encoded[25] == 0)

        let tileStart = ANAScreenShareControl.start(
            sessionID: 50,
            controlMode: .observe,
            bounds: ANAQuickDrawRect(x: 0, y: 0, width: 1024, height: 768),
            useTileProtocol: true
        )
        let encodedTile = ANAWireCodec.encodeScreenControl(tileStart)
        #expect(encodedTile[23] == 1)
        #expect(encodedTile[24] == 1)
        #expect(encodedTile[25] == 0)
    }

    @Test("Cross-packet split-tile reassembly (0x03 sub=0x0D +0x16/+0x18/+0x1A, PROC_501 FUN_10005df4)")
    func splitTileReassemblyAndARQ() throws {
        // Build 3 distinct 32x32 tiles on a 1024x768 screen:
        // - tile 0: solid red
        // - tile 1: 4-color pattern (512+ bytes, split across packet 1 & packet 2)
        // - tile 32: row 1 col 0 solid blue (starts right after split continuation in packet 2)
        // - tile 64: raw 15-bit RLE (>1400 bytes, uses splitTailOffset == -1 across packet 3 & packet 4)
        let red555 = ANAMacSystemPalette.packRGB555(r: 255, g: 0, b: 0)
        let green555 = ANAMacSystemPalette.packRGB555(r: 0, g: 255, b: 0)
        let blue555 = ANAMacSystemPalette.packRGB555(r: 0, g: 0, b: 255)

        let t0Data = try ANATileCodec.encodeTile(
            tileIndex: 0,
            width: 32,
            height: 32,
            rgb555: [UInt16](repeating: red555, count: 1024),
            cacheSlot: 0
        )
        var t1Pixels = [UInt16](repeating: 0, count: 1024)
        for i in 0..<1024 {
            t1Pixels[i] = (i % 2 == 0) ? green555 : blue555
        }
        let t1Data = try ANATileCodec.encodeTile(
            tileIndex: 1,
            width: 32,
            height: 32,
            rgb555: t1Pixels,
            cacheSlot: 1
        )
        let t32Data = try ANATileCodec.encodeTile(
            tileIndex: 32,
            width: 32,
            height: 32,
            rgb555: [UInt16](repeating: blue555, count: 1024),
            cacheSlot: 2
        )
        // Oversized tile (>1400 B) using unique colors per pixel to force word1=0 raw RGB555 RLE
        var t64Pixels = [UInt16](repeating: 0, count: 1024)
        for i in 0..<1024 {
            t64Pixels[i] = UInt16((i * 31) & 0x7FFF)
        }
        let t64Data = try ANATileCodec.encodeTile(
            tileIndex: 64,
            width: 32,
            height: 32,
            rgb555: t64Pixels,
            cacheSlot: 3
        )
        #expect(t64Data.count > 1400)

        // Packet 1: complete t0 + first 40 bytes of t1
        let splitAt = 40
        var p1Payload = Data()
        p1Payload.append(t0Data)
        p1Payload.append(t1Data.prefix(splitAt))
        let pkt1 = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: 50,
            packetSeq: 1,
            cursor: ANAQuickDrawPoint(v: 10, h: 20),
            tileData: p1Payload,
            splitContinueBytes: 0,
            splitTailOffset: Int16(t0Data.count)
        )

        // Packet 2: remaining bytes of t1 + complete t32
        let t1Rem = Data(t1Data.dropFirst(splitAt))
        var p2Payload = Data()
        p2Payload.append(t1Rem)
        p2Payload.append(t32Data)
        let pkt2 = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: 50,
            packetSeq: 2,
            cursor: .hidden,
            tileData: p2Payload,
            splitContinueBytes: UInt16(t1Rem.count),
            splitTailOffset: 0
        )

        // Packet 3: first 1400 bytes of oversized t64 (splitTailOffset == -1 / 0xFFFF sentinel)
        let pkt3 = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: 50,
            packetSeq: 3,
            cursor: .hidden,
            tileData: Data(t64Data.prefix(1400)),
            splitContinueBytes: 0,
            splitTailOffset: -1
        )

        // Packet 4: tail of oversized t64
        let t64Rem = Data(t64Data.dropFirst(1400))
        let pkt4 = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: 50,
            packetSeq: 4,
            cursor: .hidden,
            tileData: t64Rem,
            splitContinueBytes: UInt16(t64Rem.count),
            splitTailOffset: 0
        )

        // Packet 5: PROC_501 FUN_10005df4 stale contLen quirk — non-zero splitContinueBytes with no prior split
        let t33Data = try ANATileCodec.encodeTile(
            tileIndex: 33,
            width: 32,
            height: 32,
            rgb555: [UInt16](repeating: red555, count: 1024),
            cacheSlot: 4
        )
        let pkt5 = ANAScreenPacket.tileStream(
            subType: 0x000D,
            sessionID: 50,
            packetSeq: 5,
            cursor: .hidden,
            tileData: t33Data,
            splitContinueBytes: 12,
            splitTailOffset: 0
        )

        // Wire round-trip every packet and deliver out-of-order through ANAScreenARQReceiver (2, 1, 4, 3, 5)
        let wirePackets = [pkt2, pkt1, pkt4, pkt3, pkt5].map { ANAWireCodec.encodeScreenPacket($0) }
        var arq = ANAScreenARQReceiver(sessionID: 50)
        var fb = try ANAFramebuffer(width: 1024, height: 768)
        var totalDecoded = 0

        for raw in wirePackets {
            let decoded = try ANAWireCodec.decodeScreenPacket(raw)
            guard case .tileStream(let sub, let sid, let seq, let cur, let data, let cont, let tail) = decoded else {
                Issue.record("Expected tileStream packet")
                return
            }
            let (ordered, _) = arq.receiveTilePacket(
                sequence: seq,
                tileData: data,
                splitContinueBytes: cont,
                splitTailOffset: tail,
                cursor: cur
            )
            for item in ordered {
                totalDecoded += try fb.apply(
                    .tileStream(
                        subType: sub,
                        sessionID: sid,
                        packetSeq: item.sequence,
                        cursor: item.cursor,
                        tileData: item.data,
                        splitContinueBytes: item.splitContinueBytes,
                        splitTailOffset: item.splitTailOffset
                    )
                )
            }
        }

        #expect(arq.lastInOrderSeq == 5)
        #expect(totalDecoded == 5)
        // Tile 0 (0,0) = red
        let p0 = try #require(fb.pixel(x: 0, y: 0))
        #expect(p0.r >= 248 && p0.g == 0 && p0.b == 0)
        // Tile 1 (32,0) = green, (33,0) = blue
        let p1a = try #require(fb.pixel(x: 32, y: 0))
        let p1b = try #require(fb.pixel(x: 33, y: 0))
        #expect(p1a.g >= 248 && p1a.r == 0)
        #expect(p1b.b >= 248 && p1b.r == 0)
        // Tile 32 (0,32) = blue
        let p32 = try #require(fb.pixel(x: 0, y: 32))
        #expect(p32.b >= 248 && p32.r == 0)
        // Tile 64 (0,64) = pixel[1] = 31 (blue=31 -> 255)
        let p64 = try #require(fb.pixel(x: 1, y: 64))
        #expect(p64.b >= 248 && p64.r == 0 && p64.g == 0)
        // Tile 33 (32,32) = red (decoded despite stale splitContinueBytes)
        let p33 = try #require(fb.pixel(x: 32, y: 32))
        #expect(p33.r >= 248 && p33.g == 0 && p33.b == 0)
    }
}
