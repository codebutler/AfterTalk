// ANAWire+Screen.swift
// AppleNetworkAssistant
//
// Screen sharing wire format: control (`0x23`), data (`0x03`) and acknowledgements (`0x05`).
// Sources and binary offsets: see `ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import Foundation

// MARK: - QuickDraw Geometry (`Rect`, `Point`)

/// Classic QuickDraw `Rect` (`top, left, bottom, right` as 4 × `Int16` BE;
/// *Inside Macintosh: Imaging with QuickDraw*, Ch. 2).
///
/// NOTE: QuickDraw `Rect` and `Point` place vertical (`top`/`v`) BEFORE horizontal (`left`/`h`)!
public struct ANAQuickDrawRect: Sendable, Equatable, Hashable {
    public let top: Int16
    public let left: Int16
    public let bottom: Int16
    public let right: Int16

    public init(top: Int16, left: Int16, bottom: Int16, right: Int16) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.top = Int16(clamping: y)
        self.left = Int16(clamping: x)
        self.bottom = Int16(clamping: y + height)
        self.right = Int16(clamping: x + width)
    }

    public var width: Int { max(0, Int(right) - Int(left)) }
    public var height: Int { max(0, Int(bottom) - Int(top)) }
}

/// Classic QuickDraw `Point` (`v, h` as 2 × `Int16` BE; *Inside Macintosh: Imaging with QuickDraw*, Ch. 2).
public struct ANAQuickDrawPoint: Sendable, Equatable, Hashable {
    /// Vertical coordinate (`Y`, first on the wire!).
    public let v: Int16
    /// Horizontal coordinate (`X`, second on the wire!).
    public let h: Int16

    public init(v: Int16, h: Int16) {
        self.v = v
        self.h = h
    }

    public init(x: Int16, y: Int16) {
        self.v = y
        self.h = x
    }

    public static let hidden = ANAQuickDrawPoint(v: 0, h: ANAConstants.hiddenCursorSentinel)
}

// MARK: - Screen Sharing Control (`0x23`, 542 Bytes)

/// What a screen sharing packet asks for, such as start or stop.
///
/// It is at `+14..+15` of opcode `0x23` (`ARD Agent` `Handler_0x23 @ 0x00012550`, `Remote Desktop`
/// `FUN_0001a230`, `FUN_0001ae30`).
public enum ANAScreenShareSubcommand: UInt16, Sendable, Equatable {
    /// Start Observe / Control session (`sub = 1`).
    case startObserveControl = 1
    /// Admin stops Observe / Control (`sub = 3`).
    case stopSession = 3
    /// Start Share Admin Screen to Client (`sub = 4`).
    case startShareScreen = 4
    /// Agent→Observer stop or Admin→Sharer stop (`sub = 6`).
    case remoteStop = 6
    /// Observer→Agent leave (`sub = 7`).
    case observerLeave = 7
    /// Query display bounds, color depth, lock/busy state, and active viewers (`sub = 9`).
    case queryDisplay = 9
    /// Request dirty rectangle refresh (`sub = 0x0C`).
    case requestDirtyRect = 0x000C
    /// Viewer list update (`sub = 0x0D`).
    case viewerList = 0x000D
}

/// Control mode byte at offset `+16` of `0x23 sub = 1` (`FUN_0001ae30 @ 0x0001ae30`).
public enum ANAScreenControlMode: UInt8, Sendable, Equatable {
    /// Read-only observation (`0`).
    case observe = 0
    /// Interactive control sharing mouse/keyboard with local user (`1`).
    case controlShared = 1
    /// Interactive control inhibiting local input / curtain (`2`).
    case controlLocked = 2
}

/// Starts, changes or ends screen sharing (opcode `0x23`, 542 bytes).
///
/// From `ARD Agent` `Handler_0x23 @ 0x00012550` and `Remote Desktop` `FUN_0001a230`, `FUN_0001ae30`.
public struct ANAScreenShareControl: Sendable, Equatable {
    /// Peer address at `+0..+9`.
    public var peerAddress: ANANetAddress
    /// Session identifier at `+10..+11` (e.g. `0x0032` = 50).
    public var sessionID: UInt16
    /// Client index / window flags at `+12..+13`.
    public var clientIndex: UInt16
    /// Subcommand (`+14..+15`) or current screen-share state in `sub=9` reply (`0`=idle, `1`=observing, `4`=sharing).
    public var subcommandRaw: UInt16
    /// Control mode byte at `+16` (`0`=observe, `1`=control, `2`=control+curtain).
    public var controlMode: ANAScreenControlMode
    /// Local admin running / busy flag at `+17` (non-zero in `sub=9` reply aborts observe).
    public var isBusy: Bool
    /// Initial cursor position at `+18..+21` (`Point(v, h)`).
    public var cursorPoint: ANAQuickDrawPoint
    /// Scale to thumbnail flag at `+22` (`0`=full-res, `1`=320×240 multi-observe).
    public var scaleToThumbnail: Bool
    /// Tile protocol / set-bounds flag at `+23` (`1` = use 32×32 tile protocol & apply bounds).
    public var useTileProtocol: Bool
    /// Fast / Ethernet flag at `+24`.
    public var fastNetwork: Bool
    /// Compression / color flag at `+25`.
    public var compressionFlag: Bool
    /// Hide local cursor / scale flag at `+26`.
    public var hideLocalCursor: Bool
    /// Display or dirty QuickDraw `Rect` (`top, left, bottom, right`) at `+28..+35`.
    public var bounds: ANAQuickDrawRect
    /// Display color depth at `+36..+37` (ARD 1.2 normalizes 8/16/32-bit OS X displays to `16`).
    public var colorDepth: UInt16
    /// Color device flag (`gdFlags & 1`) at `+38..+39`.
    public var isColor: Bool
    /// Active observer/viewer addresses (`+40..+41` count, `+42..+541` up to 50 × 10-byte `ANANetAddress`).
    public var observers: [ANANetAddress]

    public init(
        peerAddress: ANANetAddress = .empty,
        sessionID: UInt16 = 0x0032,
        clientIndex: UInt16 = 0,
        subcommandRaw: UInt16,
        controlMode: ANAScreenControlMode = .observe,
        isBusy: Bool = false,
        cursorPoint: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0),
        scaleToThumbnail: Bool = false,
        useTileProtocol: Bool = true,
        fastNetwork: Bool = true,
        compressionFlag: Bool = true,
        hideLocalCursor: Bool = false,
        bounds: ANAQuickDrawRect = ANAQuickDrawRect(top: 0, left: 0, bottom: 0, right: 0),
        colorDepth: UInt16 = 16,
        isColor: Bool = true,
        observers: [ANANetAddress] = []
    ) {
        self.peerAddress = peerAddress
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.subcommandRaw = subcommandRaw
        self.controlMode = controlMode
        self.isBusy = isBusy
        self.cursorPoint = cursorPoint
        self.scaleToThumbnail = scaleToThumbnail
        self.useTileProtocol = useTileProtocol
        self.fastNetwork = fastNetwork
        self.compressionFlag = compressionFlag
        self.hideLocalCursor = hideLocalCursor
        self.bounds = bounds
        self.colorDepth = colorDepth
        self.isColor = isColor
        self.observers = observers
    }

    /// Convenience factory for `0x23 sub = 9` (Query Display Info).
    public static func queryDisplay() -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: 0,
            subcommandRaw: ANAScreenShareSubcommand.queryDisplay.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }

    /// Convenience factory for `0x23 sub = 1` (Start Observe or Control).
    ///
    /// Byte semantics verified in `Remote Desktop` `FUN_0001ae30`, `ARD Agent` `FUN_0000c61c`,
    /// and Classic `Remote Desktop Startup` `PROC_501.bin` `FUN_100054a8`:
    /// - `+22` (`scaleToThumbnail`): `0` = full-resolution capture (`PROC_501.bin` `FUN_10004fbc`
    ///   32×32 tiles), `1` = scaled multi-observe thumbnail (`sub=2/3` RLE scanlines).
    /// - `+23` (`useTileProtocol` / `initBoundsFlag`): must be `1` so the agent copies `+28..+35`
    ///   capture bounds and `+22` (`scaleToThumbnail`) into the capture context (`iVar4 + 0x24 = 1`).
    /// - `+24` (`fastNetwork`): `1` for Ethernet/UDP (`useTileProtocol`), `0` for slower/DDP links.
    /// - `+25` (`compressionFlag` / `monochrome1BitFlag`): **must be `0` for color** — `PROC_501.bin`
    ///   `FUN_100054a8` reads `+25` (`*(char *)(in_r7 + 0xaf20)`) as a 1-bit B&W Floyd-Steinberg
    ///   dither override (`FUN_10008398`, `{0x0000, 0xFFFF}`)!
    /// - `+26` (`hideLocalCursor`): hide the workstation's local cursor while in Control mode.
    public static func start(
        sessionID: UInt16 = 0x0032,
        controlMode: ANAScreenControlMode = .observe,
        bounds: ANAQuickDrawRect,
        useTileProtocol: Bool = true,
        scaleToThumbnail: Bool = false,
        observerAddress: ANANetAddress = .empty
    ) -> ANAScreenShareControl {
        // Round capture width/height up to 32-pixel tile multiples per `FUN_0001ae30`.
        let roundedW = ((bounds.width + 31) / 32) * 32
        let roundedH = ((bounds.height + 31) / 32) * 32
        let aligned = ANAQuickDrawRect(
            top: bounds.top,
            left: bounds.left,
            bottom: Int16(clamping: Int(bounds.top) + roundedH),
            right: Int16(clamping: Int(bounds.left) + roundedW)
        )
        return ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.startObserveControl.rawValue,
            controlMode: controlMode,
            scaleToThumbnail: scaleToThumbnail,
            useTileProtocol: true,
            fastNetwork: useTileProtocol,
            compressionFlag: false,
            hideLocalCursor: controlMode != .observe,
            bounds: aligned,
            colorDepth: useTileProtocol ? 16 : 0,
            isColor: true,
            observers: [observerAddress]
        )
    }

    /// Convenience factory for `0x23 sub = 3` (Stop Observe / Control).
    public static func stop(sessionID: UInt16) -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.stopSession.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }

    /// Convenience factory for `0x23 sub = 0x0C` (Request Dirty Rect Refresh).
    public static func requestDirtyRect(sessionID: UInt16, rect: ANAQuickDrawRect) -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.requestDirtyRect.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            bounds: rect,
            colorDepth: 0,
            isColor: false
        )
    }
}

// MARK: - Screen Data Stream (`0x03`) & Selective-Repeat ARQ (`0x05`)

/// Authentic opcode `0x03` Screen Sharing Data Packet (`Handler_0x03 @ 0x00020b20`,
/// `PROC_501.bin @ 0x10002004`, `Remote Desktop @ 0x00003244`).
public enum ANAScreenPacket: Sendable, Equatable {
    /// Modern 32×32 adaptive-palette RGB555 tile packet (`sub = 0x0D` initial / `0x0E` retransmit,
    /// `28` B header + up to `1400` B tile stream; `PROC_501.bin` `FUN_10005df4` & `FUN_10007164`).
    ///
    /// Cross-packet tile splitting header fields (`FUN_10007164 @ 0x10007164`):
    /// - `+0x16..+0x17`: `tileDataLength` (`tileData.count`, `<= 1400`).
    /// - `+0x18..+0x19`: `splitContinueBytes` — number of leading bytes in `tileData` completing a
    ///   split tile that started in the preceding in-order packet (`0` if starting on a tile boundary).
    /// - `+0x1A..+0x1B`: `splitTailOffset` — `0` if `tileData` ends on a tile boundary, `> 0` for the
    ///   byte offset in `tileData` where a split tile begins, or `-1` (`0xFFFF`) when the entire
    ///   `1400`-byte `tileData` is the first fragment of a single oversized (`> 1400` B) tile.
    case tileStream(
        subType: UInt16,
        sessionID: UInt16,
        packetSeq: UInt32,
        cursor: ANAQuickDrawPoint,
        tileData: Data,
        splitContinueBytes: UInt16 = 0,
        splitTailOffset: Int16 = 0
    )
    /// Classic ANA 3.x/4.0 scanline rectangle update (`sub = 2` or `3`, `34` B header + pixel bytes).
    case legacyRect(
        subType: UInt16,
        sessionID: UInt16,
        chunkIndex: UInt16,
        isLargeMTU: Bool,
        frameSeq: UInt32,
        packetIndex: UInt16,
        lastPacketIndex: UInt16,
        rect: ANAQuickDrawRect,
        rowBytes: UInt16,
        endOfFrame: Bool,
        depthShift: UInt8,
        cursor: ANAQuickDrawPoint,
        pixelData: Data
    )
    /// End-of-update / legacy flush probe (`sub = 4`, `16` B).
    case flush(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16)
    /// Dynamic CLUT palette & bit-depth change (`sub = 5`; 8-bit splits across chunk 0 = 512 B & chunk 1 = 256 B).
    case clutUpdate(
        sessionID: UInt16,
        frameSeq: UInt32,
        chunkIndex: UInt16,
        lastChunkIndex: UInt16,
        depth: UInt16,
        isColor: Bool,
        ctSeed: UInt32,
        rgbBytes: Data
    )
    /// Screen-share keepalive (`sub = 8`, `16` B).
    case keepalive(sessionID: UInt16)
    /// 1-bit monochrome Classic Mac `Cursor` (`sub = 0x0B`: 32 B data + 32 B mask + 4 B hotSpot).
    case monoCursor(
        sessionID: UInt16,
        seq: UInt32,
        position: ANAQuickDrawPoint,
        visible: Bool,
        action: UInt8,
        cursor68Bytes: Data
    )
    /// Color cursor (`sub = 0x0C`).
    case colorCursor(
        sessionID: UInt16,
        seq: UInt32,
        position: ANAQuickDrawPoint,
        visible: Bool,
        action: UInt8,
        width: UInt8,
        height: UInt8,
        payload: Data
    )
    /// ARQ sync probe (`sub = 0x0F`, `16` B; forces immediate `0x05` ACK/NACK).
    case arqProbe(sessionID: UInt16, clientIndex: UInt16, latestSeq: UInt32)
    /// Stream stop (`sub = 0x10`, `16` B).
    case stop(sessionID: UInt16)
}

/// Authentic opcode `0x05` 32-Packet Sliding-Window Selective-Repeat ARQ status (`+16..+17` `UInt16` BE;
/// `ARD Agent` `FUN_00035ea0`, `FUN_0003d89c`).
public enum ANAARQStatus: UInt16, Sendable, Equatable {
    /// Cumulative ACK up to `seq` (`0x0010`).
    case ack = 0x0010
    /// Wait / hold (`0x0011`).
    case wait = 0x0011
    /// Selective NACK with 32-bit `missingBitmask` (`0x0012`: bit `d` = `1 << d` marks `seq - d` missing).
    case nack = 0x0012
    /// Error / abort (`0x0020`).
    case error = 0x0020
    /// Throttle / backpressure (`0x0040`).
    case throttle = 0x0040
    /// Resync window (`0x0050`).
    case resync = 0x0050
}

/// Authentic opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`;
/// verified in `ARD Agent` `FUN_00035ea0`, `FUN_00006fb4`, `FUN_0003d89c`).
///
/// Exact byte offsets:
/// - `+0..+1`: `0x0000`
/// - `+2..+3`: `sessionID` (`UInt16` BE)
/// - `+4..+5`: `backpressureFlag` (`UInt16` BE; `1` if queue lag > 50, else `0`)
/// - `+6..+7`: `clientIndex` (`UInt16` BE)
/// - `+8..+11`: `seq` (`UInt32` BE: ACK = `lastInOrderSeq`, NACK = window top `min(recvSeq, lastInOrderSeq + 32)`)
/// - `+12..+13`: `lastPacketIdx` (`UInt16` BE, `0` in tile mode)
/// - `+14..+15`: `0x0000`
/// - `+16..+17`: `status` (`ANAARQStatus`, `UInt16` BE)
/// - `+18..+21`: `missingBitmask` (`UInt32` BE: bit `d` = `1 << d` represents packet `seq - d` for `0 <= d <= 31`)
public struct ANAARQPacket: Sendable, Equatable {
    public let sessionID: UInt16
    public let backpressure: Bool
    public let clientIndex: UInt16
    public let sequence: UInt32
    public let lastPacketIndex: UInt16
    public let status: ANAARQStatus
    public let missingBitmask: UInt32

    public init(
        sessionID: UInt16,
        backpressure: Bool = false,
        clientIndex: UInt16 = 0,
        sequence: UInt32,
        lastPacketIndex: UInt16 = 0,
        status: ANAARQStatus,
        missingBitmask: UInt32 = 0
    ) {
        self.sessionID = sessionID
        self.backpressure = backpressure
        self.clientIndex = clientIndex
        self.sequence = sequence
        self.lastPacketIndex = lastPacketIndex
        self.status = status
        self.missingBitmask = missingBitmask
    }

    /// Return the exact list of missing packet sequence numbers encoded in `missingBitmask`
    /// (`bit d` = `1 << d` corresponds to `sequence - d` per `FUN_00035ea0` & `FUN_0003d89c`).
    public var missingSequences: [UInt32] {
        guard status == .nack, missingBitmask != 0 else { return [] }
        var missing: [UInt32] = []
        for d in UInt32(0)..<32 {
            if (missingBitmask & (1 << d)) != 0, sequence >= d {
                missing.append(sequence - d)
            }
        }
        return missing.sorted()
    }
}

// MARK: - Codec

extension ANAWireCodec {

    // MARK: - Screen Sharing Control (`0x23`), Data (`0x03`), ARQ (`0x05`) & Input (`0x20`)

    /// Encode opcode `0x23` Screen Sharing Control (`542` bytes = `0x21E`;
    /// `ARD Agent` `Handler_0x23 @ 0x00012550`, `Remote Desktop` `FUN_0001ae30`).
    public static func encodeScreenControl(_ ctrl: ANAScreenShareControl) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.screenControlPacketSize)
        out.replaceSubrange(0..<10, with: ctrl.peerAddress.encode())
        writeBE16(&out, at: 10, ctrl.sessionID)
        writeBE16(&out, at: 12, ctrl.clientIndex)
        writeBE16(&out, at: 14, ctrl.subcommandRaw)
        out[16] = ctrl.controlMode.rawValue
        out[17] = ctrl.isBusy ? 1 : 0
        writeBE16(&out, at: 18, UInt16(bitPattern: ctrl.cursorPoint.v))
        writeBE16(&out, at: 20, UInt16(bitPattern: ctrl.cursorPoint.h))
        out[22] = ctrl.scaleToThumbnail ? 1 : 0
        out[23] = ctrl.useTileProtocol ? 1 : 0
        out[24] = ctrl.fastNetwork ? 1 : 0
        out[25] = ctrl.compressionFlag ? 1 : 0
        out[26] = ctrl.hideLocalCursor ? 1 : 0
        writeBE16(&out, at: 28, UInt16(bitPattern: ctrl.bounds.top))
        writeBE16(&out, at: 30, UInt16(bitPattern: ctrl.bounds.left))
        writeBE16(&out, at: 32, UInt16(bitPattern: ctrl.bounds.bottom))
        writeBE16(&out, at: 34, UInt16(bitPattern: ctrl.bounds.right))
        writeBE16(&out, at: 36, ctrl.colorDepth)
        writeBE16(&out, at: 38, ctrl.isColor ? 1 : 0)
        let cappedObservers = Array(ctrl.observers.prefix(50))
        writeBE16(&out, at: 40, UInt16(cappedObservers.count))
        for (i, obs) in cappedObservers.enumerated() {
            let off = 42 + i * 10
            out.replaceSubrange(off..<(off + 10), with: obs.encode())
        }
        return out
    }

    /// Decode opcode `0x23` Screen Sharing Control (`542` bytes = `0x21E`).
    public static func decodeScreenControl(_ payload: Data) throws -> ANAScreenShareControl {
        guard payload.count >= ANAConstants.screenControlPacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.screenControlPacketSize, available: payload.count)
        }
        let b = payload.startIndex
        let obsCount = min(50, Int(readBE16(payload, at: 40)))
        var observers: [ANANetAddress] = []
        observers.reserveCapacity(obsCount)
        for i in 0..<obsCount {
            if let addr = try? ANANetAddress.decode(from: payload, at: 42 + i * 10) {
                observers.append(addr)
            }
        }
        return ANAScreenShareControl(
            peerAddress: (try? ANANetAddress.decode(from: payload, at: 0)) ?? .empty,
            sessionID: readBE16(payload, at: 10),
            clientIndex: readBE16(payload, at: 12),
            subcommandRaw: readBE16(payload, at: 14),
            controlMode: ANAScreenControlMode(rawValue: payload[b + 16]) ?? .observe,
            isBusy: payload[b + 17] != 0,
            cursorPoint: ANAQuickDrawPoint(
                v: Int16(bitPattern: readBE16(payload, at: 18)),
                h: Int16(bitPattern: readBE16(payload, at: 20))
            ),
            scaleToThumbnail: payload[b + 22] != 0,
            useTileProtocol: payload[b + 23] != 0,
            fastNetwork: payload[b + 24] != 0,
            compressionFlag: payload[b + 25] != 0,
            hideLocalCursor: payload[b + 26] != 0,
            bounds: ANAQuickDrawRect(
                top: Int16(bitPattern: readBE16(payload, at: 28)),
                left: Int16(bitPattern: readBE16(payload, at: 30)),
                bottom: Int16(bitPattern: readBE16(payload, at: 32)),
                right: Int16(bitPattern: readBE16(payload, at: 34))
            ),
            colorDepth: readBE16(payload, at: 36),
            isColor: readBE16(payload, at: 38) != 0,
            observers: observers
        )
    }

    /// Encode opcode `0x03` Screen Sharing Data Packet (`Handler_0x03 @ 0x00020b20`,
    /// `PROC_501.bin @ 0x10002004`).
    public static func encodeScreenPacket(_ packet: ANAScreenPacket) -> Data {
        switch packet {
        case .tileStream(let subType, let sessionID, let seq, let cursor, let tileData, let splitContinueBytes, let splitTailOffset):
            // 28-byte header (`0x1C`) + tile stream records (`PROC_501.bin` `FUN_10007164 @ 0x10007164`):
            // `+0x16` = tileDataLength, `+0x18` = splitContinueBytes, `+0x1A` = splitTailOffset.
            var out = Data(repeating: 0, count: 28)
            writeBE16(&out, at: 0, subType)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 18, UInt16(bitPattern: cursor.v))
            writeBE16(&out, at: 20, UInt16(bitPattern: cursor.h))
            writeBE16(&out, at: 22, UInt16(clamping: tileData.count))
            writeBE16(&out, at: 24, splitContinueBytes)
            writeBE16(&out, at: 26, UInt16(bitPattern: splitTailOffset))
            out.append(tileData)
            return out

        case .legacyRect(
            let subType, let sessionID, let chunkIdx, let isLargeMTU,
            let frameSeq, let pktIdx, let lastPktIdx, let rect,
            let rowBytes, let endOfFrame, let depthShift, let cursor, let pixels
        ):
            // 34-byte header (`0x22`) + raw pixel bytes (`PROC_501.bin @ 0x10002004`).
            var out = Data(repeating: 0, count: 34)
            writeBE16(&out, at: 0, subType)
            writeBE16(&out, at: 2, sessionID)
            writeBE16(&out, at: 4, chunkIdx)
            writeBE16(&out, at: 6, isLargeMTU ? 0xFFFF : 0x0000)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, pktIdx)
            writeBE16(&out, at: 14, lastPktIdx)
            writeBE16(&out, at: 16, UInt16(bitPattern: rect.top))
            writeBE16(&out, at: 18, UInt16(bitPattern: rect.left))
            writeBE16(&out, at: 20, UInt16(bitPattern: rect.bottom))
            writeBE16(&out, at: 22, UInt16(bitPattern: rect.right))
            writeBE16(&out, at: 24, rowBytes)
            out[26] = endOfFrame ? 1 : 0
            out[27] = depthShift
            writeBE16(&out, at: 28, UInt16(bitPattern: cursor.v))
            writeBE16(&out, at: 30, UInt16(bitPattern: cursor.h))
            writeBE16(&out, at: 32, UInt16(clamping: pixels.count))
            out.append(pixels)
            return out

        case .flush(let sessionID, let frameSeq, let lastPktIdx):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0004)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, lastPktIdx)
            return out

        case .clutUpdate(let sessionID, let frameSeq, let chunkIdx, let lastChunkIdx, let depth, let isColor, let ctSeed, let rgbBytes):
            var out = Data(repeating: 0, count: 24)
            writeBE16(&out, at: 0, 0x0005)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, chunkIdx)
            writeBE16(&out, at: 14, lastChunkIdx)
            writeBE16(&out, at: 16, depth)
            writeBE16(&out, at: 18, isColor ? 1 : 0)
            writeBE32(&out, at: 20, ctSeed)
            out.append(rgbBytes)
            return out

        case .keepalive(let sessionID):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0008)
            writeBE16(&out, at: 2, sessionID)
            return out

        case .monoCursor(let sessionID, let seq, let pos, let visible, let action, let cursor68):
            var out = Data(repeating: 0, count: 22)
            writeBE16(&out, at: 0, 0x000B)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 16, UInt16(bitPattern: pos.v))
            writeBE16(&out, at: 18, UInt16(bitPattern: pos.h))
            out[20] = visible ? 1 : 0
            out[21] = action
            if !cursor68.isEmpty {
                out.append(cursor68.prefix(68))
            }
            return out

        case .colorCursor(let sessionID, let seq, let pos, let visible, let action, let width, let height, let body):
            var out = Data(repeating: 0, count: 26)
            writeBE16(&out, at: 0, 0x000C)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 16, UInt16(bitPattern: pos.v))
            writeBE16(&out, at: 18, UInt16(bitPattern: pos.h))
            out[20] = visible ? 1 : 0
            out[21] = action
            out[22] = height
            out[23] = width
            out.append(body)
            return out

        case .arqProbe(let sessionID, let clientIndex, let latestSeq):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x000F)
            writeBE16(&out, at: 2, sessionID)
            writeBE16(&out, at: 6, clientIndex)
            writeBE32(&out, at: 8, latestSeq)
            writeBE16(&out, at: 12, 0x002F)
            writeBE16(&out, at: 14, 0x002F)
            return out

        case .stop(let sessionID):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0010)
            writeBE16(&out, at: 2, sessionID)
            return out
        }
    }

    /// Decode opcode `0x03` Screen Sharing Data Packet.
    public static func decodeScreenPacket(_ payload: Data) throws -> ANAScreenPacket {
        guard payload.count >= 4 else {
            throw ANAWireError.truncatedData(expected: 4, available: payload.count)
        }
        let b = payload.startIndex
        let sub = readBE16(payload, at: 0)
        let sessionID = readBE16(payload, at: 2)

        switch sub {
        case 0x000D, 0x000E:
            guard payload.count >= 28 else {
                throw ANAWireError.truncatedData(expected: 28, available: payload.count)
            }
            let seq = readBE32(payload, at: 8)
            let curV = Int16(bitPattern: readBE16(payload, at: 18))
            let curH = Int16(bitPattern: readBE16(payload, at: 20))
            // Cross-packet tile-splitting header (`PROC_501.bin` `FUN_10007164 @ 0x10007164`):
            // `+0x16..+0x17` = tileDataLength, `+0x18..+0x19` = splitContinueBytes,
            // `+0x1A..+0x1B` = splitTailOffset (`0` = none, `>0` = offset, `-1` = entire payload).
            let tileDataLength = Int(readBE16(payload, at: 22))
            let splitContinueBytes = readBE16(payload, at: 24)
            let splitTailOffset = Int16(bitPattern: readBE16(payload, at: 26))
            let avail = payload.count - 28
            let effectiveLen: Int
            if tileDataLength > 0 {
                effectiveLen = min(tileDataLength, avail)
            } else if splitContinueBytes == 0 && splitTailOffset == 0 {
                effectiveLen = avail
            } else {
                effectiveLen = 0
            }
            let tileBytes = Data(payload[(b + 28)..<(b + 28 + effectiveLen)])
            return .tileStream(
                subType: sub,
                sessionID: sessionID,
                packetSeq: seq,
                cursor: ANAQuickDrawPoint(v: curV, h: curH),
                tileData: tileBytes,
                splitContinueBytes: splitContinueBytes,
                splitTailOffset: splitTailOffset
            )

        case 2, 3:
            guard payload.count >= 34 else {
                throw ANAWireError.truncatedData(expected: 34, available: payload.count)
            }
            let byteCount = Int(readBE16(payload, at: 32))
            let avail = payload.count - 34
            let pixelLen = min(byteCount == 0 ? avail : byteCount, avail)
            return .legacyRect(
                subType: sub,
                sessionID: sessionID,
                chunkIndex: readBE16(payload, at: 4),
                isLargeMTU: readBE16(payload, at: 6) != 0,
                frameSeq: readBE32(payload, at: 8),
                packetIndex: readBE16(payload, at: 12),
                lastPacketIndex: readBE16(payload, at: 14),
                rect: ANAQuickDrawRect(
                    top: Int16(bitPattern: readBE16(payload, at: 16)),
                    left: Int16(bitPattern: readBE16(payload, at: 18)),
                    bottom: Int16(bitPattern: readBE16(payload, at: 20)),
                    right: Int16(bitPattern: readBE16(payload, at: 22))
                ),
                rowBytes: readBE16(payload, at: 24),
                endOfFrame: payload[b + 26] != 0,
                depthShift: payload[b + 27],
                cursor: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 28)),
                    h: Int16(bitPattern: readBE16(payload, at: 30))
                ),
                pixelData: Data(payload[(b + 34)..<(b + 34 + pixelLen)])
            )

        case 4:
            guard payload.count >= 14 else {
                throw ANAWireError.truncatedData(expected: 14, available: payload.count)
            }
            return .flush(
                sessionID: sessionID,
                frameSeq: readBE32(payload, at: 8),
                lastPacketIndex: readBE16(payload, at: 12)
            )

        case 5:
            guard payload.count >= 24 else {
                throw ANAWireError.truncatedData(expected: 24, available: payload.count)
            }
            return .clutUpdate(
                sessionID: sessionID,
                frameSeq: readBE32(payload, at: 8),
                chunkIndex: readBE16(payload, at: 12),
                lastChunkIndex: readBE16(payload, at: 14),
                depth: readBE16(payload, at: 16),
                isColor: readBE16(payload, at: 18) != 0,
                ctSeed: readBE32(payload, at: 20),
                rgbBytes: Data(payload[(b + 24)...])
            )

        case 8:
            return .keepalive(sessionID: sessionID)

        case 0x000B:
            guard payload.count >= 22 else {
                throw ANAWireError.truncatedData(expected: 22, available: payload.count)
            }
            return .monoCursor(
                sessionID: sessionID,
                seq: readBE32(payload, at: 8),
                position: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 16)),
                    h: Int16(bitPattern: readBE16(payload, at: 18))
                ),
                visible: payload[b + 20] != 0,
                action: payload[b + 21],
                cursor68Bytes: Data(payload[(b + 22)...])
            )

        case 0x000C:
            guard payload.count >= 26 else {
                throw ANAWireError.truncatedData(expected: 26, available: payload.count)
            }
            return .colorCursor(
                sessionID: sessionID,
                seq: readBE32(payload, at: 8),
                position: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 16)),
                    h: Int16(bitPattern: readBE16(payload, at: 18))
                ),
                visible: payload[b + 20] != 0,
                action: payload[b + 21],
                width: payload[b + 23],
                height: payload[b + 22],
                payload: Data(payload[(b + 26)...])
            )

        case 0x000F:
            guard payload.count >= 12 else {
                throw ANAWireError.truncatedData(expected: 12, available: payload.count)
            }
            return .arqProbe(
                sessionID: sessionID,
                clientIndex: readBE16(payload, at: 6),
                latestSeq: readBE32(payload, at: 8)
            )

        case 0x0010:
            return .stop(sessionID: sessionID)

        default:
            throw ANAWireError.invalidField("Unknown 0x03 screen packet subtype 0x\(String(sub, radix: 16))")
        }
    }

    /// Encode opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`;
    /// `ARD Agent` `FUN_00035ea0`, `FUN_0003d89c`).
    public static func encodeARQPacket(_ pkt: ANAARQPacket) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.arqPacketSize)
        writeBE16(&out, at: 2, pkt.sessionID)
        writeBE16(&out, at: 4, pkt.backpressure ? 1 : 0)
        writeBE16(&out, at: 6, pkt.clientIndex)
        writeBE32(&out, at: 8, pkt.sequence)
        writeBE16(&out, at: 12, pkt.lastPacketIndex)
        writeBE16(&out, at: 16, pkt.status.rawValue)
        writeBE32(&out, at: 18, pkt.missingBitmask)
        return out
    }

    /// Decode opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`).
    public static func decodeARQPacket(_ payload: Data) throws -> ANAARQPacket {
        guard payload.count >= ANAConstants.arqPacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.arqPacketSize, available: payload.count)
        }
        let statusRaw = readBE16(payload, at: 16)
        guard let status = ANAARQStatus(rawValue: statusRaw) else {
            throw ANAWireError.invalidField("Unknown 0x05 ARQ status 0x\(String(statusRaw, radix: 16))")
        }
        return ANAARQPacket(
            sessionID: readBE16(payload, at: 2),
            backpressure: readBE16(payload, at: 4) != 0,
            clientIndex: readBE16(payload, at: 6),
            sequence: readBE32(payload, at: 8),
            lastPacketIndex: readBE16(payload, at: 12),
            status: status,
            missingBitmask: readBE32(payload, at: 18)
        )
    }
}
