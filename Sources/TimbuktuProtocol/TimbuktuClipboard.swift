// TimbuktuClipboard.swift
// TimbuktuProtocol
//
// Farallon / Netopia Timbuktu Pro Service 4 (`clipboard`, service version 2) bidirectional
// Scrap Manager clipboard push/pull wire codec and high-level client operations.
//
// Authoritative binary verification (Timbuktu Pro 5.0, compatible with Timbuktu Pro 3.0+):
// - Host handler: `pef_2_Host.ScreenSharingHost.ppc.pef` (`CH_TClipboardServiceHandler`):
//   - `FUN_10000214`: initializes clipboard service version `2` (`*(short *)(self + 0x1d2) = 2`)
//   - `FUN_10009f70`: computes `(maxFlavorSize, totalScrapSize)` over `InfoScrap()->scrapHandle`
//   - `FUN_1000a138` / `FUN_1000a22c`: reads `[OSType:4][len:4][data:len+(len&1)]` from temp file
//     into `ZeroScrap()` + `PutScrap(len, type, buf)`
//   - `FUN_1000a2f8`: dumps `InfoScrap()->scrapHandle` raw bytes to temp file
//   - `FUN_1000aba0`: idle-state dispatcher (`0xFF` noop, `0xFE` pushStart -> `FUN_1000aa6c`,
//     `0xFB` pullStart -> `FUN_1000ab38`)
//   - `FUN_1000add4`: push-receive dispatcher (`0xFD` pushChunk -> `FUN_1000ac70`,
//     `0xFC` pushEnd -> `FUN_1000ad14` -> `FUN_1000a6c8`)
//   - `FUN_1000a75c` / `FUN_1000a8c8`: pull sender (`prepStatus:i16`, `0xFA` header, client
//     `acceptStatus:i16`, `0xF9` chunks up to `0x400` B, `0xF8` end + `finalStatus:i16`)
// - Client drop-in: `ScreenShare_Client_DropIn.pef`:
//   - `FUN_100235ec`: negotiates clipboard service version `== 2`
//   - `FUN_10022f88`, `FUN_10023150`, `FUN_10023244`, `FUN_10023310`: identical Scrap buffer helpers
//   - `FUN_10023f30`, `FUN_10024050`, `FUN_1002410c`: pull receiver (`0xFA`, `0xF9`, `0xF8`)

public import Foundation
public import AppleTalkCore
public import Utilities

// MARK: - Service 4 Wire Opcodes

/// Wire opcodes for Timbuktu Pro Service 4 (`clipboard`, service version 2).
///
/// Verified in `pef_2_Host.ScreenSharingHost.ppc.pef` (`FUN_1000aba0`, `FUN_1000add4`,
/// `FUN_1000a75c`, `FUN_1000a8c8`) and `ScreenShare_Client_DropIn.pef` (`FUN_10023f30..0x1002410c`).
public enum TimbuktuClipboardOpcode: UInt8, Sendable, Equatable {
    /// Host → Client: End of clipboard pull (`[0xF8][finalStatus: Int16 BE]`).
    case pullEnd = 0xF8
    /// Host → Client: Scrap buffer data chunk (`[0xF9][length: UInt16 BE][data]`, max `0x400` B).
    case pullChunk = 0xF9
    /// Host → Client: Pull size header (`[0xFA][maxFlavorSize: UInt32 BE][totalScrapSize: UInt32 BE]`).
    case pullHeader = 0xFA
    /// Client → Host: Request host clipboard (`[0xFB]`).
    case pullStart = 0xFB
    /// Client → Host: End of clipboard push (`[0xFC][abortFlag: UInt8]`; `0` = commit, non-zero = abort).
    case pushEnd = 0xFC
    /// Client → Host: Scrap buffer data chunk (`[0xFD][length: UInt16 BE][data]`, max `0x400` B).
    case pushChunk = 0xFD
    /// Client → Host: Begin clipboard push (`[0xFE][allocSize: UInt32 BE]`).
    case pushStart = 0xFE
    /// Client → Host: Keepalive / no-op (`[0xFF]`).
    case noop = 0xFF
}

// MARK: - Service 4 Wire Codec

/// Pure-Swift binary codec for Timbuktu Pro Service 4 (`clipboard`, version 2) stream frames.
public enum TimbuktuClipboardWire {
    /// Maximum safety bound for a pulled clipboard buffer (32 MiB).
    public static let maxClipboardBytes: Int = 32 * 1024 * 1024

    /// Encodes Client → Host `pushStart` (`[0xFE][allocSize: UInt32 BE]`, 5 bytes).
    ///
    /// Verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000aa6c` and `0x1000a6c8`: the host
    /// uses `allocSize` both to preallocate its temporary file (`FUN_10009d84`) and to size the
    /// `TempNewHandle` flavor-read buffer (`FUN_1000a22c`), so passing `max(totalScrapBytes, maxFlavorBytes)`
    /// (i.e. `totalScrapBytes`) satisfies both allocations safely.
    public static func encodePushStart(allocBytes: UInt32) -> Data {
        var buf = [UInt8](repeating: 0, count: 5)
        buf[0] = TimbuktuClipboardOpcode.pushStart.rawValue
        TimbuktuWire.writeU32BE(allocBytes, into: &buf, at: 1)
        return Data(buf)
    }

    /// Encodes Client → Host `pushChunk` (`[0xFD][length: UInt16 BE][payload]`).
    ///
    /// Verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000ac70`: host rejects lengths `>= 0x404`;
    /// Timbuktu always sends chunks of `<= 0x400` (1024) bytes.
    public static func encodePushChunk(_ payload: Data) throws -> Data {
        guard payload.count <= TimbuktuConstants.clipboardMaxChunkSize else {
            throw TimbuktuError.malformedPacket(
                "Clipboard push chunk size \(payload.count) exceeds \(TimbuktuConstants.clipboardMaxChunkSize)"
            )
        }
        var buf = [UInt8]()
        buf.reserveCapacity(3 + payload.count)
        buf.append(TimbuktuClipboardOpcode.pushChunk.rawValue)
        buf.append(UInt8((payload.count >> 8) & 0xFF))
        buf.append(UInt8(payload.count & 0xFF))
        buf.append(contentsOf: payload)
        return Data(buf)
    }

    /// Encodes Client → Host `pushEnd` (`[0xFC][abortFlag: UInt8]`, 2 bytes).
    ///
    /// Verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000ad14`: `abortFlag == 0` commits
    /// the received Scrap buffer via `ZeroScrap()` + `PutScrap()` and sends a 2-byte final `Int16`
    /// status; any non-zero byte cancels and cleans up without a status reply.
    public static func encodePushEnd(abort: Bool = false) -> Data {
        Data([TimbuktuClipboardOpcode.pushEnd.rawValue, abort ? 0x01 : 0x00])
    }

    /// Encodes Client → Host `pullStart` (`[0xFB]`, 1 byte; `FUN_1000aba0` -> `FUN_1000ab38`).
    public static func encodePullStart() -> Data {
        Data([TimbuktuClipboardOpcode.pullStart.rawValue])
    }

    /// Encodes Host → Client `pullHeader` (`[0xFA][maxFlavorBytes: UInt32 BE][totalScrapBytes: UInt32 BE]`,
    /// 9 bytes; `FUN_1000a75c` -> `FUN_1000a5d8(0xFA, ...)` / `FUN_10023f30`).
    public static func encodePullHeader(maxFlavorBytes: UInt32, totalScrapBytes: UInt32) -> Data {
        var buf = [UInt8](repeating: 0, count: 9)
        buf[0] = TimbuktuClipboardOpcode.pullHeader.rawValue
        TimbuktuWire.writeU32BE(maxFlavorBytes, into: &buf, at: 1)
        TimbuktuWire.writeU32BE(totalScrapBytes, into: &buf, at: 5)
        return Data(buf)
    }

    /// Encodes Host → Client `pullChunk` (`[0xF9][length: UInt16 BE][payload]`; `FUN_1000a8c8`).
    public static func encodePullChunk(_ payload: Data) throws -> Data {
        guard payload.count <= TimbuktuConstants.clipboardMaxChunkSize else {
            throw TimbuktuError.malformedPacket(
                "Clipboard pull chunk size \(payload.count) exceeds \(TimbuktuConstants.clipboardMaxChunkSize)"
            )
        }
        var buf = [UInt8]()
        buf.reserveCapacity(3 + payload.count)
        buf.append(TimbuktuClipboardOpcode.pullChunk.rawValue)
        buf.append(UInt8((payload.count >> 8) & 0xFF))
        buf.append(UInt8(payload.count & 0xFF))
        buf.append(contentsOf: payload)
        return Data(buf)
    }

    /// Encodes Host → Client `pullEnd` (`[0xF8][status: Int16 BE]`, 3 bytes; `FUN_1000a8c8` / `FUN_1002410c`).
    public static func encodePullEnd(status: Int16 = 0) -> Data {
        var buf = [UInt8](repeating: 0, count: 3)
        buf[0] = TimbuktuClipboardOpcode.pullEnd.rawValue
        TimbuktuWire.writeI16BE(status, into: &buf, at: 1)
        return Data(buf)
    }

    /// Encodes a 2-byte big-endian `Int16` status acknowledgement (`0` = noErr).
    public static func encodeStatus(_ status: Int16) -> Data {
        var buf = [UInt8](repeating: 0, count: 2)
        TimbuktuWire.writeI16BE(status, into: &buf, at: 0)
        return Data(buf)
    }

    /// Decodes a 2-byte big-endian `Int16` status acknowledgement.
    public static func decodeStatus(_ data: Data) throws -> Int16 {
        guard data.count >= 2 else {
            throw TimbuktuError.malformedPacket("Clipboard status reply truncated (\(data.count) B)")
        }
        return TimbuktuWire.readI16BE(data, at: 0)
    }

    /// Decodes a 9-byte `pullHeader` (`0xFA`) message into `(maxFlavorBytes, totalScrapBytes)`.
    public static func decodePullHeader(_ data: Data) throws -> (maxFlavorBytes: UInt32, totalScrapBytes: UInt32) {
        guard data.count >= 9 else {
            throw TimbuktuError.malformedPacket("Clipboard pull header truncated (\(data.count) B)")
        }
        guard data[data.startIndex] == TimbuktuClipboardOpcode.pullHeader.rawValue else {
            throw TimbuktuError.malformedPacket(
                "Expected clipboard pull header 0xFA, got 0x\(String(data[data.startIndex], radix: 16))"
            )
        }
        let maxFlavor = TimbuktuWire.readU32BE(data, at: 1)
        let totalBytes = TimbuktuWire.readU32BE(data, at: 5)
        return (maxFlavor, totalBytes)
    }
}

// MARK: - TimbuktuClient Clipboard Exchange (Service 4)

extension TimbuktuClient {
    /// Pulls the remote Classic Mac's Scrap Manager clipboard over Timbuktu Pro Service 4
    /// (`clipboard`, version 2) and decodes `'TEXT'` (MacRoman/CR → UTF-8/LF) and `'PICT'`
    /// (QuickDraw PICT → PNG) automatically.
    ///
    /// Wire sequence verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000aba0..0x1000a8c8`
    /// and `ScreenShare_Client_DropIn.pef @ 0x10023f30..0x1002410c`:
    /// 1. Establish Service 4 (`clipboard`, `maxServiceVersion = 2`) stream.
    /// 2. Client sends `0xFB` (`pullStart`).
    /// 3. Host dumps Scrap Manager and sends `prepStatus: Int16 BE`.
    /// 4. Host sends `0xFA` + `maxFlavorBytes: UInt32 BE` + `totalScrapBytes: UInt32 BE`.
    /// 5. Client replies `0x0000` (`acceptStatus`) — or error code to abort if size exceeds safety cap.
    /// 6. Host streams zero or more `0xF9` + `len: UInt16 BE` + `bytes` chunks (`len <= 0x400`).
    /// 7. Host sends `0xF8` + `finalStatus: Int16 BE` (`0` = complete).
    public static func pullClipboard(
        provider: any TimbuktuTransportProvider,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws -> MacClipboardContent {
        let (_, _, stream) = try await establishServiceStream(
            provider: provider,
            service: .clipboard,
            maxServiceVersion: TimbuktuConstants.maxClipboardVersion,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            clientPlatform: .macintosh,
            timeout: timeout
        )
        return try await withCleanup({ await stream.close() }) {
            // Step 1: Request host clipboard (0xFB).
            try await stream.send(TimbuktuClipboardWire.encodePullStart())

            // Step 2: Host preparation status (Int16 BE).
            let prepRaw = try await readExact(from: stream, count: 2, timeout: timeout)
            let prepStatus = try TimbuktuClipboardWire.decodeStatus(prepRaw)
            guard prepStatus == 0 else {
                throw TimbuktuError.hostError(code: prepStatus, message: "Timbuktu clipboard pull failed (OSStatus \(prepStatus))")
            }

            // Step 3: Pull header (0xFA + maxFlavorSize + totalScrapSize).
            let headerRaw = try await readExact(from: stream, count: 9, timeout: timeout)
            let (_, totalScrapBytes) = try TimbuktuClipboardWire.decodePullHeader(headerRaw)

            // Compare in UInt64 space so wire values >= 0x8000_0000 never trap `Int(UInt32)` on 32-bit WASI.
            if UInt64(totalScrapBytes) > UInt64(TimbuktuClipboardWire.maxClipboardBytes) {
                // Decline oversized transfer cleanly per FUN_10023f30 (non-zero Int16 cancels host send).
                try? await stream.send(TimbuktuClipboardWire.encodeStatus(-108)) // memFullErr
                throw TimbuktuError.malformedPacket(
                    "Remote clipboard size \(totalScrapBytes) bytes exceeds \(TimbuktuClipboardWire.maxClipboardBytes)-byte limit"
                )
            }

            // Step 4: Acknowledge header ready to receive chunks (Int16 BE = 0).
            try await stream.send(TimbuktuClipboardWire.encodeStatus(0))

            // Step 5: Receive 0xF9 data chunks until 0xF8 pullEnd.
            var scrapData = Data()
            scrapData.reserveCapacity(Int(totalScrapBytes))

            while true {
                let opRaw = try await readExact(from: stream, count: 1, timeout: timeout)
                let op = opRaw[opRaw.startIndex]

                if op == TimbuktuClipboardOpcode.pullChunk.rawValue {
                    let lenRaw = try await readExact(from: stream, count: 2, timeout: timeout)
                    let chunkLen = Int(TimbuktuWire.readU16BE(lenRaw, at: 0))
                    // FUN_10024050 rejects chunk lengths >= 0x404.
                    guard chunkLen < 0x404 else {
                        throw TimbuktuError.malformedPacket("Timbuktu clipboard pull chunk length \(chunkLen) >= 0x404")
                    }
                    guard scrapData.count + chunkLen <= TimbuktuClipboardWire.maxClipboardBytes else {
                        throw TimbuktuError.malformedPacket("Timbuktu clipboard pull exceeded safety limit")
                    }
                    if chunkLen > 0 {
                        let chunk = try await readExact(from: stream, count: chunkLen, timeout: timeout)
                        scrapData.append(chunk)
                    }
                } else if op == TimbuktuClipboardOpcode.pullEnd.rawValue {
                    let endRaw = try await readExact(from: stream, count: 2, timeout: timeout)
                    let finalStatus = try TimbuktuClipboardWire.decodeStatus(endRaw)
                    guard finalStatus == 0 else {
                        throw TimbuktuError.hostError(
                            code: finalStatus,
                            message: "Timbuktu clipboard pull aborted by host (OSStatus \(finalStatus))"
                        )
                    }
                    break
                } else {
                    throw TimbuktuError.malformedPacket(
                        "Unexpected Timbuktu clipboard pull opcode 0x\(String(op, radix: 16))"
                    )
                }
            }

            let flavors = try MacClipboardCodec.decodeScrapBuffer(scrapData)
            return MacClipboardCodec.content(fromScrapFlavors: flavors)
        }
    }

    /// Pushes host clipboard content (`UTF-8` text and/or `PNG` image, or raw Scrap flavors)
    /// to a remote Classic Mac over Timbuktu Pro Service 4 (`clipboard`, version 2).
    ///
    /// Wire sequence verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000aba0..0x1000add4`:
    /// 1. Convert `content` to Classic Mac Scrap Manager flavors (`'TEXT'` MacRoman/CR, `'PICT'` v2)
    ///    and serialize the even-aligned Scrap buffer.
    /// 2. Establish Service 4 (`clipboard`, `maxServiceVersion = 2`) stream.
    /// 3. Client sends `0xFE` + `allocSize: UInt32 BE`.
    /// 4. Host replies `acceptStatus: Int16 BE` (`0` = ready).
    /// 5. Client streams `0xFD` + `len: UInt16 BE` + `bytes` chunks (`<= 1024` B each).
    /// 6. Client sends `0xFC` + `0x00` (`commit`).
    /// 7. Host loads flavors into Scrap Manager (`ZeroScrap` + `PutScrap`) and replies `finalStatus: Int16 BE`.
    public static func pushClipboard(
        _ content: MacClipboardContent,
        provider: any TimbuktuTransportProvider,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws {
        let flavors = try MacClipboardCodec.scrapFlavors(from: content)
        let (scrapData, maxFlavorBytes) = MacClipboardCodec.encodeScrapBuffer(flavors)
        let allocSize = max(UInt32(scrapData.count), maxFlavorBytes)

        let (_, _, stream) = try await establishServiceStream(
            provider: provider,
            service: .clipboard,
            maxServiceVersion: TimbuktuConstants.maxClipboardVersion,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            clientPlatform: .macintosh,
            timeout: timeout
        )
        try await withCleanup({ await stream.close() }) {
            // Step 1: Announce push size (0xFE + UInt32 BE).
            try await stream.send(TimbuktuClipboardWire.encodePushStart(allocBytes: allocSize))

            // Step 2: Host allocation status (Int16 BE).
            let startRaw = try await readExact(from: stream, count: 2, timeout: timeout)
            let startStatus = try TimbuktuClipboardWire.decodeStatus(startRaw)
            guard startStatus == 0 else {
                throw TimbuktuError.hostError(
                    code: startStatus,
                    message: "Timbuktu host rejected clipboard push (OSStatus \(startStatus))"
                )
            }

            // Step 3: Stream Scrap Manager bytes in <= 1024-byte 0xFD chunks.
            var offset = scrapData.startIndex
            while offset < scrapData.endIndex {
                let end = min(offset + TimbuktuConstants.clipboardMaxChunkSize, scrapData.endIndex)
                let chunk = Data(scrapData[offset..<end])
                let packet = try TimbuktuClipboardWire.encodePushChunk(chunk)
                try await stream.send(packet)
                offset = end
            }

            // Step 4: Commit push (0xFC + 0x00) and await host PutScrap status.
            try await stream.send(TimbuktuClipboardWire.encodePushEnd(abort: false))
            let endRaw = try await readExact(from: stream, count: 2, timeout: timeout)
            let endStatus = try TimbuktuClipboardWire.decodeStatus(endRaw)
            guard endStatus == 0 else {
                throw TimbuktuError.hostError(
                    code: endStatus,
                    message: "Timbuktu host failed to commit clipboard (OSStatus \(endStatus))"
                )
            }
        }
    }

    /// Pulls the remote Classic Mac's clipboard over AppleTalk (`TimbuktuClient` Service 4).
    public static func pullClipboard(
        address: AppleTalkAddress,
        using node: AppleTalkNode,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws -> MacClipboardContent {
        let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: address)
        return try await pullClipboard(
            provider: provider,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            timeout: timeout
        )
    }

    /// Pushes host clipboard content to a remote Classic Mac over AppleTalk (`TimbuktuClient` Service 4).
    public static func pushClipboard(
        _ content: MacClipboardContent,
        address: AppleTalkAddress,
        using node: AppleTalkNode,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws {
        let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: address)
        try await pushClipboard(
            content,
            provider: provider,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            timeout: timeout
        )
    }

    #if !os(WASI)
    /// Pulls the remote Classic Mac's clipboard over TCP/IP (UDP 407 + dynamic TCP stream).
    public static func pullClipboardTCP(
        host: String,
        udpPort: UInt16 = TimbuktuConstants.defaultUDPPort,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws -> MacClipboardContent {
        let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: udpPort)
        return try await pullClipboard(
            provider: provider,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            timeout: timeout
        )
    }

    /// Pushes host clipboard content to a remote Classic Mac over TCP/IP (UDP 407 + dynamic TCP stream).
    public static func pushClipboardTCP(
        _ content: MacClipboardContent,
        host: String,
        udpPort: UInt16 = TimbuktuConstants.defaultUDPPort,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(15)
    ) async throws {
        let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: udpPort)
        try await pushClipboard(
            content,
            provider: provider,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            timeout: timeout
        )
    }
    #endif
}
