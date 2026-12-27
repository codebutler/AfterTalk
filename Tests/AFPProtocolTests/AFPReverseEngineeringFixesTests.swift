// AFPReverseEngineeringFixesTests.swift
// AFPProtocolTests
//
// Unit tests verifying all Workstream 06 (`06-afp-appleshare`) Classic Mac OS
// reverse-engineering fixes in `AFPProtocol` and `Utilities`:
// 1. DSI 16-byte replies for server-initiated `DSIAttention` & `DSICloseSession` (`AppleShareCFM` `mDog 128`, `10003724`).
// 2. DHCAST128 strict `VerifyReply` 16-byte zero-pad check (`uamc 0 @ 0x1104`, `uamc -4096 @ 0x0f58`).
// 3. `FPChangePassword` (`0x24`) wire formats for Cleartext, Randnum (unshifted), 2-Way fallback, and DHCAST128 (`newPwd` first!).
// 4. Client dead-server guard (`(code & 0x8000) && (code & 0x0FFF) == 0`), latched disconnect cancel, `0x3001` Server Notify, and `DSIResponseParser.AttentionFlags.isShutdownCancelled`.
// 5. `FPGetSrvrInfo` positional optional offset slots (`signature`, `networkAddresses`, `directoryNames`, `utf8ServerName`).
// 6. Authentic ASIP 6.2.0 MacRoman `FastRelString` (`s1[0x2904c]`): ASCII, 13 Table D-2 pairs, `0xCA == 0x20`, non-folding System 6/7 accents.

import Testing
import Foundation
@testable import AFPProtocol
import Utilities

// MARK: - Mock DSIFrameTransport for DSISession Reply Verification

private actor ScriptedDSIFrameTransport: DSIFrameTransport {
    private var connected = false
    private(set) var sentFrames: [Data] = []
    private var inboundQueue: [Data] = []
    private var recvWaiter: CheckedContinuation<Data, any Error>?
    private var sentWaiters: [(count: Int, cont: CheckedContinuation<Void, Never>)] = []

    func connect() async throws {
        connected = true
    }

    func disconnect() async {
        connected = false
        if let waiter = recvWaiter {
            recvWaiter = nil
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }

    func send(_ data: Data) async throws {
        guard connected else { throw DSIError.notConnected }
        sentFrames.append(data)
        let currentCount = sentFrames.count
        var remaining: [(count: Int, cont: CheckedContinuation<Void, Never>)] = []
        for waiter in sentWaiters {
            if currentCount >= waiter.count {
                waiter.cont.resume()
            } else {
                remaining.append(waiter)
            }
        }
        sentWaiters = remaining
    }

    func recv() async throws -> Data {
        guard connected else { throw DSIError.connectionClosed }
        if !inboundQueue.isEmpty {
            return inboundQueue.removeFirst()
        }
        return try await withCheckedThrowingContinuation { cont in
            self.recvWaiter = cont
        }
    }

    func pushInbound(_ frame: Data) {
        if let waiter = recvWaiter {
            recvWaiter = nil
            waiter.resume(returning: frame)
        } else {
            inboundQueue.append(frame)
        }
    }

    func waitForSentCount(_ count: Int) async {
        if sentFrames.count >= count { return }
        await withCheckedContinuation { cont in
            if sentFrames.count >= count {
                cont.resume()
            } else {
                sentWaiters.append((count: count, cont: cont))
            }
        }
    }
}

private final class SyncBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []

    func append(_ value: T) {
        lock.withLock { storage.append(value) }
    }

    var values: [T] {
        lock.withLock { storage }
    }
}

// MARK: - Workstream 06 Protocol Tests

@Suite("Workstream 06 AFP/AppleShare RE Fixes (Protocol)")
struct AFPReverseEngineeringFixesTests {

    // MARK: 1. DSI Attention & CloseSession Replies

    @Test("DSIPacketBuilder constructs authentic 16-byte DSIAttention and DSICloseSession replies")
    func dsiAttentionAndCloseReplyPackets() {
        let attnReply = DSIPacketBuilder.attentionReplyPacket(requestID: 0x1234)
        #expect([UInt8](attnReply) == [
            0x01, 0x08, 0x12, 0x34,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ])

        let closeReply = DSIPacketBuilder.closeSessionReplyPacket(requestID: 0xABCD)
        #expect([UInt8](closeReply) == [
            0x01, 0x01, 0xAB, 0xCD,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ])
    }

    @Test("DSISession immediately replies to server DSIAttention (cmd=8) and DSICloseSession (cmd=1), ignoring stray replies")
    func dsiSessionRepliesToServerAttentionAndClose() async throws {
        let frameTransport = ScriptedDSIFrameTransport()
        let session = DSISession(frameTransport: frameTransport)
        let receivedCodes = SyncBox<UInt16>()

        await session.onAttention { code in
            receivedCodes.append(code)
        }
        try await session.connect()

        // 1. Stray DSIAttention REPLY (flags=0x01) must be ignored (no reply sent, no callback)
        var strayReply = DSIPacketBuilder.replyHeader(
            command: .attention,
            requestID: 0x0010,
            errorCode: 0,
            payloadLength: 2
        )
        strayReply.append(contentsOf: [0x20, 0x00])
        await frameTransport.pushInbound(strayReply)

        // 2. Authentic server-initiated DSIAttention REQUEST (flags=0x00, reqID=0x0042, code=0x2000)
        var attnReq = DSIPacketBuilder.requestHeader(
            command: .attention,
            requestID: 0x0042,
            payloadLength: 2
        )
        attnReq.append(contentsOf: [0x20, 0x00])
        await frameTransport.pushInbound(attnReq)

        await frameTransport.waitForSentCount(1)
        let afterAttn = await frameTransport.sentFrames
        #expect(afterAttn.count == 1)
        #expect(afterAttn[0] == DSIPacketBuilder.attentionReplyPacket(requestID: 0x0042))
        #expect(receivedCodes.values == [0x2000])

        // 3. Server-initiated DSICloseSession REQUEST (flags=0x00, cmd=1, reqID=0x0099)
        let closeReq = DSIPacketBuilder.requestHeader(
            command: .closeSession,
            requestID: 0x0099,
            payloadLength: 0
        )
        await frameTransport.pushInbound(closeReq)

        await frameTransport.waitForSentCount(2)
        let afterClose = await frameTransport.sentFrames
        #expect(afterClose.count == 2)
        #expect(afterClose[1] == DSIPacketBuilder.closeSessionReplyPacket(requestID: 0x0099))

        await session.disconnect()
    }

    // MARK: 2. DHCAST128 Strict VerifyReply Zero-Pad Check & Server Helpers

    @Test("DHCAST128 VerifyReply rejects non-zero trailing 16 bytes with kFPUserNotAuth (-5023)")
    func dhcast128VerifyReplyRejectsNonZeroPad() throws {
        let clientPriv: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        let serverPriv: [UInt8] = [0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99]
        let serverNonce: [UInt8] = Array(1...16)

        let clientSession = DHCAST128Auth.createSession(privateKey: clientPriv)
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)
        let rb = BigUInt(bigEndianBytes: serverPriv)
        let mb = g.modularPow(rb, modulus: p).bigEndianBytes(paddedTo: 16)
        let k = BigUInt(bigEndianBytes: clientSession.ma).modularPow(rb, modulus: p).bigEndianBytes(paddedTo: 16)

        // Non-zero byte in signature/padding region (byte 31 = 0x01)
        var badPlaintext = serverNonce + [UInt8](repeating: 0, count: 16)
        badPlaintext[31] = 0x01
        let badCiphertext = try CAST128.encryptCBC(badPlaintext, key: k, iv: DHXConstants.s2cIV)
        let badReply = DHCAST128Auth.Stage1Reply(id: 0x0001, mb: mb, encryptedBlock: badCiphertext)

        do {
            _ = try DHCAST128Auth.encryptStage2Credentials(
                reply: badReply,
                passwordBytes: Array("secret".utf8),
                session: clientSession
            )
            Issue.record("Expected kFPUserNotAuth (-5023) when decrypted[16..31] is non-zero")
        } catch let error as AFPError {
            #expect(error.resultCode == AFPResultCode.userNotAuth.rawValue)
        }

        // Also rejected for FPChangePassword Stage 2
        do {
            _ = try DHCAST128Auth.encryptChangePasswordStage2(
                reply: badReply,
                oldPasswordBytes: Array("old".utf8),
                newPasswordBytes: Array("new".utf8),
                session: clientSession
            )
            Issue.record("Expected kFPUserNotAuth (-5023) in FPChangePassword VerifyReply")
        } catch let error as AFPError {
            #expect(error.resultCode == AFPResultCode.userNotAuth.rawValue)
        }

        // Non-50-byte Stage 1 reply rejected
        #expect(throws: AFPError.self) {
            _ = try DHCAST128Auth.parseStage1Reply(Data(repeating: 0x02, count: 51))
        }
    }

    @Test("DHCAST128 server/client helpers round-trip Login and FPChangePassword with newPassword FIRST")
    func dhcast128ServerClientHelpersAndNewPwdFirstOrder() throws {
        let clientSession = DHCAST128Auth.createSession()
        let (serverSession, stage1Payload) = try DHCAST128Auth.createServerChallenge(
            clientMa: clientSession.ma,
            id: 0x0007
        )
        #expect(stage1Payload.count == 50)

        let parsedReply = try DHCAST128Auth.parseStage1Reply(stage1Payload)
        #expect(parsedReply.id == 0x0007)

        // Login Stage 2 round-trip (long 24-char password)
        let longPwd = Array("ClassicMacOS9-DHCAST128!".utf8)
        let loginCT = try DHCAST128Auth.encryptStage2Credentials(
            reply: parsedReply,
            passwordBytes: longPwd,
            session: clientSession
        )
        #expect(loginCT.count == 80)
        let decryptedLoginPwd = try DHCAST128Auth.decryptClientLoginStage2(
            ciphertext: loginCT,
            session: serverSession
        )
        #expect(decryptedLoginPwd == longPwd)

        // FPChangePassword RT 2: verify raw decrypted plaintext places newPassword[64] FIRST, oldPassword[64] SECOND!
        let oldPwd = Array("OldPassword123".utf8)
        let newPwd = Array("BrandNewLongPassword99".utf8)
        let chgCT = try DHCAST128Auth.encryptChangePasswordStage2(
            reply: parsedReply,
            oldPasswordBytes: oldPwd,
            newPasswordBytes: newPwd,
            session: clientSession
        )
        #expect(chgCT.count == 144)

        let rawDecrypted = try CAST128.decryptCBC(chgCT, key: serverSession.sessionKey, iv: DHXConstants.c2sIV)
        #expect(Array(rawDecrypted[0..<16]) == BigUInt.incrementBigEndian128(serverSession.serverNonce))
        #expect(Array(rawDecrypted[16..<(16 + newPwd.count)]) == newPwd)
        #expect(rawDecrypted[16 + newPwd.count] == 0x00)
        #expect(Array(rawDecrypted[80..<(80 + oldPwd.count)]) == oldPwd)
        #expect(rawDecrypted[80 + oldPwd.count] == 0x00)

        let serverDecoded = try DHCAST128Auth.decryptClientChangePasswordStage2(
            ciphertext: chgCT,
            session: serverSession
        )
        #expect(serverDecoded.newPassword == newPwd)
        #expect(serverDecoded.oldPassword == oldPwd)
    }

    // MARK: 3. FPChangePassword Wire Formats & 2-Way Fallback

    @Test("FPChangePassword Randnum encodes DES(unshifted new, old) || DES(unshifted old, new)")
    func fpChangePasswordRandnumWireFormat() throws {
        let cmd = try AFPCommandBuilder.changePasswordRandNum(
            username: "alice",
            oldPassword: "oldpass",
            newPassword: "newpass"
        )
        let bytes = [UInt8](cmd)
        // [0x24, 0x00] + [16, "Randnum Exchange"] (even=19 -> pad 1 = 20) + [5, "alice"] (26, even) + 16B authInfo = 42B
        #expect(bytes[0] == 0x24)
        #expect(bytes[1] == 0x00)
        let authInfo = Data(bytes.suffix(16))
        let block0 = authInfo.prefix(8)
        let block1 = authInfo.suffix(8)

        let oldKey = Data(AFPWire.paddedPassword(Array("oldpass".utf8)))
        let newKey = Data(AFPWire.paddedPassword(Array("newpass".utf8)))

        // Server decrypts block1 with stored oldKey -> recovers newPwd
        let recoveredNew = try DESEncryptor.decrypt(block1, key: oldKey)
        #expect(recoveredNew == newKey)
        // Server decrypts block0 with recoveredNew -> verifies matches stored oldPwd
        let recoveredOld = try DESEncryptor.decrypt(block0, key: recoveredNew)
        #expect(recoveredOld == oldKey)
    }

    @Test("AFPClient.changePassword automatically falls back from 2-Way Randnum to Randnum Exchange")
    func clientChangePasswordFallsBackFromTwoWayToRandnum() async throws {
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["2-Way Randnum exchange"]
            )
        )
        await transport.setCommandHandler { cmd in
            if cmd[0] == AFPCommand.login.rawValue {
                throw AFPError.afpError(
                    code: AFPResultCode.authContinue.rawValue,
                    payload: Data([0x00, 0x01, 1, 2, 3, 4, 5, 6, 7, 8])
                )
            }
            if cmd[0] == AFPCommand.loginCont.rawValue {
                let clientRand = Data(cmd.suffix(8))
                let shiftedKey = PasswordKeyPreparer.prepareKey("oldpass", shiftLeft: true)
                return try DESEncryptor.encrypt(clientRand, key: shiftedKey)
            }
            return Data()
        }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "alice", password: "oldpass")
        try await client.changePassword(username: "alice", oldPassword: "oldpass", newPassword: "newpass")

        let sent = await transport.sentCommands
        let chgCmd = try #require(sent.last)
        #expect(chgCmd[0] == 0x24)
        let uamLen = Int(chgCmd[2])
        let uamSent = String(decoding: chgCmd[3..<(3 + uamLen)], as: UTF8.self)
        #expect(uamSent == "Randnum Exchange")
    }

    // MARK: 4. Attention Dead-Server Guard, Latched Disconnect & 0x3001

    @Test("AFPAttentionCode and DSIResponseParser recognize 0x3001 Server Notification and guard isShutdownCancelled")
    func attentionCodeServerNotificationAndCancelGuard() {
        let notify = AFPAttentionCode(rawValue: 0x3001)
        #expect(notify.isServerNotification)
        #expect(!notify.hasServerMessage)
        #expect(!notify.isDisconnect)
        #expect(!notify.isShutdown)

        let dsiNotify = DSIResponseParser.parseAttentionFlags(Data([0x30, 0x01]))
        #expect(dsiNotify.isServerNotification)

        // 0x0FFF without bit 15 (0x8000) MUST NOT be treated as shutdown cancelled!
        let bareFFF = DSIResponseParser.parseAttentionFlags(Data([0x0F, 0xFF]))
        #expect(!bareFFF.isShutdownCancelled)
        let msgFFF = DSIResponseParser.parseAttentionFlags(Data([0x2F, 0xFF]))
        #expect(!msgFFF.isShutdownCancelled)
        let shutCancel = DSIResponseParser.parseAttentionFlags(Data([0x8F, 0xFF]))
        #expect(shutCancel.isShutdownCancelled)
    }

    @Test("AFPClient handles 0x3001 without FPGetSrvrMsg, skips FPGetSrvrMsg on 0m shutdown, and latches disconnect cancel")
    func clientAttentionQuirksDRVR41() async throws {
        let fetchedCounter = SyncBox<UInt16>()
        let transport = MockAFPTransport(
            statusResponse: MockAFPTransport.defaultServerInfoPayload(
                versions: ["AFP2.2"],
                uams: ["No User Authent"]
            )
        )
        await transport.setCommandHandler { cmd in
            if cmd[0] == AFPCommand.getServerMessage.rawValue {
                let msgType = UInt16(cmd[2]) << 8 | UInt16(cmd[3])
                fetchedCounter.append(msgType)
                return Data([0x00, 0x01, 0x00, 0x01, 0x02, 0x48, 0x69]) // "Hi"
            }
            return Data()
        }

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        // 1. 0x3001 Server Notification MUST NOT call FPGetSrvrMsg
        await client.handleAttention(rawCode: 0x3001)
        #expect(fetchedCounter.values.isEmpty)
        #expect(await client.serverMessages.last?.kind == .serverNotification)

        // 2. Targeted user disconnect (0x9005) followed by ASIP's 0x8FFF cancel (bit 12 clear!)
        //    must report isUserDisconnect: true via latched disconnect mode (DRVR 41 @ 0x103e).
        await client.handleAttention(rawCode: 0x9005)
        #expect(await client.activeShutdown?.isUserDisconnect == true)
        await client.handleAttention(rawCode: 0x8FFF)
        #expect(await client.activeShutdown == nil)
        #expect(await client.serverMessages.last?.kind == .shutdownCancelled(isUserDisconnect: true, message: nil))

        // 3. Immediate 0-minute shutdown with message bit (0xA000) MUST NOT call FPGetSrvrMsg (DRVR 41 3.8.8 @ 0x0cde)
        await client.handleAttention(rawCode: 0xA000)
        #expect(fetchedCounter.values.isEmpty)
        #expect(await client.serverMessages.last?.kind == .shutdownWarning(minutes: 0, isUserDisconnect: false, message: nil))

        await client.disconnect()
    }

    // MARK: 5. FPGetSrvrInfo Positional Optional Offset Slots

    @Test("AFPServerInfo parses positional optional offset slots including directoryNames and utf8ServerName")
    func serverInfoPositionalOptionalOffsets() throws {
        // Server sets supportsTCP | supportsOpenDirectory | supportsUTF8ServerName WITHOUT supportsServerSignature:
        // slot 0 (signatureOffset) = 0x0000 MUST still be skipped so slot 1/2/3 align properly!
        let flags: AFPServerInfo.ServerFlags = [.supportsTCP, .supportsOpenDirectory, .supportsUTF8ServerName]
        let serverName = "Quadra" // 1+6 = 7 bytes -> offset 10+7 = 17 (odd) -> 1 pad byte -> optional slots at 18..25 (8 bytes)
        let machineOffset: UInt16 = 26
        let machine = Data([0x03]) + Data("Mac".utf8) // 4 bytes (26..29)
        let versionsOffset: UInt16 = 30
        let versions = Data([0x01, 0x06]) + Data("AFP3.2".utf8) // 8 bytes (30..37)
        let uamsOffset: UInt16 = 38
        let uams = Data([0x01, 0x09]) + Data("DHCAST128".utf8) // 11 bytes (38..48)
        let netAddrOffset: UInt16 = 49
        let netAddr = Data([0x01, 0x06, 0x01, 10, 0, 0, 5]) // 7 bytes (49..55)
        let dirNamesOffset: UInt16 = 56
        let dirNames = Data([0x01, 0x04]) + Data("LDAP".utf8) // 6 bytes (56..61)
        let utf8NameOffset: UInt16 = 62
        let utf8Str = "Quadra — 900"
        let utf8Bytes = Data(utf8Str.utf8)
        let utf8Block = Data([UInt8(utf8Bytes.count >> 8), UInt8(utf8Bytes.count & 0xFF)]) + utf8Bytes

        var payload = Data()
        for u in [machineOffset, versionsOffset, uamsOffset, UInt16(0), flags.rawValue] {
            payload.append(contentsOf: [UInt8(u >> 8), UInt8(u & 0xFF)])
        }
        payload.append(UInt8(serverName.utf8.count))
        payload.append(contentsOf: serverName.utf8)
        payload.append(0x00) // even pad to offset 18
        // Positional slots 0..3: signature=0, netAddr, dirNames, utf8Name
        for u in [UInt16(0), netAddrOffset, dirNamesOffset, utf8NameOffset] {
            payload.append(contentsOf: [UInt8(u >> 8), UInt8(u & 0xFF)])
        }
        payload.append(machine)
        payload.append(versions)
        payload.append(uams)
        payload.append(netAddr)
        payload.append(dirNames)
        payload.append(utf8Block)

        let info = try AFPServerInfo(data: payload)
        #expect(info.serverName == "Quadra")
        #expect(info.serverSignature == nil)
        #expect(info.networkAddresses.count == 1)
        if case .ip(let ip, let port) = info.networkAddresses.first {
            #expect(ip == "10.0.0.5")
            #expect(port == nil)
        } else {
            Issue.record("Expected IPv4 address parsed from positional slot 1")
        }
        #expect(info.directoryNames == ["LDAP"])
        #expect(info.utf8ServerName == utf8Str)
    }

    // MARK: 6. Authentic ASIP 6.2.0 MacRoman FastRelString

    @Test("MacRomanFastRelString matches ASIP 6.2.0 table s1[0x2904c] exactly")
    func macRomanFastRelStringRules() {
        // 1. ASCII A-Z <-> a-z
        #expect(MacRomanFastRelString.equal("AppleShare", "appleshare"))

        // 2. All 13 Inside AppleTalk Table D-2 extended pairs MUST fold equal
        let tableD2: [(UInt8, UInt8)] = [
            (0x80, 0x8A), (0x81, 0x8C), (0x82, 0x8D), (0x83, 0x8E),
            (0x84, 0x96), (0x85, 0x9A), (0x86, 0x9F), (0x88, 0xCB),
            (0x8B, 0xCC), (0x9B, 0xCD), (0xAE, 0xBE), (0xAF, 0xBF),
            (0xCE, 0xCF),
        ]
        for (a, b) in tableD2 {
            #expect(MacRomanFastRelString.equalBytes([a], [b]), "Expected 0x\(String(a, radix: 16)) == 0x\(String(b, radix: 16))")
            let sa = MacRomanCodec.decode([a])!
            let sb = MacRomanCodec.decode([b])!
            #expect(MacRomanFastRelString.equal(sa, sb), "Expected '\(sa)' == '\(sb)'")
        }

        // 3. Classic Mac OS HFS NBSP (0xCA / \u{00A0}) MUST fold equal to ASCII space (0x20)
        #expect(MacRomanFastRelString.equalBytes([0xCA], [0x20]))
        #expect(MacRomanFastRelString.equal("My\u{00A0}Volume", "my volume"))

        // 4. All 16 System 6/7 accented pairs MUST NOT fold equal!
        let nonFolding: [(UInt8, UInt8)] = [
            (0x87, 0xE7), // á vs Á
            (0x89, 0xE5), // â vs Â
            (0x8F, 0xE9), // è vs È
            (0x90, 0xE6), // ê vs Ê
            (0x91, 0xE8), // ë vs Ë
            (0x92, 0xEA), // í vs Í
            (0x93, 0xED), // ì vs Ì
            (0x94, 0xEB), // î vs Î
            (0x95, 0xEC), // ï vs Ï
            (0x97, 0xEE), // ó vs Ó
            (0x98, 0xF1), // ò vs Ò
            (0x99, 0xEF), // ô vs Ô
            (0x9C, 0xF2), // ú vs Ú
            (0x9D, 0xF4), // ù vs Ù
            (0x9E, 0xF3), // û vs Û
            (0xD8, 0xD9), // ÿ vs Ÿ
        ]
        for (a, b) in nonFolding {
            #expect(!MacRomanFastRelString.equalBytes([a], [b]), "Expected 0x\(String(a, radix: 16)) != 0x\(String(b, radix: 16))")
            let sa = MacRomanCodec.decode([a])!
            let sb = MacRomanCodec.decode([b])!
            #expect(!MacRomanFastRelString.equal(sa, sb), "Expected '\(sa)' != '\(sb)'")
        }
    }
}
