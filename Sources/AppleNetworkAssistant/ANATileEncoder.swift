// ANATileEncoder.swift
// AppleNetworkAssistant
//
// Pure-Swift, WASI-safe, strict-memory-safe RGBA framebuffer scaler, pixel-depth converter,
// dirty-rect / 32×32 adaptive-palette RGB555 tile encoder, Classic scanline rect + planar
// CLUT encoder, cross-packet tile splitter, and sender-side 32-packet selective-repeat ARQ
// window for Apple Network Assistant 4.0 / ARD 1.0–1.2 Share Screen (`0x03`, `0x05`).
//
// Authoritative reverse-engineered specifications (`docs/reverse-engineering/01-ana-ard.md`):
// - Cross-packet tile splitter & 28-byte `0x03 sub=0x0D/0x0E` header:
//   - Classic `Network Assistant Startup` / `Remote Desktop Startup` `PROC_501.bin`
//     `FUN_10005df4 @ 0x10005df4` (tile packing & 2-packet split) and
//     `FUN_10007164 @ 0x10007164` (`+0x16` tileDataLength, `+0x18` splitContinueBytes,
//     `+0x1A` splitTailOffset [`0` = none, `>0` = offset, `-1`/`0xFFFF` = full payload]).
// - 32×32 Adaptive-Palette RGB555 Tile Codec & 4,001-Slot Cache:
//   - `ARD Agent` `FUN_0003c514`, `Remote Desktop.app` `FUN_00003244 @ 0x00003244`.
// - Classic Scanline Rect (`sub=2/3`), Planar CLUT (`sub=5`), Flush (`sub=4`):
//   - `ARD Agent` `Handler_0x03 @ 0x00020b20`, `PROC_500.bin @ 0x00001fd4`,
//     `PROC_501.bin @ 0x10002004`.
// - Sender-side 32-Packet Selective-Repeat ARQ (`0x05` ACK/NACK, `0x03 sub=0x0F` / `sub=4`):
//   - `PROC_501.bin` `FUN_10007534 @ 0x10007534`, `FUN_10007858 @ 0x10007858`,
//     `FUN_10002448 @ 0x10002448`; `ARD Agent` `FUN_00035ea0`, `FUN_0003d89c`.
// - *Inside Macintosh: Imaging with QuickDraw* (1994), Ch. 4 ("Color QuickDraw"):
//   - Standard 256-color `clut` ID 8, 16-bit big-endian RGB555 (`0RRRRRGGGGGBBBBB`),
//     32-bit direct `0RGB`.

public import Foundation

// MARK: - RGBA Framebuffer Model & Scaling Helpers

/// Straight-alpha RGBA8888 image buffer used as the universal input to ANA Share Screen.
///
/// Any host screen capture, decoded PNG/image file, or live observed Classic Mac
/// `ANAFramebuffer` can be wrapped in `ANARGBAImage`, scaled to fit a target Classic Mac
/// display, and encoded into authentic `NetCommander` `0x03` tile or scanline-rect streams.
public struct ANARGBAImage: Sendable, Equatable {
    /// Image width in pixels (`> 0`).
    public let width: Int
    /// Image height in pixels (`> 0`).
    public let height: Int
    /// Tightly-packed top-down RGBA8888 bytes (`width * height * 4`).
    public let rgba: [UInt8]

    /// Create an `ANARGBAImage` validating that `rgba.count == width * height * 4`.
    public init(width: Int, height: Int, rgba: [UInt8]) throws {
        guard width > 0, height > 0,
              width <= ANAConstants.maxScreenDimension,
              height <= ANAConstants.maxScreenDimension,
              rgba.count == width * height * 4 else {
            throw ANAWireError.invalidTileBounds(
                "Invalid RGBA image \(width)x\(height) with \(rgba.count) bytes"
            )
        }
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    /// Wrap an existing `ANAFramebuffer` (e.g., from observing another Classic Mac) for re-broadcasting.
    public init(framebuffer: ANAFramebuffer) throws {
        try self.init(width: framebuffer.width, height: framebuffer.height, rgba: framebuffer.rgba)
    }

    /// Scale this image to fit within `(maxWidth, maxHeight)` using pure-Swift bilinear / area
    /// resampling so modern Retina/4K host screens or arbitrary PNGs project crisply onto
    /// Classic Mac OS 8.1–9.2.2 displays (e.g., 640×480, 800×600, 1024×768).
    ///
    /// - Parameters:
    ///   - maxWidth: Maximum output width in pixels.
    ///   - maxHeight: Maximum output height in pixels.
    ///   - preserveAspectRatio: When `true`, scales uniformly and optionally letterboxes to exact target bounds.
    ///   - letterbox: When `true` and `preserveAspectRatio` is `true`, pads centered inside `(maxWidth, maxHeight)`
    ///     with solid black (`#000000`) so the Classic Mac Share Screen window fills the full negotiated rect.
    ///   - alignWidthEven: Ensures output width is even so Classic QuickDraw `rowBytes` stays 16-bit aligned
    ///     (*Inside Macintosh: Imaging with QuickDraw*, Ch. 4: `rowBytes` must be even; `Handler_0x03` rejects odd `rowBytes`).
    public func scaledToFit(
        maxWidth: Int,
        maxHeight: Int,
        preserveAspectRatio: Bool = true,
        letterbox: Bool = false,
        alignWidthEven: Bool = true
    ) throws -> ANARGBAImage {
        let clampedMaxW = max(2, alignWidthEven ? (maxWidth & ~1) : maxWidth)
        let clampedMaxH = max(1, maxHeight)

        if width == clampedMaxW && height == clampedMaxH {
            return self
        }
        if !letterbox && width <= clampedMaxW && height <= clampedMaxH {
            let evenW = alignWidthEven ? (width & ~1) : width
            if evenW == width { return self }
            // Crop 1 trailing column to guarantee even rowBytes.
            var out = [UInt8](repeating: 0xFF, count: evenW * height * 4)
            for y in 0..<height {
                let srcRow = y * width * 4
                let dstRow = y * evenW * 4
                for i in 0..<(evenW * 4) {
                    out[dstRow + i] = rgba[srcRow + i]
                }
            }
            return try ANARGBAImage(width: evenW, height: height, rgba: out)
        }

        let drawW: Int
        let drawH: Int
        if preserveAspectRatio {
            let scaleX = Double(clampedMaxW) / Double(width)
            let scaleY = Double(clampedMaxH) / Double(height)
            let scale = min(scaleX, scaleY)
            let rawW = max(2, Int((Double(width) * scale).rounded()))
            drawW = min(clampedMaxW, alignWidthEven ? max(2, rawW & ~1) : rawW)
            drawH = min(clampedMaxH, max(1, Int((Double(height) * scale).rounded())))
        } else {
            drawW = clampedMaxW
            drawH = clampedMaxH
        }

        let outW = letterbox ? clampedMaxW : drawW
        let outH = letterbox ? clampedMaxH : drawH
        guard outW <= ANAConstants.maxScreenDimension, outH <= ANAConstants.maxScreenDimension else {
            throw ANAWireError.invalidTileBounds("Cannot scale an image to \(outW)x\(outH)")
        }
        let offsetX = (outW - drawW) / 2
        let offsetY = (outH - drawH) / 2

        // Fill letterbox margins with solid opaque black (matching Classic Mac full-screen presenter).
        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        for i in stride(from: 3, to: out.count, by: 4) {
            out[i] = 0xFF
        }

        let ratioX = Double(width) / Double(drawW)
        let ratioY = Double(height) / Double(drawH)
        let useBoxFilter = ratioX >= 1.5 || ratioY >= 1.5

        for dy in 0..<drawH {
            let dstRowBase = ((offsetY + dy) * outW + offsetX) * 4
            if useBoxFilter {
                // Box area averaging prevents aliasing when downscaling Retina/HiDPI displays to 640×480.
                let sy0 = Int(Double(dy) * ratioY)
                let sy1 = min(height, max(sy0 + 1, Int((Double(dy + 1) * ratioY).rounded(.up))))
                for dx in 0..<drawW {
                    let sx0 = Int(Double(dx) * ratioX)
                    let sx1 = min(width, max(sx0 + 1, Int((Double(dx + 1) * ratioX).rounded(.up))))
                    var sumR = 0
                    var sumG = 0
                    var sumB = 0
                    var count = 0
                    for sy in sy0..<sy1 {
                        let sRow = sy * width * 4
                        for sx in sx0..<sx1 {
                            let s = sRow + sx * 4
                            sumR += Int(rgba[s])
                            sumG += Int(rgba[s + 1])
                            sumB += Int(rgba[s + 2])
                            count += 1
                        }
                    }
                    let d = dstRowBase + dx * 4
                    if count > 0 {
                        out[d] = UInt8(sumR / count)
                        out[d + 1] = UInt8(sumG / count)
                        out[d + 2] = UInt8(sumB / count)
                    }
                    out[d + 3] = 0xFF
                }
            } else {
                // Bilinear interpolation for smooth upscaling or mild downscaling.
                let srcY = (Double(dy) + 0.5) * ratioY - 0.5
                let y0 = max(0, min(height - 1, Int(srcY.rounded(.down))))
                let y1 = min(height - 1, y0 + 1)
                let fy = max(0.0, min(1.0, srcY - Double(y0)))
                let wy0 = Int((1.0 - fy) * 256.0)
                let wy1 = 256 - wy0
                let row0 = y0 * width * 4
                let row1 = y1 * width * 4

                for dx in 0..<drawW {
                    let srcX = (Double(dx) + 0.5) * ratioX - 0.5
                    let x0 = max(0, min(width - 1, Int(srcX.rounded(.down))))
                    let x1 = min(width - 1, x0 + 1)
                    let fx = max(0.0, min(1.0, srcX - Double(x0)))
                    let wx0 = Int((1.0 - fx) * 256.0)
                    let wx1 = 256 - wx0

                    let p00 = row0 + x0 * 4
                    let p10 = row0 + x1 * 4
                    let p01 = row1 + x0 * 4
                    let p11 = row1 + x1 * 4

                    let w00 = wx0 * wy0
                    let w10 = wx1 * wy0
                    let w01 = wx0 * wy1
                    let w11 = wx1 * wy1

                    let d = dstRowBase + dx * 4
                    out[d] = UInt8((Int(rgba[p00]) * w00 + Int(rgba[p10]) * w10 + Int(rgba[p01]) * w01 + Int(rgba[p11]) * w11) >> 16)
                    out[d + 1] = UInt8((Int(rgba[p00 + 1]) * w00 + Int(rgba[p10 + 1]) * w10 + Int(rgba[p01 + 1]) * w01 + Int(rgba[p11 + 1]) * w11) >> 16)
                    out[d + 2] = UInt8((Int(rgba[p00 + 2]) * w00 + Int(rgba[p10 + 2]) * w10 + Int(rgba[p01 + 2]) * w01 + Int(rgba[p11 + 2]) * w11) >> 16)
                    out[d + 3] = 0xFF
                }
            }
        }

        return try ANARGBAImage(width: outW, height: outH, rgba: out)
    }

    /// Convert the entire RGBA8888 image into QuickDraw 15-bit big-endian `RGB555` words (`0RRRRRGGGGGBBBBB`).
    public func toRGB555() -> [UInt16] {
        let count = width * height
        var out = [UInt16](repeating: 0, count: count)
        for i in 0..<count {
            let p = i * 4
            out[i] = ANAMacSystemPalette.packRGB555(r: rgba[p], g: rgba[p + 1], b: rgba[p + 2])
        }
        return out
    }

    /// Convert the entire RGBA8888 image into Classic Mac OS 8-bit `clut` ID 8 indexed pixels
    /// with optional Floyd-Steinberg error diffusion for photographic clarity on 256-color displays.
    public func toMacCLUT8(dither: Bool = false) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        if !dither {
            for i in 0..<count {
                let p = i * 4
                out[i] = ANAMacSystemPalette.nearestIndex(r: rgba[p], g: rgba[p + 1], b: rgba[p + 2])
            }
            return out
        }

        // Two-row fixed-point (scaled ×16) Floyd-Steinberg error diffusion.
        let palette = ANAMacSystemPalette.entries
        var errR = [Int](repeating: 0, count: width + 2)
        var errG = [Int](repeating: 0, count: width + 2)
        var errB = [Int](repeating: 0, count: width + 2)
        var nextErrR = [Int](repeating: 0, count: width + 2)
        var nextErrG = [Int](repeating: 0, count: width + 2)
        var nextErrB = [Int](repeating: 0, count: width + 2)

        for y in 0..<height {
            for i in 0..<nextErrR.count {
                nextErrR[i] = 0
                nextErrG[i] = 0
                nextErrB[i] = 0
            }
            let rowBase = y * width
            for x in 0..<width {
                let p = (rowBase + x) * 4
                let r = max(0, min(255, Int(rgba[p]) + (errR[x + 1] >> 4)))
                let g = max(0, min(255, Int(rgba[p + 1]) + (errG[x + 1] >> 4)))
                let b = max(0, min(255, Int(rgba[p + 2]) + (errB[x + 1] >> 4)))
                let idx = ANAMacSystemPalette.nearestIndex(r: UInt8(r), g: UInt8(g), b: UInt8(b))
                out[rowBase + x] = idx
                let chosen = palette[Int(idx)]
                let dr = r - Int(chosen.r)
                let dg = g - Int(chosen.g)
                let db = b - Int(chosen.b)
                errR[x + 2] += dr * 7
                errG[x + 2] += dg * 7
                errB[x + 2] += db * 7
                nextErrR[x] += dr * 3
                nextErrG[x] += dg * 3
                nextErrB[x] += db * 3
                nextErrR[x + 1] += dr * 5
                nextErrG[x + 1] += dg * 5
                nextErrB[x + 1] += db * 5
                nextErrR[x + 2] += dr
                nextErrG[x + 2] += dg
                nextErrB[x + 2] += db
            }
            swap(&errR, &nextErrR)
            swap(&errG, &nextErrG)
            swap(&errB, &nextErrB)
        }
        return out
    }

    /// Convert the entire RGBA8888 image into Classic QuickDraw 32-bit direct pixel format (`0x00, R, G, B`).
    public func toMacDirect32() -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: out.count, by: 4) {
            out[i] = 0x00
            out[i + 1] = rgba[i]
            out[i + 2] = rgba[i + 1]
            out[i + 3] = rgba[i + 2]
        }
        return out
    }
}

// MARK: - Share Screen Encoding Mode

/// Pixel/wire encoding format used when streaming Share Screen (`0x03`) frames to a Classic Mac or ARD client.
public enum ANAShareScreenEncodingMode: String, Sendable, Equatable, CaseIterable, Codable {
    /// Automatically choose the best wire format based on the negotiated `ANAAuthTier` and transport MTU.
    case auto
    /// Authentic 32×32 adaptive-palette RGB555 tile stream (`0x03 sub=0x0D/0x0E`, 16-bit color, 4,001-slot cache).
    case tile16Bit
    /// Authentic Classic scanline rects (`0x03 sub=2/3`) + planar 256-color Mac System CLUT (`0x03 sub=5`, `clut` ID 8).
    case classic8Bit
    /// Authentic Classic 16-bit big-endian RGB555 scanline rects (`0x03 sub=2/3`, `depthShift = -1`).
    case classic16Bit
    /// Authentic Classic 32-bit `0RGB` scanline rects (`0x03 sub=2/3`, `depthShift = -2`).
    case classic32Bit

    /// Concrete wire bit-depth advertised at offset `+0x24..+0x25` of `0x23 sub = 4`.
    public var wireColorDepth: UInt16 {
        switch self {
        case .auto, .tile16Bit, .classic16Bit: return 16
        case .classic8Bit: return 8
        case .classic32Bit: return 32
        }
    }

    /// Whether this mode uses `0x03 sub=0x0D/0x0E` 32×32 RGB555 tiles (vs Classic `sub=2/3` scanline rects).
    public var usesTileProtocol: Bool {
        self == .tile16Bit
    }

    /// Resolve `.auto` into a concrete wire mode for the target client.
    ///
    /// - Note: Binary verification of Classic `Network Assistant Startup` v4.0.3 (`PROC_1002.bin`
    ///   `FUN_00002484 @ 0x0000254a`: `cmpi.l #0xb, D0; bhi 0x2db2`) confirms that Classic ANA 4.0
    ///   clients only accept `0x03` subtypes `<= 0x0B` (`sub=2/3` scanline rects + `sub=5` CLUT/depth),
    ///   silently dropping `sub=0x0D/0x0E` 32×32 tiles. OS X `ARD Agent` (`Handler_0x03 @ 0x00020b20`)
    ///   and ARD 1.x support `sub=0x0D/0x0E` adaptive-palette RGB555 tiles natively.
    public func resolved(for authTier: ANAAuthTier, clientDepth: UInt16 = 16) -> ANAShareScreenEncodingMode {
        guard self == .auto else { return self }
        switch authTier {
        case .classicANA3, .classicANA4:
            // Classic `Network Assistant Startup` v4.0.3 (`PROC_1002.bin` `FUN_00002484 @ 0x0000254a`)
            // rejects `subType > 0x0B` (no `0x0D` tiles) and natively renders Classic `sub=2/3` +
            // `sub=5` at 1–8 bit indexed or 16-bit RGB555 (`FUN_0000ccba`). Pick 16-bit RGB555 on
            // 16/32-bit Classic displays and 8-bit planar CLUT on 8-bit displays.
            return clientDepth <= 8 ? .classic8Bit : .classic16Bit
        case .ard10CryptSHA1, .ard12DHEX:
            return .tile16Bit
        }
    }
}

// MARK: - Encoded Frame Result

/// Output of encoding a single Share Screen frame into authentic `0x03` wire packets.
public struct ANAEncodedScreenFrame: Sendable, Equatable {
    /// Ordered `0x03` datagram payloads ready to transmit (and buffer in `ANASenderARQWindow`).
    public let packets: [ANAScreenPacket]
    /// Number of dirty 32×32 tiles or dirty scanline bands encoded in this frame (`0` if unchanged).
    public let dirtyRegionCount: Int
    /// Number of tile cache hits emitted during this frame (tile mode only).
    public let cacheHitCount: Int

    public init(packets: [ANAScreenPacket], dirtyRegionCount: Int, cacheHitCount: Int = 0) {
        self.packets = packets
        self.dirtyRegionCount = dirtyRegionCount
        self.cacheHitCount = cacheHitCount
    }
}

// MARK: - Stateful Share Screen Frame Encoder

/// Stateful pure-Swift ANA Share Screen encoder maintaining previous-frame diffing, a 4,001-slot
/// tile cache mirror, monotonic sequence numbering, and exact `PROC_501.bin` cross-packet tile
/// splitting (`FUN_10005df4` / `FUN_10007164`).
public struct ANATileFrameEncoder: Sendable {
    /// Active Share Screen session ID echoed in every `0x03` header (`+2..+3`).
    public let sessionID: UInt16
    /// Target framebuffer width in pixels.
    public let width: Int
    /// Target framebuffer height in pixels.
    public let height: Int
    /// Concrete wire encoding mode (`.tile16Bit`, `.classic8Bit`, `.classic16Bit`, `.classic32Bit`).
    public let mode: ANAShareScreenEncodingMode
    /// Maximum datagram payload size of the underlying transport (`582` B for DDP, `1450` B for UDP).
    public let maxDatagramPayload: Int
    /// Whether to apply Floyd-Steinberg dithering when converting RGBA to 8-bit Mac System CLUT.
    public var dither8Bit: Bool

    /// Monotonic packet sequence number for `0x03 sub=0x0D/0x0E` (starts at `1` per `ARD Agent`
    /// `Handler_0x03 case 0xd`: `DAT_00050144` starts at `0` and expects `uVar15 == DAT_00050144 + 1`).
    public private(set) var nextTilePacketSeq: UInt32 = 1
    /// Monotonic frame sequence number for Classic `0x03 sub=2/3/5` (starts at `1` per `Handler_0x23 case 4`:
    /// `*(iVar6 + 0xb6) = 1`).
    public private(set) var nextClassicFrameSeq: UInt32 = 1

    /// Previous frame's RGB555 words for dirty-tile / dirty-row diffing.
    private var previousRGB555: [UInt16]?
    /// Previous frame's 8-bit CLUT indices for Classic 8-bit dirty-row diffing.
    private var previousCLUT8: [UInt8]?
    /// Previous frame's 32-bit direct pixels for Classic 32-bit dirty-row diffing.
    private var previousDirect32: [UInt8]?
    /// Whether the initial `0x03 sub=5` planar Mac System CLUT has been emitted.
    private var sentInitialCLUT: Bool = false

    /// Content-addressed 4,001-slot tile cache mirror (`0...4000`, matching `ANATileCache` and
    /// `ARD Agent` `FUN_0003c514`). Maps tile pixel data -> assigned slot index.
    private var tilePixelsToSlot: [[UInt16]: UInt16] = [:]
    /// Reverse lookup `slot -> pixel array` so slot eviction removes stale entries cleanly.
    private var slotToTilePixels: [[UInt16]?] = Array(repeating: nil, count: ANAConstants.tileCacheSlotCount)
    /// Next ring slot to allocate (`0..<4001`).
    private var nextCacheSlot: Int = 0

    /// Initialize a stateful Share Screen encoder for a negotiated target geometry and mode.
    public init(
        sessionID: UInt16,
        width: Int,
        height: Int,
        mode: ANAShareScreenEncodingMode = .tile16Bit,
        maxDatagramPayload: Int = ANAConstants.maxUDPPayloadSize,
        dither8Bit: Bool = false
    ) {
        self.sessionID = sessionID
        self.width = max(2, width)
        self.height = max(1, height)
        self.mode = mode == .auto ? .tile16Bit : mode
        self.maxDatagramPayload = max(128, maxDatagramPayload)
        self.dither8Bit = dither8Bit
    }

    /// Reset previous-frame diff state and tile cache so the next `encodeFrame` emits a full keyframe.
    public mutating func resetForKeyFrame() {
        previousRGB555 = nil
        previousCLUT8 = nil
        previousDirect32 = nil
        sentInitialCLUT = false
        tilePixelsToSlot.removeAll(keepingCapacity: true)
        slotToTilePixels = Array(repeating: nil, count: ANAConstants.tileCacheSlotCount)
        nextCacheSlot = 0
    }

    /// Build the authentic 2-chunk planar `0x03 sub=5` Mac System CLUT (`clut` ID 8) packets
    /// (`ARD Agent` `Handler_0x03 case 5`: chunk 0 = `512` B `R[0..255] + G[0..255]`,
    /// chunk 1 = `256` B `B[0..255]`).
    public static func makePlanarSystemCLUTPackets(
        sessionID: UInt16,
        frameSeq: UInt32,
        ctSeed: UInt32 = 1
    ) -> [ANAScreenPacket] {
        let palette = ANAMacSystemPalette.entries
        var chunk0 = Data(capacity: 512)
        var chunk1 = Data(capacity: 256)
        for entry in palette { chunk0.append(entry.r) }
        for entry in palette { chunk0.append(entry.g) }
        for entry in palette { chunk1.append(entry.b) }
        return [
            .clutUpdate(
                sessionID: sessionID,
                frameSeq: frameSeq,
                chunkIndex: 0,
                lastChunkIndex: 1,
                depth: 8,
                isColor: true,
                ctSeed: ctSeed,
                rgbBytes: chunk0
            ),
            .clutUpdate(
                sessionID: sessionID,
                frameSeq: frameSeq,
                chunkIndex: 1,
                lastChunkIndex: 1,
                depth: 8,
                isColor: true,
                ctSeed: ctSeed,
                rgbBytes: chunk1
            ),
        ]
    }

    /// Encode an `ANARGBAImage` (which must already match `(width, height)`) into `0x03` datagram packets.
    public mutating func encodeFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint = .hidden,
        forceKeyFrame: Bool = false
    ) throws -> ANAEncodedScreenFrame {
        guard image.width == width, image.height == height else {
            throw ANAWireError.invalidTileBounds(
                "Encoder expected \(width)x\(height) image, got \(image.width)x\(image.height)"
            )
        }
        if forceKeyFrame {
            resetForKeyFrame()
        }

        switch mode {
        case .auto, .tile16Bit:
            return try encodeTileStreamFrame(image, cursor: cursor)
        case .classic8Bit:
            return encodeClassic8BitFrame(image, cursor: cursor)
        case .classic16Bit:
            return encodeClassic16BitFrame(image, cursor: cursor)
        case .classic32Bit:
            return encodeClassic32BitFrame(image, cursor: cursor)
        }
    }

    // MARK: - Modern 32×32 Adaptive-Palette RGB555 Tile Stream (`0x03 sub = 0x0D`)

    /// Encode dirty 32×32 tiles and pack/split them into `0x03 sub=0x0D` packets using the
    /// exact `PROC_501.bin` `FUN_10005df4` / `FUN_10007164` 2-packet cross-packet splitting rules.
    private mutating func encodeTileStreamFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint
    ) throws -> ANAEncodedScreenFrame {
        let currentRGB555 = image.toRGB555()
        let prev = previousRGB555
        let tilesPerRow = (width + 31) / 32
        let tilesPerCol = (height + 31) / 32

        // Max tile-stream payload per datagram:
        // - UDP (`1450` B payload -> `1400` B tile cap per `PROC_501.bin` `0x578`)
        // - AppleTalk DDP (`582` B payload - `28` B tile header = `554` B)
        let maxTileChunk = min(ANAConstants.udpDefaultChunkSize, max(64, maxDatagramPayload - 28))
        let maxSingleTileBytes = maxTileChunk * 2

        var dirtyCount = 0
        var cacheHits = 0
        var tileRecords: [Data] = []

        for tileRow in 0..<tilesPerCol {
            let ty = tileRow * 32
            let th = min(32, height - ty)
            for tileCol in 0..<tilesPerRow {
                let tx = tileCol * 32
                let tw = min(32, width - tx)
                let tileIdx = tileRow * tilesPerRow + tileCol

                // Check whether any pixel in this 32×32 tile changed since the previous frame.
                var changed = (prev == nil)
                if let prev {
                    rowCheck: for r in 0..<th {
                        let base = (ty + r) * width + tx
                        for c in 0..<tw {
                            if currentRGB555[base + c] != prev[base + c] {
                                changed = true
                                break rowCheck
                            }
                        }
                    }
                }
                guard changed else { continue }
                dirtyCount += 1

                // Extract row-major RGB555 pixels for this tile.
                var tilePixels = [UInt16](repeating: 0, count: tw * th)
                for r in 0..<th {
                    let srcBase = (ty + r) * width + tx
                    let dstBase = r * tw
                    for c in 0..<tw {
                        tilePixels[dstBase + c] = currentRGB555[srcBase + c]
                    }
                }

                // Fast check: solid tiles are never cached per `FUN_00003244`.
                let firstColor = tilePixels[0]
                var isSolid = true
                for px in tilePixels where px != firstColor {
                    isSolid = false
                    break
                }

                let encoded: Data
                if isSolid {
                    encoded = try ANATileCodec.encodeTile(
                        tileIndex: tileIdx,
                        width: tw,
                        height: th,
                        rgb555: tilePixels
                    )
                } else if let hitSlot = tilePixelsToSlot[tilePixels] {
                    cacheHits += 1
                    encoded = try ANATileCodec.encodeTile(
                        tileIndex: tileIdx,
                        width: tw,
                        height: th,
                        rgb555: tilePixels,
                        cacheHitSlot: hitSlot
                    )
                } else {
                    let slot = allocateCacheSlot(for: tilePixels)
                    var candidate = try ANATileCodec.encodeTile(
                        tileIndex: tileIdx,
                        width: tw,
                        height: th,
                        rgb555: tilePixels,
                        cacheSlot: slot
                    )
                    // Over small MTUs like AppleTalk DDP (`maxTileChunk == 554`, `2*554 == 1108`),
                    // an uncompressed high-color tile (up to 2,056 B) would exceed a 2-packet split
                    // (`FUN_10005df4` cap `2 * chunk`). Quantize that tile to 16 colors (4-bpp = 552 B,
                    // which fits cleanly in a single 554 B DDP packet!) and update the cache mirror.
                    if candidate.count > maxSingleTileBytes {
                        let quantized = Self.quantizeTileTo16Colors(tilePixels)
                        updateCacheSlot(slot, with: quantized)
                        candidate = try ANATileCodec.encodeTile(
                            tileIndex: tileIdx,
                            width: tw,
                            height: th,
                            rgb555: quantized,
                            cacheSlot: slot
                        )
                    }
                    encoded = candidate
                }
                tileRecords.append(encoded)
            }
        }

        previousRGB555 = currentRGB555
        guard !tileRecords.isEmpty else {
            return ANAEncodedScreenFrame(packets: [], dirtyRegionCount: 0, cacheHitCount: 0)
        }

        let packets = packTileRecords(tileRecords, maxChunkBytes: maxTileChunk, cursor: cursor)
        return ANAEncodedScreenFrame(
            packets: packets,
            dirtyRegionCount: dirtyCount,
            cacheHitCount: cacheHits
        )
    }

    /// Allocate the next ring-buffer cache slot (`0...4000`), evicting any prior pixel vector at that slot.
    private mutating func allocateCacheSlot(for pixels: [UInt16]) -> UInt16 {
        let slot = nextCacheSlot
        nextCacheSlot = (nextCacheSlot + 1) % ANAConstants.tileCacheSlotCount
        if let old = slotToTilePixels[slot] {
            tilePixelsToSlot.removeValue(forKey: old)
        }
        let slot16 = UInt16(slot)
        slotToTilePixels[slot] = pixels
        tilePixelsToSlot[pixels] = slot16
        return slot16
    }

    /// Replace the stored pixels for an already-allocated cache slot after DDP 4-bpp quantization.
    private mutating func updateCacheSlot(_ slot16: UInt16, with pixels: [UInt16]) {
        let slot = Int(slot16)
        if let old = slotToTilePixels[slot] {
            tilePixelsToSlot.removeValue(forKey: old)
        }
        slotToTilePixels[slot] = pixels
        tilePixelsToSlot[pixels] = slot16
    }

    /// Quantize an RGB555 tile to at most 16 representative colors (uniform 2-bit-per-channel
    /// popularity histogram) so its 4-bpp encoding (`<= 552` B) always fits inside a single DDP datagram.
    internal static func quantizeTileTo16Colors(_ pixels: [UInt16]) -> [UInt16] {
        // Bucket by top 2 bits of R, G, B (64 buckets) and pick the 16 most frequent bucket means.
        var counts = [Int](repeating: 0, count: 64)
        var sumR = [Int](repeating: 0, count: 64)
        var sumG = [Int](repeating: 0, count: 64)
        var sumB = [Int](repeating: 0, count: 64)
        for px in pixels {
            let r5 = Int((px >> 10) & 0x1F)
            let g5 = Int((px >> 5) & 0x1F)
            let b5 = Int(px & 0x1F)
            let bucket = ((r5 >> 3) << 4) | ((g5 >> 3) << 2) | (b5 >> 3)
            counts[bucket] += 1
            sumR[bucket] += r5
            sumG[bucket] += g5
            sumB[bucket] += b5
        }
        var activeBuckets: [(bucket: Int, count: Int)] = []
        for b in 0..<64 where counts[b] > 0 {
            activeBuckets.append((b, counts[b]))
        }
        activeBuckets.sort { $0.count > $1.count }
        let top = activeBuckets.prefix(16)
        var palette: [(r: Int, g: Int, b: Int, word: UInt16)] = []
        palette.reserveCapacity(top.count)
        for item in top {
            let b = item.bucket
            let c = item.count
            let r5 = sumR[b] / c
            let g5 = sumG[b] / c
            let b5 = sumB[b] / c
            let w = UInt16((r5 << 10) | (g5 << 5) | b5)
            palette.append((r5, g5, b5, w))
        }
        guard !palette.isEmpty else { return pixels }
        return pixels.map { px in
            let r5 = Int((px >> 10) & 0x1F)
            let g5 = Int((px >> 5) & 0x1F)
            let b5 = Int(px & 0x1F)
            var bestWord = palette[0].word
            var bestDist = Int.max
            for entry in palette {
                let dr = r5 - entry.r
                let dg = g5 - entry.g
                let db = b5 - entry.b
                let dist = dr * dr + dg * dg + db * db
                if dist < bestDist {
                    bestDist = dist
                    bestWord = entry.word
                    if dist == 0 { break }
                }
            }
            return bestWord
        }
    }

    /// Pack and split concatenated 32×32 tile records into `0x03 sub=0x0D` datagrams following
    /// the exact state machine of `PROC_501.bin` `FUN_10005df4 @ 0x10005df4` & `FUN_10007164`:
    ///
    /// - Accumulates whole tiles while `buf.count + tile.count <= maxChunkBytes`.
    /// - If `tile.count > (2 * maxChunkBytes) - buf.count`, flushes `buf` first (`splitTailOffset = 0`).
    /// - When a tile still straddles the `maxChunkBytes` boundary, copies `headLen = maxChunkBytes - buf.count`
    ///   bytes into `buf`, emits the packet with `splitTailOffset = (buf.isEmpty ? -1 : Int16(buf.count))`,
    ///   then places the remaining `tailLen = tile.count - headLen` bytes at the start of the next buffer
    ///   with `splitContinueBytes = UInt16(tailLen)`!
    internal mutating func packTileRecords(
        _ records: [Data],
        maxChunkBytes: Int,
        cursor: ANAQuickDrawPoint
    ) -> [ANAScreenPacket] {
        var packets: [ANAScreenPacket] = []
        var buffer = Data()
        buffer.reserveCapacity(maxChunkBytes)
        var pendingContinueBytes: UInt16 = 0

        func emitPacket(payload: Data, contBytes: UInt16, tailOffset: Int16) {
            let seq = nextTilePacketSeq
            nextTilePacketSeq &+= 1
            packets.append(.tileStream(
                subType: 0x000D,
                sessionID: sessionID,
                packetSeq: seq,
                cursor: cursor,
                tileData: payload,
                splitContinueBytes: contBytes,
                splitTailOffset: tailOffset
            ))
        }

        for record in records {
            if buffer.count + record.count <= maxChunkBytes {
                buffer.append(record)
                continue
            }

            // Per `FUN_10005df4`: if the remaining space across this + next packet (`2*max - cur`)
            // is insufficient for `record`, flush the current buffer on a clean tile boundary first.
            if !buffer.isEmpty && ((2 * maxChunkBytes) - buffer.count) < record.count {
                emitPacket(payload: buffer, contBytes: pendingContinueBytes, tailOffset: 0)
                buffer.removeAll(keepingCapacity: true)
                pendingContinueBytes = 0
            }

            if buffer.count + record.count <= maxChunkBytes {
                buffer.append(record)
                continue
            }

            // Split `record` across the packet boundary (`FUN_10005df4` lines 1805–1826).
            let headOffset = buffer.count
            let headLen = maxChunkBytes - headOffset
            let base = record.startIndex
            buffer.append(record[base..<(base + headLen)])
            let tailOffset: Int16 = (headOffset == 0) ? -1 : Int16(headOffset)
            emitPacket(payload: buffer, contBytes: pendingContinueBytes, tailOffset: tailOffset)

            let remainder = Data(record[(base + headLen)...])
            buffer = remainder
            pendingContinueBytes = UInt16(remainder.count)
        }

        if !buffer.isEmpty {
            emitPacket(payload: buffer, contBytes: pendingContinueBytes, tailOffset: 0)
        }
        return packets
    }

    // MARK: - Classic Scanline Rects (`0x03 sub = 2`) & Planar CLUT (`0x03 sub = 5`)

    /// Compute contiguous vertical bands of rows that changed between two flat scanline buffers.
    private static func dirtyRowBands(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        current: [UInt8],
        previous: [UInt8]?
    ) -> [(top: Int, bottom: Int)] {
        guard let previous, previous.count == current.count else {
            return [(0, height)]
        }
        var bands: [(top: Int, bottom: Int)] = []
        var bandStart: Int? = nil
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            let rowEnd = rowStart + bytesPerRow
            var rowDirty = false
            for i in rowStart..<rowEnd {
                if current[i] != previous[i] {
                    rowDirty = true
                    break
                }
            }
            if rowDirty {
                if bandStart == nil { bandStart = y }
            } else if let start = bandStart {
                bands.append((start, y))
                bandStart = nil
            }
        }
        if let start = bandStart {
            bands.append((start, height))
        }
        return bands
    }

    /// Packetize one or more dirty scanline bands into `0x03 sub=2` Classic rect batches where
    /// every batch contains at most 32 packets (fitting the 32-bit `0x05` ARQ bitmask in
    /// `ARD Agent` `Handler_0x03 case 2/3` and `PROC_501.bin` `FUN_10002448`).
    private mutating func encodeClassicScanlineBands(
        rawPixels: [UInt8],
        bytesPerRow: Int,
        depthShift: UInt8,
        bands: [(top: Int, bottom: Int)],
        cursor: ANAQuickDrawPoint,
        prefixPackets: [ANAScreenPacket] = []
    ) -> ANAEncodedScreenFrame {
        var packets = prefixPackets
        let isLargeMTU = maxDatagramPayload > ANAConstants.maxDDPPayloadSize
        // Chunk size MUST match the receiver's `chunkIndex * (isLargeMTU ? 1400 : 512)` arithmetic
        // in `ARD Agent` `Handler_0x03 @ 0x00020b20` and Classic `PROC_1002.bin @ 0x0000272c`!
        let chunkSize = isLargeMTU ? ANAConstants.udpDefaultChunkSize : ANAConstants.ddpDefaultChunkSize
        // Cap DDP bursts to 16 packets per ARQ batch (vs 32 on UDP) so Classic Open Transport
        // and QEMU `sungem` Ethernet RX rings never overflow mid-batch.
        let packetsPerBatch = isLargeMTU ? ANAConstants.arqWindowSize : min(16, ANAConstants.arqWindowSize)
        let maxBytesPerBatch = chunkSize * packetsPerBatch
        let maxRowsPerBatch = max(1, maxBytesPerBatch / max(1, bytesPerRow))

        var subBands: [(top: Int, bottom: Int)] = []
        for band in bands {
            var y = band.top
            while y < band.bottom {
                let nextY = min(band.bottom, y + maxRowsPerBatch)
                subBands.append((y, nextY))
                y = nextY
            }
        }

        for subBand in subBands {
            let rect = ANAQuickDrawRect(
                top: Int16(subBand.top),
                left: 0,
                bottom: Int16(subBand.bottom),
                right: Int16(width)
            )
            let bandStartByte = subBand.top * bytesPerRow
            let bandEndByte = subBand.bottom * bytesPerRow
            let totalBandBytes = bandEndByte - bandStartByte
            let totalChunks = max(1, (totalBandBytes + chunkSize - 1) / chunkSize)
            let frameSeq = nextClassicFrameSeq
            nextClassicFrameSeq &+= 1

            for chunkIdx in 0..<totalChunks {
                let start = bandStartByte + chunkIdx * chunkSize
                let end = min(bandEndByte, start + chunkSize)
                let slice = Data(rawPixels[start..<end])
                let isLastChunk = (chunkIdx == totalChunks - 1)
                packets.append(.legacyRect(
                    subType: 2,
                    sessionID: sessionID,
                    chunkIndex: UInt16(chunkIdx),
                    isLargeMTU: isLargeMTU,
                    frameSeq: frameSeq,
                    packetIndex: UInt16(chunkIdx),
                    lastPacketIndex: UInt16(totalChunks - 1),
                    rect: rect,
                    rowBytes: UInt16(bytesPerRow),
                    // Mark `endOfFrame` on the last packet of every band so Classic `PROC_1002.bin`
                    // (`0x00002848` -> `FUN_00002ff2` -> `_CopyBits`) paints each completed band
                    // progressively instead of holding the entire frame blank until the final band.
                    endOfFrame: isLastChunk,
                    depthShift: depthShift,
                    cursor: cursor,
                    pixelData: slice
                ))
            }
        }

        return ANAEncodedScreenFrame(packets: packets, dirtyRegionCount: subBands.count)
    }

    private mutating func encodeClassic8BitFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint
    ) -> ANAEncodedScreenFrame {
        let indexed = image.toMacCLUT8(dither: dither8Bit)
        let bands = Self.dirtyRowBands(
            width: width,
            height: height,
            bytesPerRow: width,
            current: indexed,
            previous: previousCLUT8
        )
        previousCLUT8 = indexed
        guard !bands.isEmpty else {
            return ANAEncodedScreenFrame(packets: [], dirtyRegionCount: 0)
        }
        var prefix: [ANAScreenPacket] = []
        if !sentInitialCLUT {
            let clutSeq = nextClassicFrameSeq
            nextClassicFrameSeq &+= 1
            prefix = Self.makePlanarSystemCLUTPackets(sessionID: sessionID, frameSeq: clutSeq)
            sentInitialCLUT = true
        }
        return encodeClassicScanlineBands(
            rawPixels: indexed,
            bytesPerRow: width,
            depthShift: 0, // 8-bit (`pixels >> 0`)
            bands: bands,
            cursor: cursor,
            prefixPackets: prefix
        )
    }

    private mutating func encodeClassic16BitFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint
    ) -> ANAEncodedScreenFrame {
        let words = image.toRGB555()
        let bytesPerRow = width * 2
        var raw = [UInt8](repeating: 0, count: words.count * 2)
        for (i, w) in words.enumerated() {
            raw[i * 2] = UInt8((w >> 8) & 0xFF)
            raw[i * 2 + 1] = UInt8(w & 0xFF)
        }
        let prevRaw: [UInt8]? = previousRGB555.map { prevWords in
            var buf = [UInt8](repeating: 0, count: prevWords.count * 2)
            for (i, w) in prevWords.enumerated() {
                buf[i * 2] = UInt8((w >> 8) & 0xFF)
                buf[i * 2 + 1] = UInt8(w & 0xFF)
            }
            return buf
        }
        let bands = Self.dirtyRowBands(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            current: raw,
            previous: prevRaw
        )
        previousRGB555 = words
        guard !bands.isEmpty else {
            return ANAEncodedScreenFrame(packets: [], dirtyRegionCount: 0)
        }
        // Classic `PROC_1002.bin` (`FUN_000031e0` & `FUN_00009f20`) and OS X `ARD Agent`
        // (`ARD_Agent/decompiled.c` line 4675) gate `sub=2` blitting on `bVar18`/`bVar9`,
        // which is only set after a `0x03 sub=5` depth/CLUT update is processed! For direct
        // color (`depth > 8`), `FUN_00009f20` sends a 1-chunk `sub=5` with empty palette bytes.
        var prefix: [ANAScreenPacket] = []
        if !sentInitialCLUT {
            let clutSeq = nextClassicFrameSeq
            nextClassicFrameSeq &+= 1
            prefix = [
                .clutUpdate(
                    sessionID: sessionID,
                    frameSeq: clutSeq,
                    chunkIndex: 0,
                    lastChunkIndex: 0,
                    depth: 16,
                    isColor: true,
                    ctSeed: 1,
                    rgbBytes: Data()
                )
            ]
            sentInitialCLUT = true
        }
        return encodeClassicScanlineBands(
            rawPixels: raw,
            bytesPerRow: bytesPerRow,
            depthShift: UInt8(bitPattern: Int8(-1)), // 16-bit (`pixels << 1`)
            bands: bands,
            cursor: cursor,
            prefixPackets: prefix
        )
    }

    private mutating func encodeClassic32BitFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint
    ) -> ANAEncodedScreenFrame {
        let raw = image.toMacDirect32()
        let bytesPerRow = width * 4
        let bands = Self.dirtyRowBands(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            current: raw,
            previous: previousDirect32
        )
        previousDirect32 = raw
        guard !bands.isEmpty else {
            return ANAEncodedScreenFrame(packets: [], dirtyRegionCount: 0)
        }
        var prefix: [ANAScreenPacket] = []
        if !sentInitialCLUT {
            let clutSeq = nextClassicFrameSeq
            nextClassicFrameSeq &+= 1
            prefix = [
                .clutUpdate(
                    sessionID: sessionID,
                    frameSeq: clutSeq,
                    chunkIndex: 0,
                    lastChunkIndex: 0,
                    depth: 32,
                    isColor: true,
                    ctSeed: 1,
                    rgbBytes: Data()
                )
            ]
            sentInitialCLUT = true
        }
        return encodeClassicScanlineBands(
            rawPixels: raw,
            bytesPerRow: bytesPerRow,
            depthShift: UInt8(bitPattern: Int8(-2)), // 32-bit (`pixels << 2`)
            bands: bands,
            cursor: cursor,
            prefixPackets: prefix
        )
    }
}

// MARK: - Sender-Side 32-Packet Selective-Repeat ARQ Window (`0x05`)

/// Result of feeding an incoming `0x05` `ANAARQPacket` from the Share Screen receiver into
/// `ANASenderARQWindow`.
public struct ANASenderARQAction: Sendable, Equatable {
    /// Stored `0x03` retransmit payloads (`sub=0x0E` for tiles, `sub=3` for legacy rects) to resend immediately.
    public let retransmitPayloads: [Data]
    /// Whether the receiver signaled congestion/backpressure (`.throttle` or `backpressure == true`).
    public let shouldThrottle: Bool
    /// Whether the receiver requested a full resync (`.resync`).
    public let shouldResync: Bool
    /// Whether the receiver reported a fatal error (`.error`).
    public let isFatalError: Bool

    public init(
        retransmitPayloads: [Data] = [],
        shouldThrottle: Bool = false,
        shouldResync: Bool = false,
        isFatalError: Bool = false
    ) {
        self.retransmitPayloads = retransmitPayloads
        self.shouldThrottle = shouldThrottle
        self.shouldResync = shouldResync
        self.isFatalError = isFatalError
    }
}

/// Sender-side 32-packet sliding window & selective-repeat retransmission buffer matching
/// `PROC_501.bin` `FUN_10007164` / `FUN_10007858` (tile mode) and `FUN_10002448` (Classic batch mode).
public struct ANASenderARQWindow: Sendable {
    /// Active Share Screen session ID.
    public let sessionID: UInt16
    /// Client index (`0` for single client).
    public let clientIndex: UInt16
    /// Whether this window tracks tile-stream sequence numbers (`sub=0x0D/0x0E`) vs Classic batches (`sub=2/3/5`).
    public let usesTileProtocol: Bool

    /// Highest cumulatively acknowledged sequence number (`lastAckedSeq`).
    public private(set) var lastAckedSeq: UInt32 = 0
    /// Highest transmitted sequence number (`lastSentSeq`).
    public private(set) var lastSentSeq: UInt32 = 0
    /// Total ACKs processed.
    public private(set) var ackCount: Int = 0
    /// Total NACKs processed.
    public private(set) var nackCount: Int = 0
    /// Total retransmitted datagrams produced.
    public private(set) var retransmitCount: Int = 0

    /// Ring buffer of the last 32 tile packets indexed by `packetSeq`.
    private var tileHistory: [UInt32: Data] = [:]
    /// Active Classic batch packets indexed by `(frameSeq, packetIndex)`.
    private var classicBatchSeq: UInt32 = 0
    private var classicBatchLastIdx: UInt16 = 0
    private var classicBatchPackets: [UInt16: Data] = [:]

    public init(sessionID: UInt16, clientIndex: UInt16 = 0, usesTileProtocol: Bool) {
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.usesTileProtocol = usesTileProtocol
    }

    /// Number of currently unacknowledged packets in flight (tile mode).
    public var inFlightCount: Int {
        guard lastSentSeq >= lastAckedSeq else { return 0 }
        return Int(lastSentSeq - lastAckedSeq)
    }

    /// Whether the 32-packet tile window is full and the sender should pause/probe (`0x03 sub=0x0F`)
    /// before transmitting another tile packet (`PROC_501.bin` `FUN_10007164`: `nextSeq - acked == 33`).
    public var isWindowFull: Bool {
        usesTileProtocol && inFlightCount >= ANAConstants.arqWindowSize
    }

    /// Record a freshly encoded `0x03` packet in the retransmission buffer, converting its
    /// cached copy to the authentic retransmit subtype (`sub=0x0E` with hidden cursor `0xD8F0`
    /// per `PROC_501.bin` `FUN_10007164`, or `sub=3` for Classic legacy rects).
    public mutating func recordSent(_ packet: ANAScreenPacket) {
        switch packet {
        case .tileStream(_, let sid, let seq, _, let tileData, let splitCont, let splitTail):
            let retransmit = ANAScreenPacket.tileStream(
                subType: 0x000E,
                sessionID: sid,
                packetSeq: seq,
                cursor: .hidden,
                tileData: tileData,
                splitContinueBytes: splitCont,
                splitTailOffset: splitTail
            )
            tileHistory[seq] = ANAWireCodec.encodeScreenPacket(retransmit)
            if seq > lastSentSeq { lastSentSeq = seq }
            // Prune entries older than 64 packets behind `lastSentSeq`.
            if lastSentSeq > 64 {
                let floor = lastSentSeq - 64
                tileHistory = tileHistory.filter { $0.key >= floor }
            }

        case .legacyRect(_, let sid, let chunkIdx, let isLargeMTU, let frameSeq, let pktIdx, let lastPktIdx,
                         let rect, let rowBytes, let endOfFrame, let depthShift, _, let pixels):
            if frameSeq != classicBatchSeq {
                classicBatchSeq = frameSeq
                classicBatchPackets.removeAll(keepingCapacity: true)
            }
            classicBatchLastIdx = lastPktIdx
            let retransmit = ANAScreenPacket.legacyRect(
                subType: 3,
                sessionID: sid,
                chunkIndex: chunkIdx,
                isLargeMTU: isLargeMTU,
                frameSeq: frameSeq,
                packetIndex: pktIdx,
                lastPacketIndex: lastPktIdx,
                rect: rect,
                rowBytes: rowBytes,
                endOfFrame: endOfFrame,
                depthShift: depthShift,
                cursor: .hidden,
                pixelData: pixels
            )
            classicBatchPackets[pktIdx] = ANAWireCodec.encodeScreenPacket(retransmit)
            if frameSeq > lastSentSeq { lastSentSeq = frameSeq }

        case .clutUpdate(_, let frameSeq, let chunkIdx, let lastChunkIdx, _, _, _, _):
            if frameSeq != classicBatchSeq {
                classicBatchSeq = frameSeq
                classicBatchPackets.removeAll(keepingCapacity: true)
            }
            classicBatchLastIdx = lastChunkIdx
            classicBatchPackets[chunkIdx] = ANAWireCodec.encodeScreenPacket(packet)
            if frameSeq > lastSentSeq { lastSentSeq = frameSeq }

        default:
            break
        }
    }

    /// Build an authentic ARQ sync probe packet (`0x03 sub=0x0F` in tile mode or `0x03 sub=4`
    /// flush probe in Classic batch mode) to prompt an immediate `0x05` ACK/NACK from the receiver.
    public func makeSyncProbe() -> ANAScreenPacket {
        if usesTileProtocol {
            return .arqProbe(sessionID: sessionID, clientIndex: clientIndex, latestSeq: lastSentSeq)
        } else {
            return .flush(sessionID: sessionID, frameSeq: classicBatchSeq, lastPacketIndex: classicBatchLastIdx)
        }
    }

    /// Process an incoming `0x05` `ANAARQPacket` from the Share Screen receiver and return any
    /// retransmission payloads or flow-control signals.
    public mutating func handleARQ(_ packet: ANAARQPacket) -> ANASenderARQAction {
        guard packet.sessionID == sessionID || packet.sessionID == 0 else {
            return ANASenderARQAction()
        }

        switch packet.status {
        case .ack:
            ackCount += 1
            if packet.sequence > lastAckedSeq {
                lastAckedSeq = packet.sequence
            }
            if usesTileProtocol {
                tileHistory = tileHistory.filter { $0.key > lastAckedSeq }
            } else if packet.sequence >= classicBatchSeq {
                classicBatchPackets.removeAll(keepingCapacity: true)
            }
            return ANASenderARQAction(shouldThrottle: packet.backpressure)

        case .nack:
            nackCount += 1
            var retransmits: [Data] = []
            if usesTileProtocol {
                // Per `ARD Agent` `FUN_00035ea0` & `PROC_501.bin` `FUN_10007858`:
                // bit `d` (`1 << d`) marks `packet.sequence - d` missing; `missingBitmask == 0`
                // requests all 32 window slots.
                let effectiveMask = packet.missingBitmask == 0 ? 0xFFFF_FFFF : packet.missingBitmask
                for d in stride(from: 31, through: 0, by: -1) {
                    if (effectiveMask & (UInt32(1) << UInt32(d))) != 0, packet.sequence >= UInt32(d) {
                        let seq = packet.sequence - UInt32(d)
                        if let payload = tileHistory[seq] {
                            retransmits.append(payload)
                        }
                    }
                }
            } else {
                // Classic batch NACK (`PROC_501.bin` `FUN_10002448`): bit `pktIdx` (`1 << pktIdx`)
                // marks packet `pktIdx` missing within `classicBatchSeq`.
                if packet.sequence == classicBatchSeq {
                    for pktIdx in UInt16(0)...min(31, classicBatchLastIdx) {
                        if (packet.missingBitmask & (UInt32(1) << UInt32(pktIdx))) != 0,
                           let payload = classicBatchPackets[pktIdx] {
                            retransmits.append(payload)
                        }
                    }
                }
            }
            retransmitCount += retransmits.count
            return ANASenderARQAction(
                retransmitPayloads: retransmits,
                shouldThrottle: packet.backpressure
            )

        case .wait, .throttle:
            return ANASenderARQAction(shouldThrottle: true)

        case .resync:
            return ANASenderARQAction(shouldResync: true)

        case .error:
            return ANASenderARQAction(isFatalError: true)
        }
    }
}
