// PPCWireTests.swift
// PPCToolboxTests
//
// Unit tests for PPC Toolbox wire structs, session control messages,
// COBS-ZPE framing, PBKDF2/HMAC-SHA1/DES crypto, and EPPC URL parsing.

import Foundation
import Testing
@testable import PPCToolbox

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

    @Test func sessionControlMessagesMatchAEServerOffsets() throws {
        let listReq = PPCControlMessage.listPorts(startIndex: 0, requestCount: 32, matchPort: .matchAll, userName: "")
        let listData = listReq.encode()
        #expect(listData.count == 0x72)
        #expect(try PPCControlMessage.decode(listData) == listReq)

        let dstPort = PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        let startReq = PPCControlMessage.sessionStart(
            userData: 0x1122_3344,
            sourcePort: PPCPortRec(name: "AfterTalk", kind: .string("ep01")),
            destinationPort: dstPort,
            sourceLocation: LocationNameRec(object: "AfterTalk"),
            userName: "eric"
        )
        let startData = startReq.encode()
        // Verified against Apple AEServer BE_IPCStartBlk:
        // total = 0x122 (290 B), destPortName at 0x50 (portKindSelector at 0x74), userName Str32 at 0x100.
        #expect(startData.count == 0x122)
        #expect(startData[0x74] == 0x00 && startData[0x75] == 0x01)
        #expect(startData[0x100] == 4)
        #expect(Data(startData[0x101..<0x105]) == Data("eric".utf8))
        #expect(try PPCControlMessage.decode(startData) == startReq)

        let challenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        for msg: PPCControlMessage in [
            .authContinue(challenge: challenge),
            .authResponse(encryptedChallenge: challenge),
            .sessionAccept(sessionRefNum: 7),
            .sessionReject(code: 2),
            .userReject(code: 4),
            .sessionEnd(sessionRefNum: 7),
        ] {
            #expect(try PPCControlMessage.decode(msg.encode()) == msg)
        }

        // PPCWrite / PPCRead typed message block
        let block = PPCMessageBlock(
            blockCreator: "aevt",
            blockType: "aevt",
            userData: 99,
            more: true,
            data: Data([1, 2, 3, 4, 5])
        )
        #expect(try PPCMessageBlock.decode(block.encode()) == block)

        // EPPC 12-byte handshake
        let offer = EPPCHandshake.clientOffer(minVersion: 0, maxVersion: 0)
        #expect(offer.encode().count == 12)
        #expect(try EPPCHandshake.decode(offer.encode()) == offer)
    }

    @Test func cobsZPERoundTripsEdgeCasesAndNeverEmitsZero() throws {
        let mixedBytes: [UInt8] = (0..<512).map { i in
            if i % 17 == 0 { return 0 }
            return UInt8((i % 254) + 1)
        }
        let testPayloads: [Data] = [
            Data(),
            Data([0x00]),
            Data([0x00, 0x00]),
            Data([0x00, 0x00, 0x00]),
            Data(repeating: 0x00, count: 20),
            Data([0x11, 0x22, 0x00, 0x33]),
            Data([0x11, 0x00, 0x00, 0x22, 0x00, 0x00, 0x00, 0x00, 0x33]),
            Data([0xAA, 0xBB, 0x00]),
            Data(repeating: 0x41, count: 207),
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

    @Test func cryptoMatchesStandardRFCVectorsAndEPPCV0() throws {
        // RFC 3174 SHA-1("abc") = a9993e364706816aba3e25717850c26c9cd0d89d
        let sha = PPCCrypto.sha1(Data("abc".utf8))
        #expect(hexString(sha) == "a9993e364706816aba3e25717850c26c9cd0d89d")

        // RFC 2202 Test Case 2: HMAC-SHA1("Jefe", "what do ya want for nothing?")
        let hmac = PPCCrypto.hmacSHA1(key: Data("Jefe".utf8), message: Data("what do ya want for nothing?".utf8))
        #expect(hexString(hmac) == "effcdf6ae5eb2fa2d27416d5f184df9c259a7c79")

        // RFC 6070 Test Case 1: PBKDF2-HMAC-SHA1("password", "salt", c=1, dkLen=20)
        let pbkdf2 = PPCCrypto.pbkdf2HMACSHA1(
            password: Data("password".utf8),
            salt: Data("salt".utf8),
            iterations: 1,
            keyLength: 20
        )
        #expect(hexString(pbkdf2) == "0c60c80f961f0e71f3a9b524af6012062fe037a6")

        // Classic DES & EPPC v0 auth determinism
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let des1 = try PPCCrypto.classicDESResponse(challenge: challenge, password: "secret")
        let des2 = try PPCCrypto.classicDESResponse(challenge: challenge, password: "secret")
        let desWrong = try PPCCrypto.classicDESResponse(challenge: challenge, password: "wrong")
        #expect(des1.count == 8)
        #expect(des1 == des2)
        #expect(des1 != desWrong)

        let v0 = try PPCCrypto.eppcV0Auth(challenge: challenge, password: "secret")
        #expect(v0.response.count == 8)
        #expect(v0.sessionKey.count == 20)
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
