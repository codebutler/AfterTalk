// AnimatedGIFRecorder.swift
// ClassicMacFormats
//
// Pure-Swift, WASI-safe, strictly memory-safe GIF89a animated screen recorder
// with a Classic Mac 255-color Global Color Table (+ transparent delta index 255),
// tight inter-frame bounding-box diffing, duplicate-frame delay coalescing,
// variable-width LZW compression, and off-cooperative-pool serial queue encoding.
//
// Authoritative specifications:
// - CompuServe Incorporated, *Graphics Interchange Format (GIF) Version 89a*
//   (July 31, 1990):
//   - §17 Header (`"GIF89a"`)
//   - §18 Logical Screen Descriptor (7 bytes)
//   - §19 Global Color Table (256 × 3 RGB triplets = 768 bytes)
//   - §20 Image Descriptor (`0x2C`, 10 bytes)
//   - §22 Table-Based Image Data (min LZW code size = 8, sub-blocks ≤ 255 bytes)
//   - §23 Graphic Control Extension (`0x21 0xF9`, disposal = 1 Do Not Dispose,
//     1/100 s frame delay, transparent skip index `255`)
//   - §26 Application Extension (`"NETSCAPE2.0"` infinite loop block)
//   - §27 Trailer (`0x3B`)
//   - Appendix F Variable-Length-Code LZW Compression (9–12 bit codes, Clear = 256,
//     EOI = 257, LSB-first bit packing)
// - *Inside Macintosh: Imaging with QuickDraw* (1994), Chapter 4 (Color QuickDraw)
//   — Macintosh 8-bit System Color Table (`clut` ID 8, 6×6×6 RGB cube + Platinum
//   grays and Appearance Manager accents).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if canImport(Dispatch)
import Dispatch
#endif

// MARK: - Classic Mac 256-Color GIF Palette & O(1) Quantizer

/// Classic Mac 255-color Global Color Table plus transparent skip index `255`
/// (`GIF89a` §19 & §23) with O(1) lookup quantization for real-time screen recording.
///
/// Layout (256 entries, 768 RGB bytes):
/// - `0..<216`: Standard 6×6×6 uniform RGB cube (`0x00, 0x33, 0x66, 0x99, 0xCC, 0xFF`),
///   matching the core of the Classic Macintosh 8-bit System Palette (`clut` ID 8).
/// - `216..<232`: 16-step grayscale ramp covering every exact Classic Mac OS 8/9
///   Platinum UI gray (`#11`, `#22`, `#44`, `#55`, `#77`, `#88`, `#AA`, `#BB`, `#DD`, `#EE`).
/// - `232..<255`: 23 Classic Mac OS 8/9 Appearance Manager accent, Finder label, and
///   desktop pattern tones (Lavender, Mac Desktop Blue, Bondi, AppleShare grays).
/// - `255`: Reserved transparent color index used for unchanged pixels in delta sub-frames.
public enum ClassicMacGIFPalette {
    /// Reserved Global Color Table index marked transparent in delta frames (`GIF89a` §23).
    public static let transparentIndex: UInt8 = 255

    /// Number of opaque palette entries (`0..<255`).
    public static let opaqueCount: Int = 255

    /// Complete 256-entry RGB palette (768 bytes, packed `R, G, B` triplets).
    public static let rgbTable: [UInt8] = buildPaletteBytes()

    /// Precomputed 256-entry exact grayscale mapping (`r == g == b`) for exact
    /// Classic Mac Platinum chrome preservation (`#DDDDDD` -> `#DDDDDD`, `#EEEEEE` -> `#EEEEEE`).
    private static let grayLUT: [UInt8] = buildGrayLUT(palette: rgbTable)

    /// Precomputed 32×32×32 (32 KiB) RGB555 -> palette index LUT for O(1) chromatic quantization.
    private static let rgb555LUT: [UInt8] = buildRGB555LUT(palette: rgbTable)

    /// Quantizes an 8-bit `(r, g, b)` color to its nearest opaque Classic Mac palette
    /// index (`0..<255`) in O(1) time.
    @inline(__always)
    public static func nearestIndex(r: UInt8, g: UInt8, b: UInt8) -> UInt8 {
        if r == g && g == b {
            return grayLUT[Int(r)]
        }
        let key = (Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)
        return rgb555LUT[key]
    }

    /// Quantizes a full RGBA8888 pixel buffer (`width * height * 4` bytes) into an
    /// array of `width * height` opaque palette indices (`0..<255`).
    public static func quantizeRGBA(_ rgba: Data, pixelCount: Int) -> [UInt8] {
        var indices = [UInt8](repeating: 0, count: pixelCount)
        let base = rgba.startIndex
        let gray = grayLUT
        let lut = rgb555LUT
        let safeCount = min(pixelCount, rgba.count / 4)
        for i in 0..<safeCount {
            let off = base + i * 4
            let r = rgba[off]
            let g = rgba[off + 1]
            let b = rgba[off + 2]
            if r == g && g == b {
                indices[i] = gray[Int(r)]
            } else {
                indices[i] = lut[(Int(r >> 3) << 10) | (Int(g >> 3) << 5) | Int(b >> 3)]
            }
        }
        return indices
    }

    /// Builds the 768-byte Global Color Table (`256 * 3` bytes).
    private static func buildPaletteBytes() -> [UInt8] {
        var table = [UInt8]()
        table.reserveCapacity(256 * 3)

        // 0..<216: Standard 6×6×6 Macintosh / Web-Safe RGB cube
        let steps: [UInt8] = [0x00, 0x33, 0x66, 0x99, 0xCC, 0xFF]
        for r in steps {
            for g in steps {
                for b in steps {
                    table.append(r)
                    table.append(g)
                    table.append(b)
                }
            }
        }

        // 216..<232: 16 extra Platinum & QuickDraw grayscale steps
        let extraGrays: [UInt8] = [
            0x0A, 0x11, 0x1A, 0x22, 0x2A, 0x44, 0x55, 0x77,
            0x88, 0xAA, 0xBB, 0xDD, 0xE5, 0xEE, 0xF5, 0xFA,
        ]
        for v in extraGrays {
            table.append(v)
            table.append(v)
            table.append(v)
        }

        // 232..<255: 23 Classic Mac OS 8/9 Appearance Manager & desktop pattern colors
        let macAccents: [(UInt8, UInt8, UInt8)] = [
            (0x99, 0x99, 0xFF), // Mac OS 9 Lavender highlight
            (0xCC, 0xCC, 0xFF), // Mac OS 9 Lavender light
            (0x66, 0x66, 0xCC), // Mac OS 9 Lavender dark
            (0x4E, 0x6F, 0x80), // Classic Mac OS 8/9 desktop slate blue
            (0x55, 0x77, 0x88), // Classic Mac desktop slate light
            (0x33, 0x66, 0x99), // Mac OS 8 default blue desktop
            (0x66, 0x99, 0xCC), // Mac OS 9 Bondi desktop light
            (0x2B, 0x54, 0x7E), // Classic Mac deep denim
            (0xCC, 0x00, 0x00), // Classic Mac stop/recording red
            (0xFF, 0x66, 0x66), // Highlight red
            (0x80, 0x00, 0x00), // Dark maroon
            (0xFF, 0x99, 0x00), // Classic Mac orange label
            (0xFF, 0xCC, 0x00), // Classic Mac yellow caution/label
            (0x00, 0x88, 0x00), // Classic Mac green
            (0x00, 0xAA, 0x44), // Emerald accent
            (0x00, 0x80, 0x80), // Classic teal
            (0x00, 0x00, 0x80), // Classic navy
            (0x80, 0x00, 0x80), // Classic purple
            (0x8B, 0x45, 0x13), // Classic brown Finder label
            (0xC0, 0xC0, 0xC0), // Standard 75% silver
            (0x80, 0x80, 0x80), // Standard 50% gray
            (0x25, 0x25, 0x2C), // Dark Platinum pressed chrome
            (0x3A, 0x3A, 0x43), // Dark Platinum surface
        ]
        for (r, g, b) in macAccents {
            table.append(r)
            table.append(g)
            table.append(b)
        }

        // 255: Reserved transparent index (RGB value ignored when transparent flag is set)
        table.append(0x00)
        table.append(0x00)
        table.append(0x00)

        return table
    }

    private static func buildGrayLUT(palette: [UInt8]) -> [UInt8] {
        var lut = [UInt8](repeating: 0, count: 256)
        for v in 0..<256 {
            var bestIdx: UInt8 = 0
            var bestDist = Int.max
            for idx in 0..<opaqueCount {
                let pr = Int(palette[idx * 3])
                let pg = Int(palette[idx * 3 + 1])
                let pb = Int(palette[idx * 3 + 2])
                // Prefer exact neutral entries for grayscale inputs
                let dr = v - pr
                let dg = v - pg
                let db = v - pb
                let dist = dr * dr + dg * dg + db * db
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = UInt8(idx)
                    if dist == 0 { break }
                }
            }
            lut[v] = bestIdx
        }
        return lut
    }

    private static func buildRGB555LUT(palette: [UInt8]) -> [UInt8] {
        var lut = [UInt8](repeating: 0, count: 32 * 32 * 32)
        for r5 in 0..<32 {
            let r = (r5 << 3) | (r5 >> 2)
            for g5 in 0..<32 {
                let g = (g5 << 3) | (g5 >> 2)
                for b5 in 0..<32 {
                    let b = (b5 << 3) | (b5 >> 2)
                    var bestIdx: UInt8 = 0
                    var bestDist = Int.max
                    for idx in 0..<opaqueCount {
                        let dr = r - Int(palette[idx * 3])
                        let dg = g - Int(palette[idx * 3 + 1])
                        let db = b - Int(palette[idx * 3 + 2])
                        let dist = dr * dr + dg * dg + db * db
                        if dist < bestDist {
                            bestDist = dist
                            bestIdx = UInt8(idx)
                            if dist == 0 { break }
                        }
                    }
                    lut[(r5 << 10) | (g5 << 5) | b5] = bestIdx
                }
            }
        }
        return lut
    }
}

// MARK: - GIF89a Variable-Width LZW Encoder (Appendix F)

/// Reusable flat-table GIF89a variable-width LZW compressor (`minCodeSize = 8`,
/// code widths `9...12` bits, Clear = `256`, EOI = `257`).
///
/// Uses an open-addressed 8192-slot integer hash table with generation-counter resets
/// so encoding successive frames performs zero heap reallocations and zero unsafe memory access.
private struct GIFLZWEncoder {
    private static let minCodeSize: UInt8 = 8
    private static let clearCode: Int = 256
    private static let eoiCode: Int = 257
    private static let firstFreeCode: Int = 258
    private static let maxCode: Int = 4095
    private static let tableSize: Int = 8192 // Power of 2 > 2 * 4096 for low probe factor
    private static let tableMask: Int = 8191

    private var keys = [Int](repeating: 0, count: tableSize)
    private var values = [Int](repeating: 0, count: tableSize)
    private var generations = [UInt32](repeating: 0, count: tableSize)
    private var currentGeneration: UInt32 = 1

    /// Encodes `indices` into GIF89a Table-Based Image Data (leading LZW minimum code
    /// size byte `0x08`, length-prefixed sub-blocks ≤ 255 bytes, and `0x00` terminator).
    mutating func encode(_ indices: [UInt8], into out: inout Data) {
        out.append(Self.minCodeSize)

        var bitBuffer: UInt32 = 0
        var bitCount: Int = 0
        var subBlock = [UInt8]()
        subBlock.reserveCapacity(255)

        @inline(__always)
        func flushSubBlock() {
            guard !subBlock.isEmpty else { return }
            out.append(UInt8(subBlock.count))
            out.append(contentsOf: subBlock)
            subBlock.removeAll(keepingCapacity: true)
        }

        // GIF89a Appendix F: pack codes LSB-first into bytes and 255-byte sub-blocks.
        @inline(__always)
        func emit(_ code: Int, width: Int) {
            bitBuffer |= UInt32(code) << bitCount
            bitCount += width
            while bitCount >= 8 {
                subBlock.append(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
                if subBlock.count == 255 {
                    flushSubBlock()
                }
            }
        }

        func resetTable(_ generations: inout [UInt32], _ gen: inout UInt32) {
            gen &+= 1
            if gen == 0 {
                for i in 0..<generations.count { generations[i] = 0 }
                gen = 1
            }
        }

        resetTable(&generations, &currentGeneration)
        var nextCode = Self.firstFreeCode
        var codeWidth = 9
        var maxCodeForWidth = (1 << codeWidth) - 1

        // Emit initial Clear code (GIF89a Appendix F).
        emit(Self.clearCode, width: codeWidth)

        guard let firstPixel = indices.first else {
            emit(Self.eoiCode, width: codeWidth)
            if bitCount > 0 {
                subBlock.append(UInt8(bitBuffer & 0xFF))
            }
            flushSubBlock()
            out.append(0x00)
            return
        }

        var prefix = Int(firstPixel)

        for i in 1..<indices.count {
            let k = Int(indices[i])
            let combinedKey = (prefix << 8) | k
            // Multiplicative Fibonacci-style hash into 8192 slots (UInt32 for wasm32 Int32 safety).
            let hashed = UInt32(truncatingIfNeeded: combinedKey) &* 2_654_435_761
            var slot = Int((hashed >> 19) & UInt32(Self.tableMask))
            var foundCode = -1
            let activeGen = currentGeneration

            while generations[slot] == activeGen {
                if keys[slot] == combinedKey {
                    foundCode = values[slot]
                    break
                }
                slot = (slot + 1) & Self.tableMask
            }

            if foundCode >= 0 {
                prefix = foundCode
            } else {
                emit(prefix, width: codeWidth)

                if nextCode <= Self.maxCode {
                    keys[slot] = combinedKey
                    values[slot] = nextCode
                    generations[slot] = activeGen
                    if nextCode > maxCodeForWidth && codeWidth < 12 {
                        codeWidth += 1
                        maxCodeForWidth = (1 << codeWidth) - 1
                    }
                    nextCode += 1
                } else {
                    // Dictionary full (4096 entries): emit Clear and reset back to 9 bits.
                    emit(Self.clearCode, width: codeWidth)
                    resetTable(&generations, &currentGeneration)
                    nextCode = Self.firstFreeCode
                    codeWidth = 9
                    maxCodeForWidth = (1 << codeWidth) - 1
                }
                prefix = k
            }
        }

        emit(prefix, width: codeWidth)
        emit(Self.eoiCode, width: codeWidth)

        if bitCount > 0 {
            subBlock.append(UInt8(bitBuffer & 0xFF))
        }
        flushSubBlock()
        // Block Terminator (GIF89a §15)
        out.append(0x00)
    }
}

// MARK: - Synchronous Pure-Swift Animated GIF89a Encoder

/// Streaming pure-Swift GIF89a encoder with frame-diff bounding boxes, transparent
/// unchanged-pixel delta skipping, and idle duplicate-frame delay coalescing.
///
/// Typical usage:
/// ```swift
/// var encoder = AnimatedGIFEncoder(width: 640, height: 480)
/// encoder.addFrame(rgba: frame0, delayCentiseconds: 10)
/// encoder.addFrame(rgba: frame1, delayCentiseconds: 10)
/// let gifBytes = encoder.finalize()
/// ```
public struct AnimatedGIFEncoder: Sendable {
    /// Logical screen width in pixels (`1...65535`).
    public let width: Int
    /// Logical screen height in pixels (`1...65535`).
    public let height: Int
    /// Loop count written in the `NETSCAPE2.0` Application Extension (`0` = loop forever).
    public let loopCount: UInt16

    /// Total frames submitted (including coalesced identical frames).
    public private(set) var submittedFrameCount: Int = 0
    /// Number of distinct GIF image frames emitted (after coalescing identical frames).
    public private(set) var emittedFrameCount: Int = 0

    /// Approximate encoded bytes buffered so far.
    public var encodedByteCount: Int { buffer.count }

    private var buffer = Data()
    private var previousIndices: [UInt8] = []
    private var lzw = GIFLZWEncoder()
    private var isFinalized = false

    /// Pending frame waiting to be flushed so identical subsequent frames can extend
    /// its `delayCentiseconds` cleanly without emitting redundant sub-frames.
    private struct PendingFrame: Sendable {
        let left: Int
        let top: Int
        let width: Int
        let height: Int
        let useTransparency: Bool
        let indices: [UInt8]
        var delayCentiseconds: Int
    }
    private var pendingFrame: PendingFrame?

    /// Creates a new GIF89a encoder for a logical screen of `width × height` pixels.
    public init?(width: Int, height: Int, loopCount: UInt16 = 0) {
        guard width > 0, height > 0, width <= Int(UInt16.max), height <= Int(UInt16.max) else {
            return nil
        }
        self.width = width
        self.height = height
        self.loopCount = loopCount
        writeHeader()
    }

    /// Appends an RGBA8888 frame (`width * height * 4` bytes) with display duration
    /// `delayCentiseconds` (in hundredths of a second; clamped to at least `2` cs / 20 ms).
    ///
    /// - Returns: `true` if the frame was accepted; `false` if already finalized or
    ///   the buffer size does not match `width * height * 4`.
    @discardableResult
    public mutating func addFrame(rgba: Data, delayCentiseconds: UInt16 = 10) -> Bool {
        guard !isFinalized else { return false }
        let pixelCount = width * height
        guard rgba.count >= pixelCount * 4 else { return false }

        let clampedDelay = max(2, Int(delayCentiseconds))
        let quantized = ClassicMacGIFPalette.quantizeRGBA(rgba, pixelCount: pixelCount)
        submittedFrameCount += 1

        // First frame: emit full logical screen with no transparent pixels.
        if previousIndices.isEmpty {
            previousIndices = quantized
            pendingFrame = PendingFrame(
                left: 0,
                top: 0,
                width: width,
                height: height,
                useTransparency: false,
                indices: quantized,
                delayCentiseconds: clampedDelay
            )
            return true
        }

        // Compute tight bounding box of pixels that changed relative to `previousIndices`.
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                let idx = rowStart + x
                if quantized[idx] != previousIndices[idx] {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        // Identical frame: coalesce duration into pending frame (GIF89a max delay = 65535 cs).
        if maxX < minX || maxY < minY {
            if var pending = pendingFrame {
                if pending.delayCentiseconds + clampedDelay <= Int(UInt16.max) {
                    pending.delayCentiseconds += clampedDelay
                    pendingFrame = pending
                    return true
                } else {
                    flushPendingFrame()
                    // Emit a 1x1 transparent no-op hold frame for the overflow duration.
                    pendingFrame = PendingFrame(
                        left: 0,
                        top: 0,
                        width: 1,
                        height: 1,
                        useTransparency: true,
                        indices: [ClassicMacGIFPalette.transparentIndex],
                        delayCentiseconds: clampedDelay
                    )
                    return true
                }
            }
            return true
        }

        // Flush previous pending frame now that we have a distinct new frame.
        flushPendingFrame()

        let diffW = maxX - minX + 1
        let diffH = maxY - minY + 1
        var subIndices = [UInt8](repeating: ClassicMacGIFPalette.transparentIndex, count: diffW * diffH)
        for dy in 0..<diffH {
            let srcRow = (minY + dy) * width + minX
            let dstRow = dy * diffW
            for dx in 0..<diffW {
                let q = quantized[srcRow + dx]
                if q != previousIndices[srcRow + dx] {
                    subIndices[dstRow + dx] = q
                    previousIndices[srcRow + dx] = q
                }
            }
        }

        pendingFrame = PendingFrame(
            left: minX,
            top: minY,
            width: diffW,
            height: diffH,
            useTransparency: true,
            indices: subIndices,
            delayCentiseconds: clampedDelay
        )
        return true
    }

    /// Flushes any pending frame, appends the GIF89a Trailer (`0x3B`), and returns
    /// the complete valid GIF89a file bytes.
    public mutating func finalize() -> Data {
        if !isFinalized {
            flushPendingFrame()
            // GIF89a §27: Trailer byte
            buffer.append(0x3B)
            isFinalized = true
        }
        return buffer
    }

    // MARK: - GIF89a Binary Framing

    private mutating func writeHeader() {
        // GIF89a §17: 6-byte Header signature ("GIF89a")
        buffer.append(contentsOf: [0x47, 0x49, 0x46, 0x38, 0x39, 0x61])

        // GIF89a §18: Logical Screen Descriptor (7 bytes)
        appendLE16(UInt16(width))
        appendLE16(UInt16(height))
        // Packed fields: Global Color Table Flag = 1 (bit 7), Color Resolution = 7 (bits 6..4),
        // Sort Flag = 0 (bit 3), Size of GCT = 7 -> 2^(7+1) = 256 entries (bits 2..0) => 0xF7.
        buffer.append(0xF7)
        buffer.append(0x00) // Background color index
        buffer.append(0x00) // Pixel aspect ratio = 1:1

        // GIF89a §19: Global Color Table (256 × 3 = 768 bytes)
        buffer.append(contentsOf: ClassicMacGIFPalette.rgbTable)

        // GIF89a §26: NETSCAPE2.0 Application Extension for animated looping
        buffer.append(contentsOf: [
            0x21, 0xFF, 0x0B, // Extension Introducer, Application Label, Block Size = 11
            0x4E, 0x45, 0x54, 0x53, 0x43, 0x41, 0x50, 0x45, // "NETSCAPE"
            0x32, 0x2E, 0x30, // "2.0"
            0x03, 0x01,       // Sub-block size = 3, sub-block ID = 1 (looping)
            UInt8(loopCount & 0xFF),
            UInt8((loopCount >> 8) & 0xFF),
            0x00,             // Block Terminator
        ])
    }

    private mutating func flushPendingFrame() {
        guard let frame = pendingFrame else { return }
        pendingFrame = nil

        // GIF89a §23: Graphic Control Extension (8 bytes)
        // Packed byte:
        //   bits 4..2 = Disposal Method 1 (Do Not Dispose — preserve canvas for delta overlays)
        //   bit 0     = Transparent Color Flag (1 for delta frames, 0 for initial keyframe)
        let packedGCE: UInt8 = (1 << 2) | (frame.useTransparency ? 0x01 : 0x00)
        let delayCS = UInt16(clamping: max(2, min(Int(UInt16.max), frame.delayCentiseconds)))
        buffer.append(contentsOf: [
            0x21, 0xF9, 0x04, // Extension Introducer, Graphic Control Label, Block Size = 4
            packedGCE,
            UInt8(delayCS & 0xFF),
            UInt8((delayCS >> 8) & 0xFF),
            ClassicMacGIFPalette.transparentIndex,
            0x00,             // Block Terminator
        ])

        // GIF89a §20: Image Descriptor (10 bytes)
        buffer.append(0x2C) // Image Separator
        appendLE16(UInt16(frame.left))
        appendLE16(UInt16(frame.top))
        appendLE16(UInt16(frame.width))
        appendLE16(UInt16(frame.height))
        buffer.append(0x00) // Packed: no Local Color Table, non-interlaced

        // GIF89a §22 & Appendix F: Table-Based Image Data (LZW)
        lzw.encode(frame.indices, into: &buffer)
        emittedFrameCount += 1
    }

    private mutating func appendLE16(_ value: UInt16) {
        buffer.append(UInt8(value & 0xFF))
        buffer.append(UInt8((value >> 8) & 0xFF))
    }
}

// MARK: - Asynchronous Off-Cooperative-Pool Live Screen Recording Session

/// Statistics snapshot for a live ``RemoteGIFRecordingSession``.
public struct RemoteGIFRecordingStats: Sendable, Equatable {
    /// Total source frames accepted for encoding.
    public let submittedFrames: Int
    /// Total distinct GIF frames emitted after duplicate-frame coalescing.
    public let emittedFrames: Int
    /// Approximate encoded GIF byte count buffered so far.
    public let encodedBytes: Int
    /// `true` if the safety frame or byte ceiling was reached.
    public let reachedLimit: Bool

    public init(submittedFrames: Int, emittedFrames: Int, encodedBytes: Int, reachedLimit: Bool) {
        self.submittedFrames = submittedFrames
        self.emittedFrames = emittedFrames
        self.encodedBytes = encodedBytes
        self.reachedLimit = reachedLimit
    }
}

/// Asynchronous live framebuffer screen recorder that encodes incoming RGBA8888 frames
/// to GIF89a **off Swift's cooperative thread pool** (dedicated serial utility `DispatchQueue`
/// on macOS/Linux; non-blocking serial actor on WASI) so UI rendering and AppleTalk/TCP
/// network streams never stall.
public final class RemoteGIFRecordingSession: @unchecked Sendable {
    /// Safety limits preventing runaway multi-minute recordings from exhausting memory.
    public struct Limits: Sendable, Equatable {
        /// Minimum seconds between captured frames (default ~83 ms = max 12 fps).
        public let minFrameInterval: TimeInterval
        /// Maximum number of submitted frames before stopping intake (default 600).
        public let maxFrames: Int
        /// Maximum approximate encoded byte size before stopping intake (default 16 MiB).
        public let maxEncodedBytes: Int

        public init(
            minFrameInterval: TimeInterval = 1.0 / 12.0,
            maxFrames: Int = 600,
            maxEncodedBytes: Int = 16 * 1024 * 1024
        ) {
            self.minFrameInterval = minFrameInterval
            self.maxFrames = maxFrames
            self.maxEncodedBytes = maxEncodedBytes
        }
    }

    private let limits: Limits
    private var encoder: AnimatedGIFEncoder?
    private var previousFrameTimestamp: TimeInterval?
    private var queuedFrame: (rgba: Data, width: Int, height: Int, timestamp: TimeInterval)?
    /// The newest frame that came too soon after ``queuedFrame``. If the picture then stays still, this is how it
    /// looks, so it is recorded with the next frame or at the end.
    private var throttledFrame: (rgba: Data, width: Int, height: Int, timestamp: TimeInterval)?
    private var isCancelled = false
    private var isFinished = false
    private var reachedLimit = false

    #if canImport(Dispatch)
    // Dedicated non-cooperative serial queue so CPU-intensive quantization & LZW compression
    // never consume a Swift cooperative thread pool worker or block @MainActor.
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.gif-recorder", qos: .utility)
    #endif

    /// Creates a new asynchronous GIF89a live recording session.
    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    /// Submits an RGBA8888 framebuffer snapshot for asynchronous GIF encoding.
    ///
    /// Returns immediately without blocking the caller. Frames arriving faster than
    /// `limits.minFrameInterval` replace each other, and the last one is recorded once the interval has passed.
    /// Each frame's delay reflects the real elapsed time between frames.
    public func submitFrame(
        rgba: Data,
        width: Int,
        height: Int,
        timestamp: TimeInterval = Date().timeIntervalSinceReferenceDate,
        onStats: (@Sendable (RemoteGIFRecordingStats) -> Void)? = nil
    ) {
        #if canImport(Dispatch)
        queue.async { [self] in
            let stats = self.processFrameOnQueue(rgba: rgba, width: width, height: height, timestamp: timestamp)
            if let stats {
                onStats?(stats)
            }
        }
        #else
        if let stats = processFrameOnQueue(rgba: rgba, width: width, height: height, timestamp: timestamp) {
            onStats?(stats)
        }
        #endif
    }

    /// Flushes all queued frames, finalizes the GIF89a stream off the cooperative pool,
    /// and returns the encoded `.gif` bytes (or `nil` if cancelled or zero frames were captured).
    public func finish(endTimestamp: TimeInterval = Date().timeIntervalSinceReferenceDate) async -> Data? {
        #if canImport(Dispatch)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let result = self.finalizeOnQueue(endTimestamp: endTimestamp)
                continuation.resume(returning: result)
            }
        }
        #else
        return finalizeOnQueue(endTimestamp: endTimestamp)
        #endif
    }

    /// Cancels recording and discards any buffered encoder state cleanly.
    public func cancel() {
        #if canImport(Dispatch)
        queue.async { [self] in
            self.isCancelled = true
            self.queuedFrame = nil
            self.throttledFrame = nil
            self.encoder = nil
        }
        #else
        isCancelled = true
        queuedFrame = nil
        throttledFrame = nil
        encoder = nil
        #endif
    }

    // MARK: - Serialized Core Logic

    private func processFrameOnQueue(
        rgba: Data,
        width: Int,
        height: Int,
        timestamp: TimeInterval
    ) -> RemoteGIFRecordingStats? {
        guard !isCancelled, !isFinished, !reachedLimit else { return nil }
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }

        // Lazily initialize encoder dimensions from the first valid frame.
        if encoder == nil {
            encoder = AnimatedGIFEncoder(width: width, height: height, loopCount: 0)
        }
        guard var enc = encoder else { return nil }

        // Skip frames if remote resolution changed mid-recording (GIF logical screen is fixed).
        guard enc.width == width && enc.height == height else { return nil }

        // Enforce frame rate throttle.
        if let prevTS = previousFrameTimestamp, timestamp - prevTS < limits.minFrameInterval {
            throttledFrame = (rgba: rgba, width: width, height: height, timestamp: timestamp)
            return nil
        }
        if let prevTS = previousFrameTimestamp, let throttled = throttledFrame {
            throttledFrame = nil
            // Shown from the end of the interval, unless this frame comes too soon after that.
            let shownAt = prevTS + limits.minFrameInterval
            if timestamp - shownAt >= limits.minFrameInterval {
                let stats = recordFrame(rgba: throttled.rgba, width: width, height: height, timestamp: shownAt)
                // Nothing more is recorded after the limit, so this is the last chance to say so.
                guard !reachedLimit, let current = encoder else { return stats }
                enc = current
            }
        }
        return recordFrame(rgba: rgba, width: width, height: height, timestamp: timestamp)
    }

    /// Writes the queued frame with the time until `timestamp`, and queues the new one.
    private func recordFrame(rgba: Data, width: Int, height: Int, timestamp: TimeInterval) -> RemoteGIFRecordingStats? {
        guard var enc = encoder else { return nil }

        // Flush the previously queued frame using the actual elapsed delta to this new frame.
        if let prev = queuedFrame {
            let deltaSec = max(0.02, min(60.0, timestamp - prev.timestamp))
            let delayCS = UInt16(clamping: Int((deltaSec * 100.0).rounded()))
            enc.addFrame(rgba: prev.rgba, delayCentiseconds: delayCS)
            encoder = enc
            if enc.submittedFrameCount >= limits.maxFrames || enc.encodedByteCount >= limits.maxEncodedBytes {
                reachedLimit = true
                queuedFrame = nil
                return RemoteGIFRecordingStats(
                    submittedFrames: enc.submittedFrameCount,
                    emittedFrames: enc.emittedFrameCount,
                    encodedBytes: enc.encodedByteCount,
                    reachedLimit: true
                )
            }
        }

        previousFrameTimestamp = timestamp
        queuedFrame = (rgba: rgba, width: width, height: height, timestamp: timestamp)
        let currentEnc = encoder ?? enc
        return RemoteGIFRecordingStats(
            submittedFrames: currentEnc.submittedFrameCount + 1,
            emittedFrames: max(1, currentEnc.emittedFrameCount),
            encodedBytes: currentEnc.encodedByteCount,
            reachedLimit: false
        )
    }

    private func finalizeOnQueue(endTimestamp: TimeInterval) -> Data? {
        guard !isCancelled, !isFinished else { return nil }
        isFinished = true
        if let prevTS = previousFrameTimestamp, let throttled = throttledFrame, !reachedLimit {
            throttledFrame = nil
            _ = recordFrame(
                rgba: throttled.rgba, width: throttled.width, height: throttled.height,
                timestamp: prevTS + limits.minFrameInterval
            )
        }
        guard var enc = encoder else { return nil }

        if let last = queuedFrame {
            let deltaSec = max(0.08, min(5.0, endTimestamp - last.timestamp))
            let delayCS = UInt16(clamping: Int((deltaSec * 100.0).rounded()))
            enc.addFrame(rgba: last.rgba, delayCentiseconds: delayCS)
            queuedFrame = nil
        }

        guard enc.submittedFrameCount > 0 else {
            encoder = nil
            return nil
        }

        let data = enc.finalize()
        encoder = nil
        return data
    }
}
