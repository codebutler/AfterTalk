// AFPServerMessageTests.swift
// AFPProtocolTests
//
// Unit tests for FPGetSrvrMsg (0x26) wire encoding/decoding (MacRoman + UTF-8),
// AFP 16-bit attention code parsing, AFPShutdownState, and AFPClient auto-fetch
// & live attention dispatch.

import Testing
import Foundation
@testable import AFPProtocol
import Utilities

@Suite("AFP Server Messages & Attention Tests")
struct AFPServerMessageTests {

    // MARK: - FPGetSrvrMsg Request Encoding

    @Test("FPGetSrvrMsg request encodes login message (type 0, MacRoman bitmap 0x0001)")
    func encodeLoginMessageRequestMacRoman() {
        let cmd = AFPCommandBuilder.getServerMessage(type: .login, bitmap: [.message])
        #expect([UInt8](cmd) == [0x26, 0x00, 0x00, 0x00, 0x00, 0x01])
    }

    @Test("FPGetSrvrMsg request encodes server message (type 1, MacRoman bitmap 0x0001)")
    func encodeServerMessageRequestMacRoman() {
        let cmd = AFPCommandBuilder.getServerMessage(type: .server, bitmap: [.message])
        #expect([UInt8](cmd) == [0x26, 0x00, 0x00, 0x01, 0x00, 0x01])
    }

    @Test("FPGetSrvrMsg request encodes AFP 3.0+ UTF-8 bitmap (0x0003)")
    func encodeServerMessageRequestUTF8() {
        let loginCmd = AFPCommandBuilder.getServerMessage(type: .login, bitmap: [.message, .utf8Message])
        #expect([UInt8](loginCmd) == [0x26, 0x00, 0x00, 0x00, 0x00, 0x03])

        let srvrCmd = AFPCommandBuilder.getServerMessage(type: .server, bitmap: [.message, .utf8Message])
        #expect([UInt8](srvrCmd) == [0x26, 0x00, 0x00, 0x01, 0x00, 0x03])
    }

    @Test("AFPWire.getServerMessage defaults and custom parameters match spec")
    func wireGetServerMessage() {
        #expect(AFPWire.getServerMessage() == [0x26, 0x00, 0x00, 0x01, 0x00, 0x01])
        #expect(AFPWire.getServerMessage(type: 0, bitmap: 1) == [0x26, 0x00, 0x00, 0x00, 0x00, 0x01])
        #expect(AFPWire.getServerMessage(type: 1, bitmap: 3) == [0x26, 0x00, 0x00, 0x01, 0x00, 0x03])
    }

    // MARK: - FPGetSrvrMsg Reply Decoding

    @Test("Parse AFP 2.1 MacRoman login greeting with high-bit chars and Classic Mac CR newlines")
    func parseMacRomanLoginMessage() throws {
        // "Welcome to Café\rLine 2™"
        let text = "Welcome to Caf\u{00E9}\rLine 2\u{2122}"
        let encoded = MacRomanCodec.encodeWithReplacement(text)
        var reply = Data([0x00, 0x00, 0x00, 0x01, UInt8(encoded.count)])
        reply.append(encoded)

        let parsed = try AFPCommandBuilder.parseServerMessage(data: reply)
        #expect(parsed.type == .login)
        #expect(parsed.bitmap == [.message])
        #expect(parsed.message == "Welcome to Caf\u{00E9}\nLine 2\u{2122}")
        #expect(parsed.rawBytes == encoded)
    }

    @Test("Parse AFP 3.0+ UTF-8 server message with 2-byte length prefix (>255 bytes & Unicode)")
    func parseUTF8ServerMessage() throws {
        let longBody = "Maintenance window \u{2014} server rebooting soon. " + String(repeating: "Please save files. ", count: 16)
        let utf8 = Data(longBody.utf8)
        #expect(utf8.count > 255)

        var reply = Data([
            0x00, 0x01, // type = server (1)
            0x00, 0x03, // bitmap = message | utf8Message
            UInt8((utf8.count >> 8) & 0xFF),
            UInt8(utf8.count & 0xFF),
        ])
        reply.append(utf8)

        let parsed = try AFPCommandBuilder.parseServerMessage(data: reply)
        #expect(parsed.type == .server)
        #expect(parsed.bitmap == [.message, .utf8Message])
        #expect(parsed.message == longBody)
        #expect(parsed.rawBytes == utf8)

        // AFPWire helper also handles 2-byte UTF-8 length prefix
        let rawWire = try AFPWire.parseServerMessage([UInt8](reply))
        #expect(Data(rawWire) == utf8)
    }

    @Test("Parse empty server messages (MacRoman zero-length, UTF-8 zero-length, bitmap 0)")
    func parseEmptyServerMessages() throws {
        // MacRoman empty (length byte = 0)
        let macEmpty = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x00, 0x00, 0x01, 0x00]))
        #expect(macEmpty.type == .login)
        #expect(macEmpty.message.isEmpty)

        // UTF-8 empty (2-byte length = 0)
        let utf8Empty = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x01, 0x00, 0x03, 0x00, 0x00]))
        #expect(utf8Empty.type == .server)
        #expect(utf8Empty.message.isEmpty)

        // Bitmap bit 0 clear (no message requested/returned)
        let noMsg = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x01, 0x00, 0x00]))
        #expect(noMsg.message.isEmpty)
    }

    @Test("Malformed or truncated FPGetSrvrMsg replies throw protocolError")
    func parseMalformedServerMessages() {
        #expect(throws: AFPError.self) {
            _ = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x01]))
        }
        #expect(throws: AFPError.self) {
            // Invalid MessageType = 2
            _ = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x02, 0x00, 0x01, 0x00]))
        }
        #expect(throws: AFPError.self) {
            // MacRoman length says 10, only 3 bytes present
            _ = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x01, 0x00, 0x01, 10, 0x41, 0x42, 0x43]))
        }
        #expect(throws: AFPError.self) {
            // UTF-8 length missing 2nd byte
            _ = try AFPCommandBuilder.parseServerMessage(data: Data([0x00, 0x01, 0x00, 0x03, 0x00]))
        }
    }

    // MARK: - AFP Attention Code Parsing

    @Test("Parse all AFP 2.1/3.x attention bit combinations and minute fields")
    func parseAttentionCodes() {
        // 0x2000: Server message only
        let msgOnly = AFPAttentionCode(rawValue: 0x2000)
        #expect(msgOnly.hasServerMessage)
        #expect(!msgOnly.isShutdown)
        #expect(!msgOnly.isServerCrash)
        #expect(!msgOnly.isDisconnect)
        #expect(msgOnly.shutdownMinutes == nil)

        // 0x8005: Server shutting down in 5 min (no message)
        let shut5 = AFPAttentionCode(rawValue: 0x8005)
        #expect(shut5.isShutdown)
        #expect(!shut5.hasServerMessage)
        #expect(!shut5.isDisconnect)
        #expect(!shut5.isShutdownCancelled)
        #expect(shut5.shutdownMinutes == 5)

        // 0xA00A: Server shutting down in 10 min WITH message
        let shut10Msg = AFPAttentionCode(rawValue: 0xA00A)
        #expect(shut10Msg.isShutdown)
        #expect(shut10Msg.hasServerMessage)
        #expect(!shut10Msg.isDisconnect)
        #expect(shut10Msg.shutdownMinutes == 10)

        // 0x9003: User disconnect in 3 min (no message)
        let kick3 = AFPAttentionCode(rawValue: 0x9003)
        #expect(kick3.isShutdown)
        #expect(kick3.isDisconnect)
        #expect(!kick3.hasServerMessage)
        #expect(kick3.shutdownMinutes == 3)

        // 0xB000: Immediate user disconnect WITH message
        let kickNowMsg = AFPAttentionCode(rawValue: 0xB000)
        #expect(kickNowMsg.isShutdown)
        #expect(kickNowMsg.isDisconnect)
        #expect(kickNowMsg.hasServerMessage)
        #expect(kickNowMsg.shutdownMinutes == 0)

        // 0x8FFF / 0xAFFF / 0xBFFF: Shutdown / disconnect cancelled
        for raw: UInt16 in [0x8FFF, 0x9FFF, 0xAFFF, 0xBFFF] {
            let cancel = AFPAttentionCode(rawValue: raw)
            #expect(cancel.isShutdown)
            #expect(cancel.isShutdownCancelled)
            #expect(cancel.shutdownMinutes == nil)
        }

        // 0x4000: Server crash
        let crash = AFPAttentionCode(rawValue: 0x4000)
        #expect(crash.isServerCrash)
        #expect(!crash.isShutdown)
        #expect(crash.isShutdownOrCrash)
        #expect(crash.shutdownMinutes == nil)

        // 0x8FFE: Max minutes (4094)
        let maxMins = AFPAttentionCode(rawValue: 0x8FFE)
        #expect(maxMins.shutdownMinutes == 4094)
        #expect(!maxMins.isShutdownCancelled)
    }

    @Test("AFPShutdownState computes live countdown and human-readable headlines")
    func shutdownStateHeadlines() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let state = AFPShutdownState(
            minutesRemaining: 5,
            isUserDisconnect: false,
            isServerCrash: false,
            message: "Applying updates",
            receivedAt: t0
        )
        #expect(state.currentMinutesRemaining(at: t0) == 5)
        #expect(state.headline(at: t0) == "Server shutting down in 5 minutes.")
        #expect(state.currentMinutesRemaining(at: t0.addingTimeInterval(240)) == 1)
        #expect(state.headline(at: t0.addingTimeInterval(240)) == "Server shutting down in 1 minute.")
        #expect(state.currentMinutesRemaining(at: t0.addingTimeInterval(310)) == 0)
        #expect(state.headline(at: t0.addingTimeInterval(310)) == "Server is shutting down immediately.")

        let crash = AFPShutdownState(minutesRemaining: 0, isUserDisconnect: false, isServerCrash: true, message: nil, receivedAt: t0)
        #expect(crash.headline(at: t0) == "Server disconnected unexpectedly (crash).")
    }

    // MARK: - AFPClient Auto-Fetch & Live Attention Dispatch

    @Test("AFPClient fetches login greeting after login and dispatches live attention events")
    func clientLoginGreetingAndAttentionDispatch() async throws {
        let transport = MockMessageTransport(
            afpVersions: ["AFPVersion 2.1"],
            serverFlags: [.supportsServerMessages],
            loginMessage: "Welcome to Quadra 800!",
            serverMessage: "Backup starts at midnight."
        )
        let client = AFPClient(transport: transport)
        let stream = await client.serverEvents()

        try await client.connect()
        try await client.loginGuest()

        // Login greeting was automatically fetched and recorded
        let afterLogin = await client.serverMessages
        #expect(afterLogin.count == 1)
        #expect(afterLogin.first?.kind == .loginMessage("Welcome to Quadra 800!"))

        // Fire live server message attention (0x2000)
        await transport.emitAttention(0x2000)

        // Wait for live notice via stream
        var collected: [AFPServerNotice] = []
        var iterator = stream.makeAsyncIterator()
        if let first = await iterator.next() { collected.append(first) }
        if let second = await iterator.next() { collected.append(second) }
        #expect(collected.count == 2)
        #expect(collected[0].kind == .loginMessage("Welcome to Quadra 800!"))
        #expect(collected[1].kind == .serverMessage("Backup starts at midnight."))

        // Fire shutdown warning with message (0xA005 = 5 min + message)
        await transport.setServerMessage("Powering down for RAM upgrade.")
        await transport.emitAttention(0xA005)
        if let third = await iterator.next() { collected.append(third) }
        #expect(collected[2].kind == .shutdownWarning(
            minutes: 5,
            isUserDisconnect: false,
            message: "Powering down for RAM upgrade."
        ))
        let shutdown = await client.activeShutdown
        #expect(shutdown?.minutesRemaining == 5)
        #expect(shutdown?.message == "Powering down for RAM upgrade.")

        // Cancel shutdown (0x8FFF)
        await transport.emitAttention(0x8FFF)
        if let fourth = await iterator.next() { collected.append(fourth) }
        #expect(collected[3].kind == .shutdownCancelled(isUserDisconnect: false, message: nil))
        #expect(await client.activeShutdown == nil)

        // Crash (0x4000)
        await transport.emitAttention(0x4000)
        if let fifth = await iterator.next() { collected.append(fifth) }
        #expect(fifthIsCrash(collected[4]))
        #expect(await client.activeShutdown?.isServerCrash == true)

        await client.disconnect()
    }

    private func fifthIsCrash(_ notice: AFPServerNotice) -> Bool {
        notice.kind == .serverCrash
    }

    @Test("AFPClient AFP 3.x requests UTF-8 and falls back to MacRoman on kFPBitmapErr (-5004)")
    func clientUTF8FallbackToMacRoman() async throws {
        let transport = MockMessageTransport(
            afpVersions: ["AFP3.4"],
            serverFlags: [.supportsServerMessages],
            loginMessage: "Hello UTF-8 fallback",
            rejectUTF8Bitmap: true
        )
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        let messages = await client.serverMessages
        #expect(messages.count == 1)
        #expect(messages.first?.kind == .loginMessage("Hello UTF-8 fallback"))

        let requestedBitmaps = await transport.receivedMsgBitmaps
        // First attempted UTF-8 (0x0003), then fell back to MacRoman (0x0001)
        #expect(requestedBitmaps == [0x0003, 0x0001])

        await client.disconnect()
    }

    @Test("AFPClient skips login greeting when server lacks SupportsServerMessages flag")
    func clientSkipsLoginGreetingWhenUnsupported() async throws {
        let transport = MockMessageTransport(
            afpVersions: ["AFPVersion 2.1"],
            serverFlags: [],
            loginMessage: "Should not be queried"
        )
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        #expect(await client.serverMessages.isEmpty)
        #expect(await transport.receivedMsgBitmaps.isEmpty)

        await client.disconnect()
    }

    @Test("AFPClient processes attentions in strict FIFO order so stale FPGetSrvrMsg fetches never overwrite newer shutdown state")
    func clientSerializesAttentionsInFIFOOrder() async throws {
        let transport = MockMessageTransport(
            afpVersions: ["AFPVersion 2.1"],
            serverFlags: [.supportsServerMessages],
            loginMessage: "",
            serverMessage: "Initial shutdown reason"
        )
        let client = AFPClient(transport: transport)
        let stream = await client.serverEvents()
        var iterator = stream.makeAsyncIterator()

        try await client.connect()
        try await client.loginGuest()

        // Hold the FPGetSrvrMsg response for 0xA005 so 0x8FFF arrives while 0xA005 is mid-fetch
        await transport.holdNextServerMessageFetch()
        await transport.emitAttention(0xA005) // Shutdown in 5 min + message (blocked on FPGetSrvrMsg)
        await transport.waitUntilFetchHeld()
        await transport.emitAttention(0x8FFF) // Cancel shutdown (arrives while 0xA005 is in flight)

        // Release the delayed fetch for 0xA005; FIFO worker must finish 0xA005, then apply 0x8FFF
        await transport.releaseHeldServerMessageFetch()

        let first = await iterator.next()
        let second = await iterator.next()
        #expect(first?.kind == AFPServerEventKind.shutdownWarning(
            minutes: 5,
            isUserDisconnect: false,
            message: "Initial shutdown reason"
        ))
        #expect(second?.kind == AFPServerEventKind.shutdownCancelled(
            isUserDisconnect: false,
            message: nil
        ))
        #expect(await client.activeShutdown == nil)

        // Reverse check: cancel followed immediately by a delayed 0xA002 shutdown warning
        await transport.setServerMessage("Second shutdown reason")
        await transport.holdNextServerMessageFetch()
        await transport.emitAttention(0x8FFF)
        await transport.emitAttention(0xA002)
        await transport.waitUntilFetchHeld()
        await transport.releaseHeldServerMessageFetch()

        let third = await iterator.next()
        let fourth = await iterator.next()
        #expect(third?.kind == AFPServerEventKind.shutdownCancelled(isUserDisconnect: false, message: nil))
        #expect(fourth?.kind == AFPServerEventKind.shutdownWarning(
            minutes: 2,
            isUserDisconnect: false,
            message: "Second shutdown reason"
        ))
        #expect(await client.activeShutdown?.minutesRemaining == 2)
        #expect(await client.activeShutdown?.message == "Second shutdown reason")

        await client.disconnect()
    }
}

// MARK: - Mock Transport

private actor MockMessageTransport: AFPTransport {
    let afpVersions: [String]
    let serverFlags: AFPServerInfo.ServerFlags
    var loginMessage: String
    var serverMessage: String
    let rejectUTF8Bitmap: Bool

    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []
    private(set) var receivedMsgBitmaps: [UInt16] = []

    // Optional gate to simulate a slow FPGetSrvrMsg reply during FIFO ordering tests
    private var shouldHoldNextServerFetch = false
    private var heldFetchContinuation: CheckedContinuation<Void, Never>?
    private var fetchHeldWaiter: CheckedContinuation<Void, Never>?
    private var isFetchCurrentlyHeld = false

    init(
        afpVersions: [String],
        serverFlags: AFPServerInfo.ServerFlags,
        loginMessage: String = "",
        serverMessage: String = "",
        rejectUTF8Bitmap: Bool = false
    ) {
        self.afpVersions = afpVersions
        self.serverFlags = serverFlags
        self.loginMessage = loginMessage
        self.serverMessage = serverMessage
        self.rejectUTF8Bitmap = rejectUTF8Bitmap
    }

    func setServerMessage(_ message: String) {
        serverMessage = message
    }

    func holdNextServerMessageFetch() {
        shouldHoldNextServerFetch = true
        isFetchCurrentlyHeld = false
    }

    func waitUntilFetchHeld() async {
        if isFetchCurrentlyHeld { return }
        await withCheckedContinuation { cont in
            fetchHeldWaiter = cont
        }
    }

    func releaseHeldServerMessageFetch() {
        isFetchCurrentlyHeld = false
        let cont = heldFetchContinuation
        heldFetchContinuation = nil
        cont?.resume()
    }

    func emitAttention(_ code: UInt16) {
        for handler in attentionHandlers {
            handler(code)
        }
    }

    func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
    }

    func connect() async throws {}
    func disconnect() async {}
    func openSession() async throws {}

    func getServerStatus() async throws -> Data {
        buildStatusBlock(
            serverName: "MockServer",
            machineType: "Macintosh",
            versions: afpVersions,
            uams: ["No User Authent"],
            flags: serverFlags.rawValue
        )
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let code = commandData.first else { return Data() }
        switch code {
        case 18: // FPLogin
            return Data()
        case 38: // FPGetSrvrMsg (0x26)
            guard commandData.count >= 6 else {
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
            let type = UInt16(commandData[2]) << 8 | UInt16(commandData[3])
            let bitmap = UInt16(commandData[4]) << 8 | UInt16(commandData[5])
            receivedMsgBitmaps.append(bitmap)

            if type == 1 && shouldHoldNextServerFetch {
                shouldHoldNextServerFetch = false
                isFetchCurrentlyHeld = true
                let waiter = fetchHeldWaiter
                fetchHeldWaiter = nil
                waiter?.resume()
                await withCheckedContinuation { cont in
                    heldFetchContinuation = cont
                }
            }

            if rejectUTF8Bitmap && (bitmap & 0x0002) != 0 {
                throw AFPError.afpError(code: AFPResultCode.bitmapErr.rawValue)
            }

            let text = type == 0 ? loginMessage : serverMessage
            var reply = Data([
                UInt8((type >> 8) & 0xFF), UInt8(type & 0xFF),
                UInt8((bitmap >> 8) & 0xFF), UInt8(bitmap & 0xFF),
            ])
            if (bitmap & 0x0002) != 0 {
                let utf8 = Data(text.utf8)
                reply.append(UInt8((utf8.count >> 8) & 0xFF))
                reply.append(UInt8(utf8.count & 0xFF))
                reply.append(utf8)
            } else {
                let mac = MacRomanCodec.encodeWithReplacement(text).prefix(199)
                reply.append(UInt8(mac.count))
                reply.append(mac)
            }
            return reply
        default:
            return Data()
        }
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        Data()
    }

    private func buildStatusBlock(
        serverName: String,
        machineType: String,
        versions: [String],
        uams: [String],
        flags: UInt16
    ) -> Data {
        func pascal(_ s: String) -> Data {
            let b = MacRomanCodec.encodeWithReplacement(s).prefix(255)
            var d = Data([UInt8(b.count)])
            d.append(b)
            return d
        }

        let nameData = pascal(serverName)
        let machineData = pascal(machineType)

        var versionsData = Data([UInt8(versions.count)])
        for v in versions { versionsData.append(pascal(v)) }

        var uamsData = Data([UInt8(uams.count)])
        for u in uams { uamsData.append(pascal(u)) }

        // Header: 4 offsets (8 bytes) + flags (2 bytes) + serverName Pascal string
        let headerFixedLen = 10
        let machineOffset = UInt16(headerFixedLen + nameData.count)
        let versionsOffset = UInt16(Int(machineOffset) + machineData.count)
        let uamsOffset = UInt16(Int(versionsOffset) + versionsData.count)

        var out = Data()
        out.append(contentsOf: machineOffset.bigEndianBytes)
        out.append(contentsOf: versionsOffset.bigEndianBytes)
        out.append(contentsOf: uamsOffset.bigEndianBytes)
        out.append(contentsOf: UInt16(0).bigEndianBytes) // VolumeIconOffset
        out.append(contentsOf: flags.bigEndianBytes)
        out.append(nameData)
        out.append(machineData)
        out.append(versionsData)
        out.append(uamsData)
        return out
    }
}
