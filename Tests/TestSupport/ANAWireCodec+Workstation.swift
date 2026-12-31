// ANAWireCodec+Workstation.swift
// TestSupport
//
// The workstation side of the Network Assistant wire format: decoders for what the administrator
// sends and encoders for what a workstation answers. AfterTalk is only ever the administrator, so
// these are used by the mock workstation and by the codec tests, not by the app.
// Sources and binary offsets: see `Sources/AppleNetworkAssistant/ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import AppleNetworkAssistant
import AppleTalkCore
public import Foundation
import Utilities

extension ANAWireCodec {

    /// Decode a `0x7D01` authentication challenge request payload.
    public static func decodeAuthChallengeRequest(_ payload: Data) throws -> ANAAuthChallengeRequest {
        guard payload.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: payload.count)
        }
        let ver = readBE16(payload, at: 0)
        switch ver {
        case 0x012D:
            guard payload.count == 24 else {
                throw ANAWireError.truncatedData(expected: 24, available: payload.count)
            }
            return .dhex
        case 0x006E:
            guard payload.count >= 34 else {
                throw ANAWireError.truncatedData(expected: 34, available: payload.count)
            }
            let user = readCString(payload, at: 2, maxLength: 32)
            return .ard10(username: user)
        case 0x0001:
            return .classic
        default:
            throw ANAWireError.invalidField("Unsupported 0x7D01 auth version 0x\(String(ver, radix: 16))")
        }
    }

    /// Encode a `0x7D01` reply body (to be wrapped inside `0x0000` with `echoedOpcode = 0x7D01`).
    public static func encodeAuthChallengeReply(_ reply: ANAAuthChallengeReply) -> Data {
        switch reply {
        case .dhex(let generator, let serverPub):
            // 88 B body: [0x0000] + [g: BE32] + [Mb: 64 B] + [18 zero bytes].
            var out = Data(repeating: 0, count: 88)
            writeBE32(&out, at: 2, generator)
            let pubBytes = [UInt8](serverPub.prefix(64))
            let padLeft = 64 - pubBytes.count
            for i in 0..<pubBytes.count {
                out[6 + padLeft + i] = pubBytes[i]
            }
            return out

        case .ard10(let salt, let challenge):
            // 12 B body: [0x006E] + [salt: 2 B] + [challenge: 8 B].
            var out = Data(repeating: 0, count: 12)
            out[0] = 0x00
            out[1] = 0x6E
            if salt.count >= 1 { out[2] = salt[0] }
            if salt.count >= 2 { out[3] = salt[1] }
            let chBytes = [UInt8](challenge.prefix(8))
            for i in 0..<chBytes.count {
                out[4 + i] = chBytes[i]
            }
            return out

        case .classic(let version, let challenge):
            // 6 B body: [version: BE16 (100 or 1)] + [challenge: BE32].
            var out = Data(capacity: 6)
            appendBE16(&out, version)
            appendBE32(&out, challenge)
            return out

        case .error(let status):
            var out = Data(capacity: 2)
            appendBE16(&out, UInt16(bitPattern: status.rawValue))
            return out
        }
    }

    /// Decrypt the 128-byte AES-128-ECB credential block from an ARD 1.2 `0x7D00` login request
    /// (`ARD Agent` `FUN_0000584c`, `FUN_000449d4`).
    public static func decryptDHEXCredentials(
        _ encrypted: Data,
        cipher: ANACrypto.AES128ECB
    ) throws -> (username: String, password: String) {
        guard encrypted.count == 128 else {
            throw ANAWireError.truncatedData(expected: 128, available: encrypted.count)
        }
        guard let plain = cipher.decryptECB(encrypted) else {
            throw ANAWireError.cryptoError("AES-128-ECB decryption of DHEX credentials failed")
        }
        let user = readCString(plain, at: 0, maxLength: 64)
        let pass = readCString(plain, at: 64, maxLength: 64)
        return (user, pass)
    }

    /// Decode a `0x7D00` login request payload (distinguished unambiguously by exact length:
    /// `226` B = DHEX, `100` B = ARD 1.0, `68` B = Classic v100 + `"Mike"`, `64` B = Classic v1).
    public static func decodeAuthLoginRequest(_ payload: Data) throws -> ANAAuthLoginRequest {
        switch payload.count {
        case 226:
            let ma = Data(payload[payload.startIndex..<(payload.startIndex + 64)])
            let enc = Data(payload[(payload.startIndex + 66)..<(payload.startIndex + 194)])
            let admin = readPascalStr31(payload, at: 194)
            return .dhex(clientPublicKey: ma, encryptedCredentials: enc, adminName: admin)

        case 100:
            let user = readPascalStr31(payload, at: 0)
            let sha = Data(payload[(payload.startIndex + 32)..<(payload.startIndex + 52)])
            let admin = readPascalStr31(payload, at: 52)
            let atAddr = readBE32(payload, at: 84)
            let ipAddr = readBE32(payload, at: 88)
            return .ard10(username: user, sha1Digest: sha, adminName: admin, adminAppleTalk: atAddr, adminIPv4: ipAddr)

        case 64, 68:
            var candidates: [UInt32] = []
            for i in 0..<4 {
                candidates.append(readBE32(payload, at: i * 4))
            }
            let admin = readPascalStr31(payload, at: 16)
            let atAddr = readBE32(payload, at: 48)
            let ipAddr = readBE32(payload, at: 52)
            let hasMike = payload.count == 68
                && Data(payload[(payload.startIndex + 64)..<(payload.startIndex + 68)]) == ANAConstants.classicV100Trailer
            return .classic(
                candidateHashes: candidates,
                adminName: admin,
                adminAppleTalk: atAddr,
                adminIPv4: ipAddr,
                hasMikeTrailer: hasMike
            )

        default:
            throw ANAWireError.invalidField("Unexpected 0x7D00 login payload length \(payload.count)")
        }
    }

    /// Encode the 56-byte (`0x38`) `0x7D00` login reply body (`ARD Agent @ 0x0000584c`, `PROC_600.bin @ 0x10001888`).
    public static func encodeLoginReply(_ reply: ANALoginReply) -> Data {
        var out = Data(repeating: 0, count: 56)
        writeBE16(&out, at: 0, UInt16(bitPattern: reply.status.rawValue))
        writeBE32(&out, at: 2, reply.matchedAuthHash)
        writeBE16(&out, at: 6, reply.appleTalkAddress.network)
        out[8] = reply.appleTalkAddress.node
        out[9] = reply.appleTalkAddress.socket
        writeBE32(&out, at: 10, reply.ipv4Address)
        for i in 0..<min(6, reply.macAddress.count) {
            out[14 + i] = reply.macAddress[i]
        }
        writePascalStr31(reply.zoneName, into: &out, at: 22)
        writeBE16(&out, at: 54, reply.capabilityFlags)
        return out
    }

    /// Encode opcode `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`; `ARD Agent` `FUN_0000e7a8`).
    public static func encodeDiscoveryReply(_ reply: ANADiscoveryReply) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.discoveryReplySize)
        writeBE16(&out, at: 0, reply.versionTag)
        writeBE32(&out, at: 2, reply.ipv4Address)
        writeBE32(&out, at: 6, reply.subnetMask)
        writePascalStr31(reply.computerName, into: &out, at: 10)
        return out
    }

    /// Encode opcode `0x01` Workstation Status Beacon (`226` bytes = `0xE2`; `ARD Agent` `FUN_000072fc`).
    public static func encodeWorkstationStatus(_ status: ANAWorkstationStatus) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.statusReplySize)
        writeBE16(&out, at: 0, status.structVersion)
        writeBE16(&out, at: 34, 0x0001)
        writeBE16(&out, at: 36, status.activity.rawValue)
        writePascalStr31(status.frontmostApplication, into: &out, at: 40)
        writeBE32(&out, at: 72, status.frontmostCreator)
        out[76] = status.attentionRequested ? 1 : 0
        out[77] = status.isBusy ? 1 : 0
        writeBE16(&out, at: 78, UInt16(bitPattern: status.lastError))
        out.replaceSubrange(80..<90, with: status.activePeer.encode())
        writePascalStr31(status.currentUser, into: &out, at: 90)
        writePascalStr31(status.computerName, into: &out, at: 122)
        writePascalStr31(status.zoneName, into: &out, at: 154)
        writeBE32(&out, at: 186, status.privileges.rawValue)
        out[190] = 0x01
        out[191] = status.statusFlags
        out.replaceSubrange(196..<206, with: status.adminAddress.encode())
        writeBE32(&out, at: 206, status.idleTicks)
        writeBE32(&out, at: 210, status.clientVersion)
        for i in 0..<min(6, status.macAddress.count) {
            out[216 + i] = status.macAddress[i]
        }
        writeBE32(&out, at: 222, status.osVersionBCD)
        return out
    }

    /// Decode opcode `0x1E` Send Message payload (layout in ``ANAMessageRequest``).
    public static func decodeSendMessage(_ payload: Data) throws -> ANAMessageRequest {
        guard payload.count >= ANAConstants.sendMessagePacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.sendMessagePacketSize, available: payload.count)
        }
        let start = payload.startIndex + 65
        let body = payload[start..<(start + Int(payload[start - 1]))]
        return ANAMessageRequest(
            senderUserName: readPascalStr31(payload, at: 0),
            senderComputerName: readPascalStr31(payload, at: 32),
            body: MacRomanCodec.decode(Data(body)) ?? ""
        )
    }

    /// Decode opcode `0x1F` Lock / Unlock Curtain Screen payload (`0x242` = `578` bytes).
    ///
    /// Reconstructs the display message in the exact concatenation order performed by Classic
    /// `Network Assistant Startup` v4.0.3 (`INIT 26 @ 0x14c0..0x1518`): `Str255(+0x102) + Str255(+0x002)`,
    /// plus optional `Str63(+0x202)` PICT filename.
    public static func decodeLockScreen(_ payload: Data) throws -> ANAScreenLockRequest {
        guard !payload.isEmpty else {
            throw ANAWireError.truncatedData(expected: 1, available: 0)
        }
        let b = payload.startIndex
        let locked = payload[b] != 0
        guard locked else {
            return ANAScreenLockRequest(locked: false, curtainMessage: "", pictureName: "")
        }

        // Read optional prefix Str255 at +0x102 (copied first by INIT 26 @ 0x14d8..0x14e6).
        var prefixText = ""
        if payload.count > 0x102 {
            let pLen = Int(payload[b + 0x102])
            if 0x103 + pLen <= payload.count && pLen > 0 {
                prefixText = MacRomanCodec.decode(Data(payload[(b + 0x103)..<(b + 0x103 + pLen)])) ?? ""
            }
        }

        // Read primary/suffix Str255 at +0x002 (copied second by INIT 26 @ 0x14ec..0x14fa).
        var mainText = ""
        if payload.count > 0x002 {
            let mLen = Int(payload[b + 0x002])
            if 0x003 + mLen <= payload.count && mLen > 0 {
                mainText = MacRomanCodec.decode(Data(payload[(b + 0x003)..<(b + 0x003 + mLen)])) ?? ""
            }
        }

        // Read optional Str63 PICT filename at +0x202 (`INIT 26 @ 0x1506`).
        var pictName = ""
        if payload.count > 0x202 {
            let picLen = Int(payload[b + 0x202])
            if 0x203 + picLen <= payload.count && picLen > 0 {
                pictName = MacRomanCodec.decode(Data(payload[(b + 0x203)..<(b + 0x203 + picLen)])) ?? ""
            }
        }

        return ANAScreenLockRequest(locked: true, curtainMessage: prefixText + mainText, pictureName: pictName)
    }

    /// Decode opcode `0x3D` Power Control (`4` bytes).
    public static func decodePowerControl(_ payload: Data) throws -> ANAPowerAction {
        guard payload.count >= 4 else {
            throw ANAWireError.truncatedData(expected: 4, available: payload.count)
        }
        let raw = Int16(bitPattern: readBE16(payload, at: 2))
        guard let action = ANAPowerAction(rawValue: raw) else {
            throw ANAWireError.invalidField("Unknown 0x3D power action \(raw)")
        }
        return action
    }

    /// Encode an opcode `0x17` System Information report (layout in ``ANASystemInformation``).
    public static func encodeSystemInformation(_ info: ANASystemInformation) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.systemInfoReplySize)
        writeBE16(&out, at: 0x04, info.systemVersion)
        writeBE32(&out, at: 0x08, info.memoryBytes)
        writeBE16(&out, at: 0x1C, info.processor)
        writeBE16(&out, at: 0x1E, info.screenHeight)
        writeBE16(&out, at: 0x20, info.screenWidth)
        writeBE16(&out, at: 0x22, info.colorDepth)
        return out
    }

    /// Encode an opcode `0x3A` Hard Disk report (layout in ``ANAVolumeInformation``).
    public static func encodeHardDiskReport(_ volumes: [ANAVolumeInformation]) -> Data {
        var out = Data()
        appendBE32(&out, 1)
        appendBE16(&out, UInt16(clamping: volumes.count))
        for volume in volumes {
            var record = Data(repeating: 0, count: ANAConstants.hardDiskRecordSize)
            writePascalStr31(String(volume.name.prefix(27)), into: &record, at: 0)
            writeBE32(&record, at: 0x20, volume.totalKilobytes)
            writeBE32(&record, at: 0x24, volume.freeKilobytes)
            out.append(record)
        }
        return out
    }

    /// Decode opcode `0x42` Open Application / Open Item (`>= 92` bytes; `602` B on UDP, `<= 582` B on DDP).
    public static func decodeOpenItem(_ payload: Data) throws -> ANAOpenItemRequest {
        guard payload.count >= 92 else {
            throw ANAWireError.truncatedData(expected: 92, available: payload.count)
        }
        let b = payload.startIndex
        return ANAOpenItemRequest(
            applicationName: readPascalStr31(payload, at: 20),
            path: readCString(payload, at: 90, maxLength: min(512, payload.count - 90)),
            creator: readBE32(payload, at: 0),
            fileType: readBE32(payload, at: 4),
            useExactPath: payload[b + 52] != 0,
            findsByCreator: payload[b + 53] != 0,
            transactionID: readBE32(payload, at: 86)
        )
    }

    /// Decode opcode `0x0C` Rename Workstation (`32` bytes Pascal `Str31`).
    public static func decodeRename(_ payload: Data) throws -> String {
        guard payload.count >= 32 else {
            throw ANAWireError.truncatedData(expected: 32, available: payload.count)
        }
        return readPascalStr31(payload, at: 0)
    }

    /// Decode opcode `0x20` Input Event (`40` B cleartext or `48` B AES-128-ECB when `cipher != nil`;
    /// `ARD Agent` `FUN_0001b568 @ 0x0001b568`).
    public static func decodeInputEvent(
        _ payload: Data,
        cipher: ANACrypto.AES128ECB? = nil
    ) throws -> ANAInputEvent {
        let plain: Data
        if let cipher, payload.count == ANAConstants.encryptedInputEventSize {
            guard let decrypted = cipher.decryptECB(payload) else {
                throw ANAWireError.cryptoError("AES-128-ECB decryption of 0x20 input event failed")
            }
            plain = decrypted
        } else {
            guard payload.count >= ANAConstants.cleartextInputEventSize else {
                throw ANAWireError.truncatedData(expected: ANAConstants.cleartextInputEventSize, available: payload.count)
            }
            plain = payload
        }

        let b = plain.startIndex
        let whatRaw = readBE16(plain, at: 2)
        guard let what = ANAEventKind(rawValue: whatRaw) else {
            throw ANAWireError.invalidField("Unknown 0x20 EventRecord.what \(whatRaw)")
        }
        let message = readBE32(plain, at: 4)
        let v = Int16(bitPattern: readBE16(plain, at: 8))
        let h = Int16(bitPattern: readBE16(plain, at: 10))
        let kbType = readBE32(plain, at: 12)
        let btnState = readBE16(plain, at: 16)
        let keyMap = ANAKeyMap(bytes: Array(plain[(b + 18)..<(b + 34)]))
        let seq = readBE32(plain, at: 34)
        let ctrlState = readBE16(plain, at: 38)
        return ANAInputEvent(
            what: what,
            message: message,
            location: ANAQuickDrawPoint(v: v, h: h),
            keyboardType: kbType,
            mouseButtonDown: (btnState & 0x0080) == 0,
            keyMap: keyMap,
            sequence: seq,
            controlState: ctrlState
        )
    }

    /// Decode opcode `0x29` File Copy Control (`506` bytes = `0x1FA`).
    public static func decodeFileCopyControl(_ payload: Data) throws -> ANAFileCopyControl {
        guard payload.count >= 506 else {
            throw ANAWireError.truncatedData(expected: 506, available: payload.count)
        }
        let b = payload.startIndex
        let chunkSeq = readBE16(payload, at: 0)
        let sub = readBE16(payload, at: 2)
        let targetCount = readBE16(payload, at: 4)
        let startIdx = readBE16(payload, at: 6)
        let endIdx = readBE16(payload, at: 8)
        let last = payload[b + 10] != 0
        var destPath = ""
        var targets: [ANANetAddress] = []
        if sub == 8 {
            let len = min(492, Int(readBE16(payload, at: 12)))
            destPath = MacRomanCodec.decode(Data(payload[(b + 14)..<(b + 14 + len)])) ?? ""
        } else {
            let listStart = chunkSeq == 1 ? 66 : 12
            var off = listStart
            while off + ANANetAddress.wireSize <= 506 {
                if let addr = try? ANANetAddress.decode(from: payload, at: off), addr != .empty {
                    targets.append(addr)
                }
                off += ANANetAddress.wireSize
            }
        }
        return ANAFileCopyControl(
            chunkSequence: chunkSeq,
            subcommand: sub,
            targetCount: targetCount,
            startIndex: startIdx,
            endIndex: endIdx,
            isLastChunk: last,
            destinationPath: destPath,
            targets: targets
        )
    }

    /// Encode opcode `0x28` File Transfer Session Start (`1098` bytes = `0x44A`; `Handler_0x28 @ 0x0003821c`).
    public static func encodeFileTransferStart(sessionID: UInt16, clientIndex: UInt16) -> Data {
        var out = Data(repeating: 0, count: 1098)
        writeBE16(&out, at: 2, sessionID)
        writeBE16(&out, at: 4, clientIndex)
        return out
    }

    /// Decode opcode `0x0F` File Transfer Data/Metadata Block.
    public static func decodeFileTransferBlock(_ payload: Data) throws -> ANAFileTransferBlock {
        guard payload.count >= 22 else {
            throw ANAWireError.truncatedData(expected: 22, available: payload.count)
        }
        return ANAFileTransferBlock(
            subcommand: readBE16(payload, at: 0),
            sessionID: readBE16(payload, at: 2),
            checksum: readBE16(payload, at: 4),
            flags: readBE16(payload, at: 6),
            blockSequence: Int32(bitPattern: readBE32(payload, at: 8)),
            windowID: Int32(bitPattern: readBE32(payload, at: 12)),
            packetIndex: readBE16(payload, at: 16),
            maxPacketIndex: readBE16(payload, at: 18),
            forkType: readBE16(payload, at: 20),
            payload: Data(payload[(payload.startIndex + 22)...])
        )
    }

    /// Encode opcode `0x02` File Transfer ACK/NACK (`28` B for `0x003D` or `34` B for `0x003E`; `FUN_000363f8`).
    public static func encodeFileTransferAck(_ ack: ANAFileTransferAck) -> Data {
        let len = (ack.subcommand == 0x003E) ? 34 : 28
        var out = Data(repeating: 0, count: len)
        writeBE16(&out, at: 0, ack.subcommand)
        writeBE16(&out, at: 2, ack.sessionID)
        writeBE16(&out, at: 4, ack.clientIndex)
        writeBE32(&out, at: 12, UInt32(bitPattern: ack.windowID))
        writeBE16(&out, at: 16, 0xFFFF)
        writeBE16(&out, at: 20, ack.status.rawValue)
        writeBE16(&out, at: 22, UInt16(bitPattern: ack.errorCode))
        writeBE32(&out, at: 24, ack.missingBitmask)
        return out
    }

    /// Encode opcode `0x2B` File Copy Progress (`572` B for `kind = 1` or `124` B for `kind = 3`; `FUN_00034228`).
    public static func encodeFileCopyProgress(_ progress: ANAFileCopyProgress) -> Data {
        let len = (progress.kind == 3) ? 124 : 572
        var out = Data(repeating: 0, count: len)
        writeBE16(&out, at: 0, progress.kind)
        writeBE16(&out, at: 2, UInt16(bitPattern: progress.errorCode))
        writePascalStr31(progress.currentFileName, into: &out, at: 8)
        writeBE32(&out, at: 40, progress.itemCount)
        writeBE32(&out, at: 44, progress.bytesCopied)
        return out
    }

    /// Read a null-terminated C-string from a fixed `maxLength` slot.
    private static func readCString(_ data: Data, at offset: Int, maxLength: Int) -> String {
        guard offset >= 0, offset < data.count else { return "" }
        let b = data.startIndex + offset
        let limit = min(maxLength, data.count - offset)
        var end = 0
        while end < limit && data[b + end] != 0 {
            end += 1
        }
        guard end > 0 else { return "" }
        let slice = Data(data[b..<(b + end)])
        return String(data: slice, encoding: .utf8) ?? MacRomanCodec.decode(slice) ?? ""
    }
}
