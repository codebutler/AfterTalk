// TimbuktuWire.swift
// TimbuktuProtocol
//
// Byte-accurate big-endian wire encoders and decoders for Farallon / Netopia Timbuktu Pro:
// - Transaction Info Queries (`0x0023 / 0x00` and legacy `0x0020 / 0x00`)
// - Session Setup (`0x0023 / 0x07` and legacy 162-byte `0x22` stream connect)
// - 16-byte Stream Bind Token (`HS_TListener::Poll`, `FUN_1000ed5c`)
// - ScreenShare control opcodes (`0x05`, `0x03`, `0x80`..`0x83`, `0xFE`)
// - Control input event encoders (`0x00`, `0x01`, `0x02`, `0x06`, `0x08`, 4-byte mouse datagrams)
// - FlashNotes & Send File framing (`0xFF`..`0xF6`, 46 B Mac FileInfo + 8 B pad)
//
// Authoritative reverse-engineered specification:
// `docs/reverse-engineering/11-timbuktu.md` §§3, 5, 6.

public import Foundation
import Utilities

/// Big-endian wire codec for Timbuktu Pro transactions, session handshakes,
/// screen-sharing control/input packets, and FlashNotes / Send File transfers.
public enum TimbuktuWire {

    // MARK: - Big-Endian Primitive Helpers

    @inline(__always)
    public static func readU16BE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    @inline(__always)
    public static func readI16BE(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readU16BE(data, at: offset))
    }

    @inline(__always)
    public static func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    @inline(__always)
    public static func writeU16BE(_ value: UInt16, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8((value >> 8) & 0xFF)
        buf[offset + 1] = UInt8(value & 0xFF)
    }

    @inline(__always)
    public static func writeI16BE(_ value: Int16, into buf: inout [UInt8], at offset: Int) {
        writeU16BE(UInt16(bitPattern: value), into: &buf, at: offset)
    }

    @inline(__always)
    public static func writeU32BE(_ value: UInt32, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8((value >> 24) & 0xFF)
        buf[offset + 1] = UInt8((value >> 16) & 0xFF)
        buf[offset + 2] = UInt8((value >> 8) & 0xFF)
        buf[offset + 3] = UInt8(value & 0xFF)
    }

    /// Reads a fixed-slot MacRoman Pascal string (`[len, bytes...]`) from `data` at `offset`.
    public static func readPascalString(_ data: Data, at offset: Int, maxSlotLength: Int) -> String {
        guard offset >= 0, offset < data.count else { return "" }
        let base = data.startIndex + offset
        let rawLen = Int(data[base])
        let avail = min(maxSlotLength - 1, data.count - offset - 1)
        let len = min(rawLen, max(0, avail))
        guard len > 0 else { return "" }
        let slice = data[(base + 1)..<(base + 1 + len)]
        return MacRomanCodec.decode(Data(slice)) ?? ""
    }

    /// Writes a MacRoman Pascal string into a fixed-size zero-padded slot in `buf`.
    public static func writePascalString(_ string: String, into buf: inout [UInt8], at offset: Int, slotLength: Int) {
        guard slotLength >= 1 else { return }
        let maxChars = slotLength - 1
        let encoded = Array(MacRomanCodec.encodeWithReplacement(string).prefix(maxChars))
        buf[offset] = UInt8(encoded.count)
        for (idx, byte) in encoded.enumerated() {
            buf[offset + 1 + idx] = byte
        }
    }

    // MARK: - 1. Transaction Info Queries (`0x0023 / 0x00` & Legacy `0x0020 / 0x00`)

    /// Encodes a modern `0x0023 / 0x00` Host & Service Info Query (`8` bytes).
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000f45c @ 0x1000f45c`;
    /// `docs/reverse-engineering/11-timbuktu.md` §3.2.
    public static func encodeInfoQuery(
        service: TimbuktuServiceID = .observe,
        protocolVersion: UInt16 = TimbuktuConstants.modernProtocolVersion
    ) -> Data {
        var buf = [UInt8](repeating: 0, count: 8)
        writeU16BE(protocolVersion, into: &buf, at: 0)
        buf[2] = 0x00                 // opcode = Info Query
        buf[3] = 0x00
        buf[4] = service.rawValue     // serviceID (0..15 or 0xFF)
        buf[5] = 0x00
        writeU16BE(0x0001, into: &buf, at: 6)
        return Data(buf)
    }

    /// Encodes a legacy `0x0020 / 0x00` Host Info Query (`4` bytes).
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000fe94 @ 0x1000fe94`;
    /// `docs/reverse-engineering/11-timbuktu.md` §3.4.
    public static func encodeLegacyInfoQuery() -> Data {
        Data([0x00, 0x20, 0x00, 0x00])
    }

    /// Decodes a `0x0023 / 0x00` (minimum `0x8E` = 142 B) or legacy `0x0020 / 0x00` (`0xD4` = 212 B)
    /// Host Info Reply.
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000f45c @ 0x1000f45c`, `FUN_1000fe94 @ 0x1000fe94`.
    public static func decodeInfoReply(_ data: Data, requestedService: TimbuktuServiceID = .observe) throws -> TimbuktuHostInfo {
        guard data.count >= 4 else {
            throw TimbuktuError.malformedPacket("Info reply truncated (\(data.count) B)")
        }
        let version = readU16BE(data, at: 0)
        let errCode = readI16BE(data, at: 2)
        if errCode != 0 {
            throw TimbuktuError.fromHostCode(errCode, service: requestedService)
        }

        if version == TimbuktuConstants.legacyInfoProtocolVersion {
            // Legacy 0x0020 reply: 212 bytes (0xD4)
            guard data.count >= 0xC0 else {
                throw TimbuktuError.malformedPacket("Legacy 0x0020 info reply too short (\(data.count) B)")
            }
            let hostName = readPascalString(data, at: 0x04, maxSlotLength: 34)
            let machineInfo = readPascalString(data, at: 0x36, maxSlotLength: 66)
            let authMethod = TimbuktuAuthMethod(rawValue: data[data.startIndex + 0x79]) ?? .scrambledPassword
            let challenge = Data(data[(data.startIndex + 0x7A)..<(data.startIndex + 0x82)])

            // 5 × 12-byte service entries at +0x84..+0xBF for serviceID 0..4
            var ports: [UInt8: UInt16] = [:]
            var svcVer: UInt16 = 0
            var guestAllowed = false
            var authRequired = false
            var oldGuestAllowed = false
            var regUserAllowed = false
            for svcID: UInt8 in 0..<5 {
                let entryOff = 0x84 + Int(svcID) * 12
                let port = readU16BE(data, at: entryOff + 8)
                if port != 0 {
                    ports[svcID] = port
                }
                if svcID == requestedService.rawValue {
                    guestAllowed = data[data.startIndex + entryOff + 1] != 0
                    authRequired = data[data.startIndex + entryOff + 2] != 0
                    oldGuestAllowed = data[data.startIndex + entryOff + 3] != 0
                    regUserAllowed = data[data.startIndex + entryOff + 0] != 0
                    svcVer = readU16BE(data, at: entryOff + 6)
                }
            }
            return TimbuktuHostInfo(
                protocolVersion: version,
                hostName: hostName,
                machineInfo: machineInfo,
                hostPlatform: .macintosh,
                authMethod: authMethod,
                challenge: challenge,
                queriedService: requestedService,
                serviceVersion: svcVer,
                guestAllowed: guestAllowed,
                authRequired: authRequired,
                oldGuestAllowed: oldGuestAllowed,
                registeredUserAllowed: regUserAllowed,
                legacyServicePorts: ports
            )
        }

        // Modern 0x0023 / 0x0024 reply: >= 0x8E (142 bytes)
        guard data.count >= 0x82 else {
            throw TimbuktuError.malformedPacket("0x0023 info reply too short (\(data.count) B)")
        }
        let rawHostName = readPascalString(data, at: 0x04, maxSlotLength: 34)
        let machineInfo = readPascalString(data, at: 0x26, maxSlotLength: 66)
        let hostName = rawHostName.isEmpty ? machineInfo : rawHostName
        let hostPlatform = TimbuktuPlatform(rawValue: data[data.startIndex + 0x68]) ?? .macintosh
        let authMethod = TimbuktuAuthMethod(rawValue: data[data.startIndex + 0x69]) ?? .desChallengeResponse
        let challenge = Data(data[(data.startIndex + 0x6A)..<(data.startIndex + 0x72)])
        let queriedSvc = TimbuktuServiceID(rawValue: data[data.startIndex + 0x76]) ?? requestedService
        let serviceVersion = readU16BE(data, at: 0x78)
        let guestAllowed = data[data.startIndex + 0x7B] != 0
        let authRequired = data[data.startIndex + 0x7C] != 0
        let oldGuestAllowed = data[data.startIndex + 0x7D] != 0
        let registeredUserAllowed = data[data.startIndex + 0x7E] != 0

        return TimbuktuHostInfo(
            protocolVersion: version,
            hostName: hostName,
            machineInfo: machineInfo,
            hostPlatform: hostPlatform,
            authMethod: authMethod,
            challenge: challenge,
            queriedService: queriedSvc,
            serviceVersion: serviceVersion,
            guestAllowed: guestAllowed,
            authRequired: authRequired,
            oldGuestAllowed: oldGuestAllowed,
            registeredUserAllowed: registeredUserAllowed
        )
    }

    // MARK: - 2. Session Setup (`0x0023 / 0x07` & 16-Byte Stream Bind Token)

    /// Encodes a modern `0x0023 / 0x07` Session Setup Request (`0xA8` = 168 bytes).
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000f840 @ 0x1000f840`;
    /// `docs/reverse-engineering/11-timbuktu.md` §3.3.
    public static func encodeSessionSetupRequest(
        protocolVersion: UInt16 = TimbuktuConstants.modernProtocolVersion,
        service: TimbuktuServiceID,
        maxServiceVersion: UInt16,
        credentials: TimbuktuCredentials,
        authMethod: TimbuktuAuthMethod = .desChallengeResponse,
        challenge: Data,
        clientCookie: UInt32,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        clientPlatform: TimbuktuPlatform = .macintosh,
        mouseDatagramPort: UInt16 = 0
    ) -> Data {
        var buf = [UInt8](repeating: 0, count: 0xA8)
        writeU16BE(protocolVersion, into: &buf, at: 0x00)
        buf[0x02] = 0x07 // opcode = Session Setup
        buf[0x03] = 0x00
        buf[0x04] = authMethod.rawValue
        buf[0x05] = 0x00

        // Echo 8-byte host challenge at +0x06..+0x0D
        for i in 0..<min(8, challenge.count) {
            buf[0x06 + i] = challenge[challenge.startIndex + i]
        }

        // Populate authKind (+0x16), username (+0x18), password (+0x38), and DES response (+0x0E)
        let effectiveDisplayName: String
        switch credentials {
        case .guest:
            buf[0x16] = TimbuktuAuthKind.guest.rawValue
            effectiveDisplayName = clientDisplayName
        case .askPermission(let visitor):
            buf[0x16] = TimbuktuAuthKind.askPermission.rawValue
            buf[0x17] = 0x01 // bit 0: client understands Ask-pending flag
            effectiveDisplayName = visitor.isEmpty ? clientDisplayName : visitor
        case .registeredUser(let username, let password, _):
            buf[0x16] = TimbuktuAuthKind.registeredUser.rawValue
            writePascalString(username, into: &buf, at: 0x18, slotLength: 32)
            if authMethod == .desChallengeResponse {
                let resp = TimbuktuCrypto.registeredUserResponse(challenge: challenge, password: password)
                for i in 0..<min(8, resp.count) {
                    buf[0x0E + i] = resp[resp.startIndex + i]
                }
            } else {
                let scrambled = TimbuktuCrypto.encodeScrambledPassword(password)
                for i in 0..<min(16, scrambled.count) {
                    buf[0x38 + i] = scrambled[i]
                }
            }
            effectiveDisplayName = clientDisplayName
        case .oldGuestPassword(let password, _):
            buf[0x16] = TimbuktuAuthKind.oldGuestPassword.rawValue
            if authMethod == .desChallengeResponse {
                let resp = TimbuktuCrypto.oldGuestResponse(challenge: challenge, password: password)
                for i in 0..<min(8, resp.count) {
                    buf[0x0E + i] = resp[resp.startIndex + i]
                }
            } else {
                writePascalString(password, into: &buf, at: 0x38, slotLength: 16)
            }
            effectiveDisplayName = clientDisplayName
        }

        // Client display name at +0x52 (Str65, 66 bytes)
        writePascalString(effectiveDisplayName, into: &buf, at: 0x52, slotLength: 66)
        buf[0x94] = clientPlatform.rawValue
        buf[0x95] = service.rawValue
        writeU16BE(maxServiceVersion, into: &buf, at: 0x96)
        writeU32BE(clientCookie, into: &buf, at: 0x98)
        writeU32BE(0, into: &buf, at: 0x9C) // existing session token = 0
        buf[0xA0] = 0x00
        writeI16BE(0x2800, into: &buf, at: 0xA2) // stream buffer hint
        writeU32BE(UInt32(mouseDatagramPort), into: &buf, at: 0xA4)

        return Data(buf)
    }

    /// Decodes a `0x0023 / 0x07` Session Setup Reply (`>= 0x24` bytes; `0x2C` for ScreenShare).
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000f840 @ 0x1000f840`;
    /// `pef_2_Host.ScreenSharingHost.ppc.pef` `FUN_10004b38 @ 0x10004b38`.
    public static func decodeSessionSetupReply(
        _ data: Data,
        requestedService: TimbuktuServiceID
    ) throws -> TimbuktuSessionSetupReply {
        guard data.count >= 4 else {
            throw TimbuktuError.malformedPacket("Session setup reply truncated (\(data.count) B)")
        }
        let version = readU16BE(data, at: 0x00)
        let errCode = readI16BE(data, at: 0x02)
        if errCode != 0 {
            throw TimbuktuError.fromHostCode(errCode, service: requestedService)
        }
        guard data.count >= 0x18 else {
            throw TimbuktuError.malformedPacket("Session setup reply shorter than 24 B (\(data.count) B)")
        }
        let flags = data[data.startIndex + 0x04]
        let askPending = (flags & 0x01) != 0
        let hostPlatform = TimbuktuPlatform(rawValue: data[data.startIndex + 0x06]) ?? .macintosh
        let serviceID = TimbuktuServiceID(rawValue: data[data.startIndex + 0x07]) ?? requestedService
        let negotiatedVer = readU16BE(data, at: 0x08)
        let streamPort = readU16BE(data, at: 0x0A)
        let hostToken = readU32BE(data, at: 0x0E)
        let privMask = readU16BE(data, at: 0x12)

        var screenW = 0
        var screenH = 0
        var monitorCount = 1
        var hostColorEnabled = true
        if (serviceID == .control || serviceID == .observe), data.count >= 0x2B {
            screenW = Int(readI16BE(data, at: 0x24))
            screenH = Int(readI16BE(data, at: 0x26))
            monitorCount = max(1, Int(data[data.startIndex + 0x29]))
            hostColorEnabled = data[data.startIndex + 0x2A] != 0
        }

        return TimbuktuSessionSetupReply(
            protocolVersion: version,
            errorCode: 0,
            askPending: askPending,
            hostPlatform: hostPlatform,
            serviceID: serviceID,
            negotiatedServiceVersion: negotiatedVer,
            streamPort: streamPort,
            hostSessionToken: hostToken,
            privilegeMask: privMask,
            screenWidth: screenW,
            screenHeight: screenH,
            monitorCount: monitorCount,
            hostColorEnabled: hostColorEnabled
        )
    }

    /// Encodes the **16-byte Stream Bind Token** sent as the very first 16 bytes on a 2-step
    /// ADSP or TCP stream (`HS_TListener::Poll`, `pef_2_TimbuktuHost.ppc.pef @ 0x1000ed5c`).
    ///
    /// Layout: `[clientCookie:UInt32 BE][hostSessionToken:UInt32 BE][challenge[0..7]]`.
    public static func encodeStreamBindToken(
        clientCookie: UInt32,
        hostSessionToken: UInt32,
        challenge: Data
    ) -> Data {
        var buf = [UInt8](repeating: 0, count: 16)
        writeU32BE(clientCookie, into: &buf, at: 0)
        writeU32BE(hostSessionToken, into: &buf, at: 4)
        for i in 0..<min(8, challenge.count) {
            buf[8 + i] = challenge[challenge.startIndex + i]
        }
        return Data(buf)
    }

    // MARK: - 3. Legacy 1-Step `0x22` Stream Connect (Timbuktu Pro 1.x–2.x)

    /// Encodes a legacy 162-byte (`0xA2`) `0x22` Stream Connect Request
    /// (`pef_2_TimbuktuHost.ppc.pef` `FUN_100101c4 @ 0x100101c4`).
    public static func encodeLegacyStreamConnectRequest(
        service: TimbuktuServiceID,
        maxServiceVersion: UInt16,
        credentials: TimbuktuCredentials,
        authMethod: TimbuktuAuthMethod = .scrambledPassword,
        challenge: Data,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        clientPlatform: TimbuktuPlatform = .macintosh,
        mouseDatagramPort: UInt16 = 0
    ) -> Data {
        var buf = [UInt8](repeating: 0, count: 0xA2)
        buf[0x00] = TimbuktuConstants.legacyStreamMagic // 0x22
        buf[0x01] = authMethod.rawValue
        for i in 0..<min(8, challenge.count) {
            buf[0x02 + i] = challenge[challenge.startIndex + i]
        }

        let effectiveDisplayName: String
        switch credentials {
        case .guest:
            buf[0x12] = TimbuktuAuthKind.guest.rawValue
            effectiveDisplayName = clientDisplayName
        case .askPermission(let visitor):
            buf[0x12] = TimbuktuAuthKind.askPermission.rawValue
            buf[0x13] = 0x01
            effectiveDisplayName = visitor.isEmpty ? clientDisplayName : visitor
        case .registeredUser(let username, let password, _):
            buf[0x12] = TimbuktuAuthKind.registeredUser.rawValue
            writePascalString(username, into: &buf, at: 0x14, slotLength: 32)
            if authMethod == .desChallengeResponse {
                let resp = TimbuktuCrypto.registeredUserResponse(challenge: challenge, password: password)
                for i in 0..<min(8, resp.count) {
                    buf[0x0A + i] = resp[resp.startIndex + i]
                }
            } else {
                let scrambled = TimbuktuCrypto.encodeScrambledPassword(password)
                for i in 0..<min(16, scrambled.count) {
                    buf[0x34 + i] = scrambled[i]
                }
            }
            effectiveDisplayName = clientDisplayName
        case .oldGuestPassword(let password, _):
            buf[0x12] = TimbuktuAuthKind.oldGuestPassword.rawValue
            if authMethod == .desChallengeResponse {
                let resp = TimbuktuCrypto.oldGuestResponse(challenge: challenge, password: password)
                for i in 0..<min(8, resp.count) {
                    buf[0x0A + i] = resp[resp.startIndex + i]
                }
            } else {
                writePascalString(password, into: &buf, at: 0x34, slotLength: 16)
            }
            effectiveDisplayName = clientDisplayName
        }

        writePascalString(effectiveDisplayName, into: &buf, at: 0x56, slotLength: 66)
        buf[0x98] = clientPlatform.rawValue
        buf[0x99] = service.rawValue
        writeU16BE(maxServiceVersion, into: &buf, at: 0x9A)
        writeI16BE(Int16(bitPattern: mouseDatagramPort), into: &buf, at: 0x9C)
        return Data(buf)
    }

    /// Decodes a legacy 26-byte (`0x1A`) `0x22` Stream Connect Reply
    /// (`pef_2_TimbuktuHost.ppc.pef` `FUN_100103a0 @ 0x100103a0`).
    public static func decodeLegacyStreamConnectReply(
        _ data: Data,
        requestedService: TimbuktuServiceID
    ) throws -> TimbuktuSessionSetupReply {
        guard data.count >= 0x1A else {
            throw TimbuktuError.malformedPacket("Legacy 0x22 connect reply truncated (\(data.count) B)")
        }
        let errCode = readI16BE(data, at: 0x00)
        if errCode != 0 {
            throw TimbuktuError.fromHostCode(errCode, service: requestedService)
        }
        let askPending = data[data.startIndex + 0x03] != 0
        let svcID = TimbuktuServiceID(rawValue: data[data.startIndex + 0x05]) ?? requestedService
        let negotiatedVer = readU16BE(data, at: 0x06)

        // ScreenShare legacy service reply bytes at +0x08..+0x0F (width, height, subVer, monitors, color)
        var screenW = 0
        var screenH = 0
        var monitorCount = 1
        var hostColorEnabled = true
        if svcID == .control || svcID == .observe {
            screenW = Int(readI16BE(data, at: 0x08))
            screenH = Int(readI16BE(data, at: 0x0A))
            monitorCount = max(1, Int(data[data.startIndex + 0x0D]))
            hostColorEnabled = data[data.startIndex + 0x0E] != 0
        }

        return TimbuktuSessionSetupReply(
            protocolVersion: UInt16(TimbuktuConstants.legacyStreamMagic),
            errorCode: 0,
            askPending: askPending,
            hostPlatform: .macintosh,
            serviceID: svcID,
            negotiatedServiceVersion: negotiatedVer,
            screenWidth: screenW,
            screenHeight: screenH,
            monitorCount: monitorCount,
            hostColorEnabled: hostColorEnabled
        )
    }

    // MARK: - 4. ScreenShare Control & Capability Packets

    /// Encodes the Client Display Capabilities packet (`opcode 0x05`, 10 bytes) sent to a Mac host
    /// immediately after ScreenShare stream establishment (`ScreenShare_Client_DropIn.pef @ 0x1001cd08`,
    /// `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x100030fc`; verified live on Timbuktu Pro 3.0 v9).
    public static func encodeDisplayCapabilities(
        qdpVersion: UInt16 = TimbuktuConstants.maxScreenShareVersion,
        colorEnabled: Bool = true,
        maxPixelDepth: Int16 = 32
    ) -> Data {
        var buf = [UInt8](repeating: 0, count: 10)
        buf[0] = 0x05
        buf[1] = 0x00
        writeU16BE(qdpVersion, into: &buf, at: 2)
        writeU32BE(colorEnabled ? TimbuktuConstants.clientCapColor : 0, into: &buf, at: 4)
        writeI16BE(maxPixelDepth, into: &buf, at: 8)
        return Data(buf)
    }

    /// Encodes a Client Font Intersect packet (`opcode 0x03`, `4 + 8 * entries.count` bytes)
    /// telling a Mac host which fonts/sizes to clear so it renders text as bitmaps
    /// (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10003034`, `ScreenShare_Client_DropIn.pef @ 0x1001e318`).
    ///
    /// Pass `(0, 0, 0, 0)` as the final entry to signal end-of-font-list and trigger QDC start.
    public static func encodeFontIntersect(
        entries: [(fontID: Int16, clearMask0: UInt16, clearMask1: UInt16, clearMask2: UInt16)]
    ) -> Data {
        let bounded = entries.prefix(Int(Int16.max))
        var buf = [UInt8](repeating: 0, count: 4 + bounded.count * 8)
        buf[0] = 0x03
        buf[1] = 0x00
        writeI16BE(Int16(bounded.count), into: &buf, at: 2)
        for (idx, e) in bounded.enumerated() {
            let off = 4 + idx * 8
            writeI16BE(e.fontID, into: &buf, at: off)
            writeU16BE(e.clearMask0, into: &buf, at: off + 2)
            writeU16BE(e.clearMask1, into: &buf, at: off + 4)
            writeU16BE(e.clearMask2, into: &buf, at: off + 6)
        }
        return Data(buf)
    }

    // MARK: - 5. Control Input Event Encoders (`0x00`, `0x01`, `0x02`, `0x06`, `0x08`, MouseGram)

    /// Encodes a Control-mode input event for the main ScreenShare stream
    /// (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10002ed8..0x100033a4`,
    /// `ScreenShare_Client_DropIn.pef @ 0x1001f048..0x1001fd94`).
    ///
    /// - Parameters:
    ///   - event: High-level mouse/keyboard/KeyMap input event.
    ///   - useCompactKeys: When `true` (host advertised `0x82` bit `0x01000000`), encodes keys
    ///     using compact 10-byte opcode `0x06`; otherwise uses 34-byte opcode `0x00`.
    ///   - eventWhenTicks: Classic Mac 60 Hz tick timestamp (pass `0` for double-click coalescing).
    public static func encodeStreamInput(
        _ event: TimbuktuInputEvent,
        useCompactKeys: Bool = true,
        eventWhenTicks: UInt32 = 1
    ) -> Data {
        switch event {
        case .mouseMove(let x, let y):
            // Opcode 0x08 (6 bytes, protocol version >= 9): [0x08][0x00][v:i16 BE][h:i16 BE]
            // Note Mac Point order is (v = y, h = x)!
            var buf = [UInt8](repeating: 0, count: 6)
            buf[0] = 0x08
            buf[1] = 0x00
            writeI16BE(y, into: &buf, at: 2)
            writeI16BE(x, into: &buf, at: 4)
            return Data(buf)

        case .mouseButton(let x, let y, let down, let modifiers):
            // Opcode 0x01 (18 bytes): [0x01][0x00][EventRecord 16B]
            // Mac Toolbox: what = 1 (mouseDown) / 2 (mouseUp); modifiers bit 0x0080 = buttonUp.
            var buf = [UInt8](repeating: 0, count: 18)
            buf[0] = 0x01
            buf[1] = 0x00
            writeU16BE(down ? 1 : 2, into: &buf, at: 2)
            writeU32BE(0, into: &buf, at: 4)
            writeU32BE(eventWhenTicks, into: &buf, at: 8)
            writeI16BE(y, into: &buf, at: 12) // Point.v
            writeI16BE(x, into: &buf, at: 14) // Point.h
            var mods = modifiers
            if down {
                mods.remove(.buttonUp)
            } else {
                mods.insert(.buttonUp)
            }
            writeU16BE(mods.rawValue, into: &buf, at: 16)
            return Data(buf)

        case .key(let adbKeyCode, let character, let isKeyUp, let modifiers):
            let what: UInt16 = isKeyUp ? 4 : 3 // keyUp = 4, keyDown = 3
            let message: UInt32 = (UInt32(adbKeyCode & 0x7F) << 8) | UInt32(character)
            if useCompactKeys {
                // Opcode 0x06 (10 bytes): [0x06][0x00][what:u16][message:u32][modifiers:u16]
                var buf = [UInt8](repeating: 0, count: 10)
                buf[0] = 0x06
                buf[1] = 0x00
                writeU16BE(what, into: &buf, at: 2)
                writeU32BE(message, into: &buf, at: 4)
                writeU16BE(modifiers.rawValue, into: &buf, at: 8)
                return Data(buf)
            } else {
                // Opcode 0x00 (34 bytes): [0x00][0x00][EventRecord 16B][KeyMap 16B]
                var buf = [UInt8](repeating: 0, count: 34)
                buf[0] = 0x00
                buf[1] = 0x00
                writeU16BE(what, into: &buf, at: 2)
                writeU32BE(message, into: &buf, at: 4)
                writeU32BE(eventWhenTicks, into: &buf, at: 8)
                writeU16BE(modifiers.rawValue, into: &buf, at: 16)
                // Populate the 128-bit Classic Mac ADB KeyMap with active modifier bits
                // (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10: Cmd=0x37, Shift=0x38,
                // CapsLock=0x39, Opt=0x3A, Ctrl=0x3B) plus the primary key when held.
                @inline(__always)
                func setKeyMapBit(_ code: UInt8) {
                    let byteIndex = Int(code & 0x7F) >> 3
                    let bitMask = UInt8(1 << (code & 0x07))
                    buf[18 + byteIndex] |= bitMask
                }
                if modifiers.contains(.command)  { setKeyMapBit(0x37) }
                if modifiers.contains(.shift)    { setKeyMapBit(0x38) }
                if modifiers.contains(.capsLock) { setKeyMapBit(0x39) }
                if modifiers.contains(.option)   { setKeyMapBit(0x3A) }
                if modifiers.contains(.control)  { setKeyMapBit(0x3B) }
                if !isKeyUp {
                    setKeyMapBit(adbKeyCode)
                }
                return Data(buf)
            }

        case .keyMapSync(let keyMap):
            // Opcode 0x02 (18 bytes): [0x02][0x00][KeyMap 16B]
            var buf = [UInt8](repeating: 0, count: 18)
            buf[0] = 0x02
            buf[1] = 0x00
            for i in 0..<min(16, keyMap.count) {
                buf[2 + i] = keyMap[keyMap.startIndex + i]
            }
            return Data(buf)
        }
    }

    /// Encodes a 4-byte legacy MouseGram datagram (`[v:Int16 BE][h:Int16 BE]`) for
    /// ScreenShare protocol version `< 9` (`ScreenSharingHost @ 0x10004eb4`).
    public static func encodeMouseDatagram(x: Int16, y: Int16) -> Data {
        var buf = [UInt8](repeating: 0, count: 4)
        writeI16BE(y, into: &buf, at: 0) // Point.v
        writeI16BE(x, into: &buf, at: 2) // Point.h
        return Data(buf)
    }

    // MARK: - 6. FlashNotes & Send File Framing (`pef_0_Host.SendHost.ppc.pef`)

    /// Send / FlashNotes 1-byte stream opcodes (`SH_TSendClient`, `FUN_100022b4 @ 0x100022b4`,
    /// jump table `r2 + 0x64c`, state 6 `0x10002504`).
    public enum SendOpcode: UInt8, Sendable {
        case startTransfer = 0xFF // -1
        case endTransfer   = 0xFE // -2
        case startFolder   = 0xFD // -3
        case endFolder     = 0xFC // -4
        case startFile     = 0xFB // -5
        case endFile       = 0xFA // -6
        case startFork     = 0xF9 // -7
        case dataChunk     = 0xF8 // -8
        case endFork       = 0xF7 // -9
        case abort         = 0xF6 // -10
    }

    /// Formats a FlashNote text body into the exact CR-delimited MacRoman document validated
    /// by `pef_0_Host.SendHost.ppc.pef` `FUN_100030fc @ 0x100030fc` (`PackedData 0x1000afd0..0x1000b045`).
    public static func formatFlashNoteDocument(message: String) -> Data {
        // Normalize LF/CRLF to Classic Mac CR (0x0D).
        let normalized = message
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        let fullText = "Timbuktu Pro Note\rVersion:2.0 Macintosh\rText:\r\(normalized)\r"
        return MacRomanCodec.encodeWithReplacement(fullText)
    }

    /// Encodes `StartTransfer` (`0xFF`, plus 8-byte `[totalBytes:u32][itemCount:u32]` when `version >= 5`).
    ///
    /// Citation: `pef_0_Host.SendHost.ppc.pef` `FUN_10004280 @ 0x10004280`.
    public static func encodeStartTransfer(
        protocolVersion: UInt16,
        totalBytes: UInt32,
        itemCount: UInt32
    ) -> Data {
        if protocolVersion >= 5 {
            var buf = [UInt8](repeating: 0, count: 9)
            buf[0] = SendOpcode.startTransfer.rawValue
            writeU32BE(totalBytes, into: &buf, at: 1)
            writeU32BE(itemCount, into: &buf, at: 5)
            return Data(buf)
        } else {
            return Data([SendOpcode.startTransfer.rawValue])
        }
    }

    /// Encodes `StartFile` (`0xFB` + 46-byte `FileInfo` + 8 trailing zero bytes + Pascal filename).
    ///
    /// **Verified Wire Requirement (`FUN_100046cc @ 0x10004720`):** The host reads `0x36` (54) bytes
    /// of file metadata (`0x2E` bytes used + `8` trailing bytes discarded) before reading the
    /// Pascal filename. Omitting those 8 trailing bytes desynchronizes the stream!
    public static func encodeStartFile(
        filename: String,
        fileType: UInt32,
        fileCreator: UInt32,
        finderFlags: UInt16 = 0,
        dataForkLength: UInt32,
        resourceForkLength: UInt32 = 0,
        macTimestamp: UInt32 = 0
    ) -> Data {
        let macName = Array(MacRomanCodec.encodeWithReplacement(filename).prefix(31))
        var buf = [UInt8](repeating: 0, count: 1 + 0x36 + 1 + macName.count)
        buf[0] = SendOpcode.startFile.rawValue
        // 46-byte FileInfo starting at buf[1]:
        // +0x00 isLocked (0), +0x01 isProtected (0)
        writeU16BE(finderFlags, into: &buf, at: 1 + 0x02)
        writeU32BE(fileType, into: &buf, at: 1 + 0x04)
        writeU32BE(fileCreator, into: &buf, at: 1 + 0x08)
        writeU32BE(macTimestamp, into: &buf, at: 1 + 0x0C)
        writeU32BE(macTimestamp, into: &buf, at: 1 + 0x10)
        writeU32BE(0, into: &buf, at: 1 + 0x14) // dirID = 0 for files
        writeU32BE(dataForkLength, into: &buf, at: 1 + 0x18)
        writeU32BE(resourceForkLength, into: &buf, at: 1 + 0x1C)
        writeU32BE(0xFFFF_FFFF, into: &buf, at: 1 + 0x20) // fdLocation unset
        // +0x2E..+0x35: 8 trailing bytes (zero-filled, required by FUN_100046cc)
        let nameOff = 1 + 0x36
        buf[nameOff] = UInt8(macName.count)
        for (idx, b) in macName.enumerated() {
            buf[nameOff + 1 + idx] = b
        }
        return Data(buf)
    }

    /// Encodes `StartFork` (`[0xF9, forkType]`, where `0` = data fork, `1` = resource fork).
    public static func encodeStartFork(isResourceFork: Bool) -> Data {
        Data([SendOpcode.startFork.rawValue, isResourceFork ? 0x01 : 0x00])
    }

    /// Encodes a fork data chunk (`[0xF8][chunkLen:i16 BE][payload]`, max `0x7FFF` bytes per chunk).
    ///
    /// Citation: `pef_0_Host.SendHost.ppc.pef` `FUN_10004ce4 @ 0x10004ce4`.
    public static func encodeForkChunk(_ payload: Data) -> Data {
        var out = Data(capacity: 3 + payload.count)
        out.append(SendOpcode.dataChunk.rawValue)
        let len = UInt16(min(payload.count, 0x7FFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(payload.prefix(Int(len)))
        return out
    }
}
