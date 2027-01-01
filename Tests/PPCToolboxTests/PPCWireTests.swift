// PPCWireTests.swift
// PPCToolboxTests
//
// Unit tests for PPC Toolbox wire structs, session control messages,
// COBS-ZPE framing, PBKDF2/HMAC-SHA1/DES crypto, and EPPC URL parsing.

import Foundation
import Testing
@testable import PPCToolbox
import Utilities

@Suite("PPC Wire Framing, COBS-ZPE & Crypto")
struct PPCWireTests {
    @Test func classicPPCStructuresEncodeExactWireSizesAndRoundTrip() throws {
        let creatorPort = PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"), nameScript: 0)
        let creatorData = creatorPort.encode()
        #expect(creatorData.count == 72)
        #expect(try PPCPortRec.decode(creatorData) == creatorPort)

        let strPort = PPCPortRec(name: "SimpleText", kind: .string("ep01"), nameScript: 0)
        #expect(strPort.encode().count == 72)
        #expect(try PPCPortRec.decode(strPort.encode()) == strPort)

        let pidPort = PPCPortRec(name: "Dock", kind: .pid(501))
        #expect(try PPCPortRec.decode(pidPort.encode()) == pidPort)

        let portInfo = PortInfoRec(authRequired: true, port: creatorPort)
        let portInfoData = portInfo.encode()
        #expect(portInfoData.count == 74)
        #expect(portInfoData[0] == 0x00)
        #expect(portInfoData[1] == 0x01)
        #expect(try PortInfoRec.decode(portInfoData) == portInfo)

        let loc = LocationNameRec(kindSelector: 1, object: "Power Mac G4", type: "PPCToolBox", zone: "Studio")
        let locData = loc.encode()
        #expect(locData.count == 104)
        #expect(try LocationNameRec.decode(locData) == loc)

        // Mac OS 9 ppcXTIAddrLocation (kind = 3) for IPv4 & DNS (nlib -20987 FUN_10009990)
        let xtiIP = LocationNameRec.xtiIPv4(192, 168, 1, 99)
        let xtiIPData = xtiIP.encode()
        #expect(xtiIPData.count == 104)
        #expect(xtiIPData[0] == 0x00 && xtiIPData[1] == 0x03)
        #expect(xtiIPData[5] == 6) // xtiAddrLen = 2 + 4
        #expect(xtiIPData[6] == 0x00 && xtiIPData[7] == 0x02) // kINETAddrType = 2
        #expect(Data(xtiIPData[8..<12]) == Data([192, 168, 1, 99]))
        #expect(try LocationNameRec.decode(xtiIPData) == xtiIP)

        let xtiDNS = LocationNameRec.xtiDNS("mac9.local")
        #expect(xtiDNS.encode().count == 104)
        #expect(try LocationNameRec.decode(xtiDNS.encode()) == xtiDNS)

        // Case-sensitive port matching per nlib -20987 FUN_10009ec4 (memcmp)
        #expect(creatorPort.matches(template: PPCPortRec(name: "Finder", kind: .string("="))))
        #expect(!creatorPort.matches(template: PPCPortRec(name: "finder", kind: .string("="))))

        let hle = HighLevelEventMsg(
            eventClass: AEConstants.classFinder,
            eventID: AEConstants.eventRestart,
            when: 12345,
            modifiers: 0,
            userRefCon: 42,
            postingOptions: 0x0000_0200,
            messageLength: 256
        )
        let hleData = hle.encode()
        #expect(hleData.count == 36)
        #expect(try HighLevelEventMsg.decode(hleData) == hle)
    }

    @Test func sessionControlMessagesAnd12ByteBlocksMatchAuthenticBinaries() throws {
        let listReq = PPCControlMessage.listPorts(startIndex: 0, requestCount: 32, matchPort: .matchAll, userName: "")
        let listData = listReq.encode()
        #expect(listData.count == 0x72)
        #expect(try PPCControlMessage.decode(listData) == listReq)

        // 'LRSP' 6-byte completion trailer (nlib -20987 FUN_10008e80 / lpch 31 FUN_0000454a)
        let listResp = PPCControlMessage.listPortsResponse(actualCount: 3)
        let listRespData = listResp.encode()
        #expect(listRespData == Data([0x4C, 0x52, 0x53, 0x50, 0x00, 0x03]))
        #expect(try PPCControlMessage.decode(listRespData) == listResp)

        let dstPort = PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        let startReq = PPCControlMessage.sessionStart(
            userData: 0x1122_3344,
            sourcePort: PPCPortRec(name: "AfterTalk", kind: .string("ep01")),
            destinationPort: dstPort,
            sourceLocation: LocationNameRec(object: "AfterTalk"),
            userName: "eric"
        )
        let startData = startReq.encode()
        // Verified against lpch 31 FUN_00003580 & nlib -20987 FUN_10007c7c:
        // total = 0x122 (290 B), destPortName at 0x50 (portKindSelector at 0x74), userName Str32 at 0x100.
        #expect(startData.count == 0x122)
        #expect(startData[0x74] == 0x00 && startData[0x75] == 0x01)
        #expect(startData[0x100] == 4)
        #expect(Data(startData[0x101..<0x105]) == Data("eric".utf8))
        #expect(try PPCControlMessage.decode(startData) == startReq)

        // 'SAPT' is strictly 8 bytes: 'SAPT' + BE32(0) (no wire sessionRefNum)
        let saptBytes = PPCControlMessage.sessionAccept.encode()
        #expect(saptBytes == Data([0x53, 0x41, 0x50, 0x54, 0x00, 0x00, 0x00, 0x00]))
        #expect(try PPCControlMessage.decode(saptBytes) == .sessionAccept)

        let challenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        for msg: PPCControlMessage in [
            .authContinue(challenge: challenge),
            .authResponse(encryptedChallenge: challenge),
            .sessionAccept,
            .sessionReject(code: PPCSessionRejectCode.authFail.rawValue),
            .sessionReject(code: PPCSessionRejectCode.guestNotAllowed.rawValue),
            .userReject(rejectInfo: 0xDEAD_BEEF),
        ] {
            #expect(try PPCControlMessage.decode(msg.encode()) == msg)
        }

        // Authentic 'SREJ' OSErr mappings (nlib -20987 FUN_10008518..8a6c & lpch 31 FUN_000037c6)
        let expectedOSErrs: [(UInt32, Int16)] = [
            (1, -906), (2, -906), (3, -911), (4, -927), (5, -926), (6, -932), (7, -912)
        ]
        for (code, osErr) in expectedOSErrs {
            #expect(PPCError.sessionRejected(code: code).classicOSErr == osErr)
        }
        #expect(PPCError.userRejected(rejectInfo: 42).classicOSErr == -912)
        #expect(PPCError.integrityCheckFailed.classicOSErr == -925)

        // Non-existent 'PEND' and 'PBLK' opcodes must be rejected as unknown control opcodes
        #expect(throws: PPCError.self) {
            _ = try PPCControlMessage.decode(Data("PEND\u{00}\u{00}\u{00}\u{01}".utf8))
        }

        // Authentic 12-byte PPCWrite / PPCRead block header (NO 'PBLK', NO flags, NO length!)
        let block = PPCMessageBlock(
            blockCreator: AEConstants.classFinder,
            blockType: AEConstants.eventSleep,
            userData: 0,
            more: false,
            data: Data([1, 2, 3, 4, 5])
        )
        let blockBytes = block.encode()
        #expect(PPCMessageBlock.headerSize == 12)
        #expect(blockBytes.count == 12 + 5)
        #expect(Data(blockBytes[0..<4]) == Data("fndr".utf8))
        #expect(Data(blockBytes[4..<8]) == Data("snoz".utf8))
        #expect(Data(blockBytes[8..<12]) == Data([0, 0, 0, 0]))
        #expect(Data(blockBytes[12..<17]) == Data([1, 2, 3, 4, 5]))
        #expect(try PPCMessageBlock.decode(blockBytes) == block)

        // Symmetric 12-byte Mac OS 9.2.2 'PPCT' handshake (nlib -20987 FUN_10006b54, 0x100101a8)
        let macOS9 = EPPCHandshake.macOS9
        let macOS9Bytes = macOS9.encode()
        #expect(macOS9Bytes == Data([0x50, 0x50, 0x43, 0x54, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        #expect(try EPPCHandshake.decode(macOS9Bytes) == macOS9)
        #expect(macOS9.negotiate(with: EPPCHandshake(minVersion: 0, maxVersion: 0)) == 0)
        #expect(macOS9.negotiate(with: EPPCHandshake(minVersion: 0, maxVersion: 1)) == 0)
        // Old broken serverSelect(version: 0) sent (1, 0) which Mac OS 9.2.2 rejects (1 <= 0 fails)!
        #expect(macOS9.negotiate(with: EPPCHandshake(minVersion: 1, maxVersion: 0)) == nil)
        #expect(macOS9.negotiate(with: EPPCHandshake(minVersion: 1, maxVersion: 1)) == nil)
        #expect(macOS9.negotiate(with: EPPCHandshake(minVersion: 0, maxVersion: EPPCHandshake.versionError)) == nil)
    }

    @Test func cobsZPEMatchesAuthenticMacOS9VectorsAndTrailingZeroSuppression() throws {
        // Exact byte-for-byte vectors verified against Mac OS 9.2.2 nlib -20987 FUN_1000bf9c / FUN_1000c10c:
        // 1. Empty payload -> 01 00
        #expect(COBSZPE.encodeFrame(Data()) == Data([0x01, 0x00]))
        #expect(try COBSZPE.decode(Data([0x01])) == Data())

        // 2. Single zero [0x00] -> e0 00 (0xE0 = 0 lits + 2 zeros - 1 suppressed at EOF = 1 zero)
        #expect(COBSZPE.encodeFrame(Data([0x00])) == Data([0xE0, 0x00]))
        #expect(try COBSZPE.decode(Data([0xE0])) == Data([0x00]))

        // 3. Two zeros [0x00, 0x00] -> d3 00 (0xD3 = 3 zeros - 1 suppressed at EOF = 2 zeros)
        #expect(COBSZPE.encodeFrame(Data([0x00, 0x00])) == Data([0xD3, 0x00]))
        #expect(try COBSZPE.decode(Data([0xD3])) == Data([0x00, 0x00]))

        // 4. 20 zero bytes (pre-auth empty frame trailer) -> df d6 00 (15 + (6 - 1) = 20 zeros)
        #expect(COBSZPE.encodeFrame(Data(repeating: 0x00, count: 20)) == Data([0xDF, 0xD6, 0x00]))
        #expect(try COBSZPE.decode(Data([0xDF, 0xD6])) == Data(repeating: 0x00, count: 20))

        // 5. 'SAPT' + BE32(0) + 20 zero trailer (28 bytes) -> e4 53 41 50 54 df d8 00
        var saptWithTrailer = PPCControlMessage.sessionAccept.encode()
        saptWithTrailer.append(Data(repeating: 0x00, count: 20))
        #expect(COBSZPE.encodeFrame(saptWithTrailer) == Data([0xE4, 0x53, 0x41, 0x50, 0x54, 0xDF, 0xD8, 0x00]))
        #expect(try COBSZPE.decode(Data([0xE4, 0x53, 0x41, 0x50, 0x54, 0xDF, 0xD8])) == saptWithTrailer)

        // 6. Exhaustive zero-run lengths 0..40, literal + zero-tail patterns, 207-byte 0xD0 boundaries
        for zeroLen in 0...40 {
            let z = Data(repeating: 0x00, count: zeroLen)
            let enc = COBSZPE.encode(z)
            #expect(!enc.contains(0x00))
            #expect(try COBSZPE.decode(enc) == z)

            var prefixLit = Data([0x41, 0x42, 0x43])
            prefixLit.append(z)
            let encP = COBSZPE.encode(prefixLit)
            #expect(!encP.contains(0x00))
            #expect(try COBSZPE.decode(encP) == prefixLit)

            var sandwich = Data([0x41])
            sandwich.append(z)
            sandwich.append(0x42)
            let encS = COBSZPE.encode(sandwich)
            #expect(!encS.contains(0x00))
            #expect(try COBSZPE.decode(encS) == sandwich)
        }

        let mixedBytes: [UInt8] = (0..<512).map { i in
            if i % 17 == 0 { return 0 }
            return UInt8((i % 254) + 1)
        }
        let testPayloads: [Data] = [
            Data([0x11, 0x22, 0x00, 0x33]),
            Data([0x11, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x00, 0x33]),
            Data([0xAA, 0xBB, 0x00]),
            Data(repeating: 0x41, count: 206),
            Data(repeating: 0x41, count: 207),
            Data(repeating: 0x41, count: 208),
            Data(repeating: 0x42, count: 500),
            Data(mixedBytes),
        ]

        for payload in testPayloads {
            let encoded = COBSZPE.encode(payload)
            #expect(!encoded.contains(0x00), "COBS-ZPE body must never contain 0x00")
            let decoded = try COBSZPE.decode(encoded)
            #expect(decoded == payload, "COBS-ZPE mismatch for length \(payload.count)")
        }

        // Invalid COBS-ZPE control bytes (0xD1, 0xD2, 0xFF) must throw.
        for badCode: UInt8 in [0xD1, 0xD2, 0xFF] {
            #expect(throws: PPCError.self) {
                _ = try COBSZPE.decode(Data([badCode]))
            }
        }
    }

    @Test("Only the answer to this request ends the wait for a reply")
    func replyRole() {
        func role(_ eventClass: AEFourCC, _ id: AEFourCC, returnID: UInt16) -> AppleEventReplyRole {
            AppleEventReplyRole(of: PPCToolbox.AppleEvent(eventClass: eventClass, eventID: id, returnID: returnID), awaiting: 7)
        }
        #expect(role(AEConstants.classRequired, AEConstants.eventAnswer, returnID: 7) == .reply)
        #expect(role(AEConstants.classRequired, AEConstants.eventAnswer, returnID: 0) == .reply)
        #expect(role(AEConstants.classRequired, AEConstants.eventAnswer, returnID: 8) == .unrelated)
        #expect(role(AEConstants.classRequired, AEConstants.eventResetTimer, returnID: 7) == .resetsTimer)
        #expect(role(AEConstants.classFinder, AEConstants.eventSleep, returnID: 7) == .unrelated)
    }

    @Test("The password is left out of an eppc address", arguments: [
        ("eppc://eric:pw@host/Finder", "eppc://eric@host/Finder"),
        (" EPPC://eric:p@w:x@host", " EPPC://eric@host"),
        ("eppc://eric@host:3031", "eppc://eric@host:3031"),
        ("Power Mac: a@b", "Power Mac: a@b"),
        ("eppc://eric:p/w@host/Finder", "eppc://eric@host/Finder"),
        ("eppc://eric:p/@w@host", "eppc://eric@host"),
    ])
    func redactedAddress(raw: String, shown: String) {
        #expect(EPPCURL.redactingPassword(in: raw) == shown)
    }

    @Test func cryptoMatchesRFCVectorsAndAuthenticMacOS9TruncatedInnerHMAC() throws {
        // RFC 3174 SHA-1("abc") = a9993e364706816aba3e25717850c26c9cd0d89d
        let sha = SHA1Hash.hash(Data("abc".utf8))
        #expect(hexString(sha) == "a9993e364706816aba3e25717850c26c9cd0d89d")

        // RFC 2202 Test Case 2: standard HMAC-SHA1("Jefe", "what do ya want for nothing?")
        let key = Data("Jefe".utf8)
        let msg = Data("what do ya want for nothing?".utf8)
        let standardHMAC = PPCCrypto.hmacSHA1(key: key, message: msg)
        #expect(hexString(standardHMAC) == "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79")

        // Authentic Mac OS 9.2.2 nlib -20987 FUN_1000c41c @ 0x1000c4a0 (`li r5, 0x10`):
        // Independently construct SHA1((k ^ 0x5c*64) || SHA1((k ^ 0x36*64) || msg)[0..<16]).
        var k64 = Array(key)
        k64.append(contentsOf: repeatElement(UInt8(0), count: 64 - k64.count))
        var ipad = Data(k64.map { $0 ^ 0x36 }); ipad.append(msg)
        let inner16 = SHA1Hash.hash(ipad).prefix(16)
        var opad = Data(k64.map { $0 ^ 0x5C }); opad.append(inner16)
        let expectedMacOS9HMAC = SHA1Hash.hash(opad)

        let actualMacOS9HMAC = PPCCrypto.macOS9HMACSHA1(key: key, message: msg)
        #expect(actualMacOS9HMAC.count == 20)
        #expect(actualMacOS9HMAC == expectedMacOS9HMAC)
        #expect(actualMacOS9HMAC != standardHMAC)

        // RFC 6070 Test Case 1: standard PBKDF2-HMAC-SHA1("password", "salt", c=1, dkLen=20)
        let pbkdf2Standard = PPCCrypto.pbkdf2HMACSHA1(
            password: Data("password".utf8),
            salt: Data("salt".utf8),
            iterations: 1,
            keyLength: 20
        )
        #expect(hexString(pbkdf2Standard) == "0c60c80f961f0e71f3a9b524af6012062fe037a6")

        // Mac OS 9.2.2 PBKDF2 (c=1) equals macOS9HMACSHA1(password, salt || BE32(1))
        let pbkdf2MacOS9 = PPCCrypto.macOS9PBKDF2HMACSHA1(
            password: Data("password".utf8),
            salt: Data("salt".utf8),
            iterations: 1,
            keyLength: 20
        )
        var salt1 = Data("salt".utf8); salt1.append(contentsOf: [0, 0, 0, 1])
        #expect(pbkdf2MacOS9 == PPCCrypto.macOS9HMACSHA1(key: Data("password".utf8), message: salt1))
        #expect(pbkdf2MacOS9 != pbkdf2Standard)

        // Classic DES & EPPC v0 auth verification
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let des1 = try PPCCrypto.classicDESResponse(challenge: challenge, password: "secret")
        let des2 = try PPCCrypto.classicDESResponse(challenge: challenge, password: "secret")
        let desWrong = try PPCCrypto.classicDESResponse(challenge: challenge, password: "wrong")
        #expect(des1.count == 8)
        #expect(des1 == des2)
        #expect(des1 != desWrong)

        // eppcV0Auth must use Mac OS 9 16-byte-inner PBKDF2 (not RFC 2898 standard PBKDF2!)
        let v0 = try PPCCrypto.eppcV0Auth(challenge: challenge, password: "secret")
        let pwBlock = PPCCrypto.classicPasswordBlock("secret")
        let stdKey = PPCCrypto.pbkdf2HMACSHA1(password: pwBlock, salt: challenge, iterations: 1000, keyLength: 20)
        let mac9Key = PPCCrypto.macOS9PBKDF2HMACSHA1(password: pwBlock, salt: challenge, iterations: 1000, keyLength: 20)
        #expect(v0.response.count == 8)
        #expect(v0.sessionKey == mac9Key)
        #expect(v0.sessionKey != stdKey)

        // eppcV0ChainedMAC must use Mac OS 9 16-byte-inner HMAC-SHA1
        let prev = Data(repeating: 0, count: 20)
        let body = Data("hello eppc".utf8)
        let chained = PPCCrypto.eppcV0ChainedMAC(sessionKey: v0.sessionKey, message: body, previousDigest: prev)
        var chainedInput = body; chainedInput.append(prev)
        #expect(chained == PPCCrypto.macOS9HMACSHA1(key: v0.sessionKey, message: chainedInput))
        #expect(chained != PPCCrypto.hmacSHA1(key: v0.sessionKey, message: chainedInput))
    }

    @Test func eppcURLParserHandlesStandardAndEdgeCases() throws {
        let full = try EPPCURL.parse("eppc://eric:p%40ss@192.168.1.50:3031/Script%20Editor")
        #expect(full == EPPCURL(host: "192.168.1.50", port: 3031, username: "eric", password: "p@ss", applicationName: "Script Editor"))

        let simple = try EPPCURL.parse("eppc://quadra.local/Finder")
        #expect(simple == EPPCURL(host: "quadra.local", port: 3031, username: nil, password: nil, applicationName: "Finder"))

        let ipv6 = try EPPCURL.parse("eppc://[::1]:4040")
        #expect(ipv6 == EPPCURL(host: "::1", port: 4040, username: nil, password: nil, applicationName: nil))

        #expect(throws: PPCError.self) {
            _ = try EPPCURL.parse("http://example.com")
        }
        #expect(throws: PPCError.self) {
            _ = try EPPCURL.parse("eppc://:3031")
        }
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
