// HostScreenCapture.swift
// AppleNetworkAssistant
//
// Cross-platform host screen & window capture models, pure-Swift WASI-safe decoders
// (Netpbm binary PPM `P6` and RFC 2083 + RFC 1950/1951 PNG), strict-memory-safe BGRA->RGBA
// pixel conversion with arbitrary stride support, Linux Wayland/X11 source-enumeration
// parsers (`swaymsg`, `hyprctl`, `wlr-randr`, `xrandr`, `wmctrl`), and real-time streaming
// capture handle (`ANAHostCaptureStream`) for Apple Network Assistant Share Screen.
//
// Platform capture backends live in sibling files:
// - `HostScreenCapture+macOS.swift` (`#if os(macOS)`): Native `ScreenCaptureKit` (`SCStream`
//   with GPU hardware downscaling, `CVPixelBuffer` BGRA -> RGBA in memory, and `SCScreenshotManager`).
// - `HostScreenCapture+Linux.swift` (`#if os(Linux)`): Wayland `grim -t ppm -` raw P6 PPM
//   stdout pipe + `swaymsg`/`hyprctl`/`wlr-randr`, and X11 persistent `ffmpeg -f x11grab`
//   raw RGBA pipe / `import ppm:-` + `xrandr`/`wmctrl`.
//
// Concurrency safety (`AGENTS.md`):
// - Blocking subprocess/pipe I/O and `CVPixelBuffer` callbacks NEVER run on Swift's
//   cooperative thread pool; all platform backends execute on dedicated serial `DispatchQueue`s.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Capture & Image Decode Errors

/// Errors raised when enumerating capture sources, decoding PNG/PPM images, or capturing a
/// host display/window for Apple Network Assistant Share Screen.
public enum ANAHostCaptureError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Host capture is unsupported on this platform or no supported capture tool is installed.
    case unsupportedPlatform(String)
    /// Screen Recording / capture permission was denied by the operating system.
    case permissionDenied(String)
    /// Native capture stream or one-shot capture failed.
    case captureFailed(String)
    /// Input PNG byte buffer failed RFC 2083 / RFC 1950 / RFC 1951 validation or decoding.
    case invalidPNG(String)
    /// Input PPM byte buffer failed Netpbm `P6` validation or decoding.
    case invalidPPM(String)
    /// Requested display or window target could not be matched to any active host source.
    case sourceNotFound(String)
    /// Failed to read an image file from local storage.
    case fileReadFailed(String)

    public var description: String {
        switch self {
        case .unsupportedPlatform(let msg): return "Screen capture unsupported: \(msg)"
        case .permissionDenied(let msg): return "Screen capture permission required: \(msg)"
        case .captureFailed(let msg): return "Screen capture failed: \(msg)"
        case .invalidPNG(let msg): return "Invalid PNG image: \(msg)"
        case .invalidPPM(let msg): return "Invalid PPM image: \(msg)"
        case .sourceNotFound(let msg): return "Capture source not found: \(msg)"
        case .fileReadFailed(let msg): return "Could not read image file: \(msg)"
        }
    }
}

// MARK: - Host Display & Window Descriptors

/// Metadata describing an available host display for ANA Share Screen.
///
/// Returned by `ANAHostScreenCapture.listCaptureSources()` on macOS (`ScreenCaptureKit` /
/// `CoreGraphics`) and Linux (`swaymsg`, `hyprctl`, `wlr-randr`, `xrandr`).
public struct ANAHostDisplay: Sendable, Equatable, Identifiable, Codable {
    /// 1-based display index (`1` = primary display).
    public let index: Int
    /// Human-readable label shown in CLI/GUI/MCP pickers (e.g., `"Main Display (2560×1440)"`).
    public let name: String
    /// Native display width in pixels (`0` if unknown on headless environments).
    public let width: Int
    /// Native display height in pixels (`0` if unknown on headless environments).
    public let height: Int
    /// Platform-native identifier (macOS `CGDirectDisplayID` decimal string, Wayland/X11 output name like `"HDMI-A-1"`).
    public let nativeID: String
    /// Desktop coordinate origin X in logical/compositor pixels.
    public let x: Int
    /// Desktop coordinate origin Y in logical/compositor pixels.
    public let y: Int
    /// Whether this is the primary host display.
    public let isPrimary: Bool

    public var id: Int { index }

    /// Create a host display descriptor.
    public init(
        index: Int,
        name: String,
        width: Int,
        height: Int,
        nativeID: String = "",
        x: Int = 0,
        y: Int = 0,
        isPrimary: Bool? = nil
    ) {
        self.index = index
        self.name = name
        self.width = width
        self.height = height
        self.nativeID = nativeID
        self.x = x
        self.y = y
        self.isPrimary = isPrimary ?? (index == 1)
    }
}

/// Metadata describing an individual shareable host window for ANA Share Screen.
///
/// Enumerated from `SCShareableContent.windows` on macOS, `swaymsg -t get_tree` /
/// `hyprctl clients -j` on Wayland, or `wmctrl -lGx` on X11.
public struct ANAHostWindow: Sendable, Equatable, Identifiable, Codable {
    /// Platform-native string identifier (macOS `CGWindowID` decimal, Sway node ID, Hyprland hex address, X11 hex ID).
    public let id: String
    /// Numeric window identifier when the platform uses integer IDs (e.g. macOS `CGWindowID`), or `0`.
    public let windowID: UInt32
    /// Window title text (e.g. `"AfterTalk — README.md"`).
    public let title: String
    /// Owning application name or WM class (e.g. `"Safari"`, `"Terminal"`, `"firefox"`).
    public let appName: String
    /// Window origin X in desktop coordinates.
    public let x: Int
    /// Window origin Y in desktop coordinates.
    public let y: Int
    /// Window width in pixels.
    public let width: Int
    /// Window height in pixels.
    public let height: Int
    /// Optional 1-based display index containing this window's center.
    public let displayIndex: Int?

    /// Concise `App — Title` display label suitable for GUI dropdowns and CLI listings.
    public var displayName: String {
        let trimmedApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedApp.isEmpty && !trimmedTitle.isEmpty {
            if trimmedTitle.caseInsensitiveCompare(trimmedApp) == .orderedSame {
                return trimmedTitle
            }
            return "\(trimmedApp) — \(trimmedTitle)"
        }
        return !trimmedTitle.isEmpty ? trimmedTitle : (trimmedApp.isEmpty ? "Window \(id)" : trimmedApp)
    }

    /// Full picker label including pixel geometry when known.
    public var pickerLabel: String {
        if width > 0 && height > 0 {
            return "\(displayName) (\(width)×\(height))"
        }
        return displayName
    }

    /// Create a host window descriptor.
    public init(
        id: String,
        windowID: UInt32 = 0,
        title: String,
        appName: String,
        x: Int = 0,
        y: Int = 0,
        width: Int = 0,
        height: Int = 0,
        displayIndex: Int? = nil
    ) {
        self.id = id
        self.windowID = windowID
        self.title = title
        self.appName = appName
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.displayIndex = displayIndex
    }
}

/// Snapshot of all shareable host displays and windows discovered on the current machine.
public struct ANAHostCaptureSources: Sendable, Equatable, Codable {
    /// Available host displays (primary first, 1-based indexed).
    public let displays: [ANAHostDisplay]
    /// Available visible on-screen application windows.
    public let windows: [ANAHostWindow]
    /// Human-readable description of the active capture backend (e.g. `"ScreenCaptureKit"`, `"Wayland (grim/sway)"`).
    public let backend: String
    /// Whether the OS currently grants screen capture permission (`true` on Linux; `CGPreflightScreenCaptureAccess()` on macOS).
    public let permissionGranted: Bool

    public init(
        displays: [ANAHostDisplay],
        windows: [ANAHostWindow],
        backend: String,
        permissionGranted: Bool
    ) {
        self.displays = displays
        self.windows = windows
        self.backend = backend
        self.permissionGranted = permissionGranted
    }
}

/// Target selection specifying which host display or window to capture.
public enum ANAHostCaptureTarget: Sendable, Equatable, Codable {
    /// Capture a host display by 1-based index (`1` = primary display).
    case display(index: Int)
    /// Capture a host display matching a native output name (e.g. `"HDMI-A-1"`), display label, or 1-based index string.
    case displayNamed(String)
    /// Capture a specific window by platform ID (macOS `CGWindowID` decimal, X11 hex ID, Sway ID, Hyprland address).
    case windowID(String)
    /// Capture the first window whose `displayName`, `title`, or `appName` matches case-insensitively.
    case windowTitle(String)
}

/// Configuration for a real-time `ANAHostCaptureStream` or one-shot `ANAHostScreenCapture.captureFrame(...)`.
public struct ANAHostCaptureConfiguration: Sendable, Equatable {
    /// Which display or window to capture.
    public var target: ANAHostCaptureTarget
    /// Optional maximum output width in pixels (enables GPU scaling on macOS `SCStream` and pipeline scaling on Linux).
    public var maxWidth: Int?
    /// Optional maximum output height in pixels (preserves aspect ratio alongside `maxWidth`).
    public var maxHeight: Int?
    /// Target capture frame rate in frames per second (`0.5...30.0`).
    public var framesPerSecond: Double
    /// Whether to include the host mouse cursor in captured frames (default `true`).
    public var showsCursor: Bool
    /// Number of in-flight frames queued by native capture pipelines (`1...8`, default `3`).
    public var queueDepth: Int

    public init(
        target: ANAHostCaptureTarget = .display(index: 1),
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        framesPerSecond: Double = 5.0,
        showsCursor: Bool = true,
        queueDepth: Int = 3
    ) {
        self.target = target
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.framesPerSecond = max(0.5, min(30.0, framesPerSecond))
        self.showsCursor = showsCursor
        self.queueDepth = max(1, min(8, queueDepth))
    }
}

/// Resolved target metadata returned before starting capture so callers know the source's
/// native pixel geometry and human-readable label.
public struct ANAResolvedCaptureTarget: Sendable, Equatable {
    /// Normalized display descriptor if capturing a display.
    public let display: ANAHostDisplay?
    /// Normalized window descriptor if capturing a window.
    public let window: ANAHostWindow?
    /// Native source width in pixels (`0` if unknown prior to first frame).
    public let width: Int
    /// Native source height in pixels (`0` if unknown prior to first frame).
    public let height: Int
    /// Human-readable source label.
    public let label: String

    public init(
        display: ANAHostDisplay? = nil,
        window: ANAHostWindow? = nil,
        width: Int,
        height: Int,
        label: String
    ) {
        self.display = display
        self.window = window
        self.width = width
        self.height = height
        self.label = label
    }
}

// MARK: - Live Host Capture Stream Handle

/// Live real-time host capture stream producing `ANARGBAImage` frames as an `AsyncSequence`.
///
/// Backed by:
/// - **macOS**: Native `ScreenCaptureKit` (`SCStream`) with GPU-scaled `CVPixelBuffer` frames
///   converted BGRA -> RGBA in memory on a dedicated `DispatchQueue`.
/// - **Linux Wayland**: `grim -t ppm -` raw binary P6 PPM pipe decoded via `ANAPPMDecoder`.
/// - **Linux X11**: Persistent `ffmpeg -f x11grab -f rawvideo -pix_fmt rgba pipe:1` stream
///   (zero per-frame subprocess spawn) with `import ppm:-` fallback.
/// - **Tests / Custom Sources**: Wrap any `AsyncThrowingStream<ANARGBAImage, any Error>`.
///
/// Calling `stop()` (or cancelling the consuming `Task`) tears down the underlying `SCStream`
/// or child capture process promptly with zero resource leaks.
public final class ANAHostCaptureStream: AsyncSequence, Sendable {
    public typealias Element = ANARGBAImage

    /// Underlying bounded frame stream (`.bufferingNewest(1)` for live backends so stale frames drop cleanly).
    public let frames: AsyncThrowingStream<ANARGBAImage, any Error>
    /// Source dimensions reported when the stream was initialized (`nil` if unknown until first frame).
    public let initialSourceSize: (width: Int, height: Int)?
    /// Human-readable backend name (e.g. `"ScreenCaptureKit"`, `"Wayland (grim PPM)"`, `"X11 (ffmpeg x11grab)"`).
    public let backend: String

    private let stopHandler: @Sendable () -> Void

    /// Wrap an `AsyncThrowingStream` with an optional teardown callback.
    public init(
        frames: AsyncThrowingStream<ANARGBAImage, any Error>,
        initialSourceSize: (width: Int, height: Int)? = nil,
        backend: String = "custom",
        onStop: @escaping @Sendable () -> Void = {}
    ) {
        self.frames = frames
        self.initialSourceSize = initialSourceSize
        self.backend = backend
        self.stopHandler = onStop
    }

    /// Create an iterator over captured RGBA frames.
    public func makeAsyncIterator() -> AsyncThrowingStream<ANARGBAImage, any Error>.Iterator {
        frames.makeAsyncIterator()
    }

    /// Immediately stop the underlying native capture stream or subprocess and finish the stream.
    public func stop() {
        stopHandler()
    }
}

// MARK: - Pure-Swift Strict-Memory-Safe Pixel Conversion & Geometry Helpers

/// Pure-Swift, WASI-safe pixel format conversion and aspect-preserving capture geometry helpers.
///
/// Used by macOS `ScreenCaptureKit` (`kCVPixelFormatType_32BGRA` with potentially padded
/// `CVPixelBufferGetBytesPerRow` stride) and Linux raw video pipes, and directly unit-testable
/// on every platform.
public enum ANAPixelConverter {
    /// Compute GPU/pipeline capture output dimensions preserving source aspect ratio while
    /// clamping within `(maxWidth, maxHeight)` without upscaling, and guaranteeing even width
    /// for Classic Mac QuickDraw `rowBytes` alignment (*Inside Macintosh: Imaging with QuickDraw*, Ch. 4).
    public static func computeCaptureSize(
        sourceWidth: Int,
        sourceHeight: Int,
        maxWidth: Int?,
        maxHeight: Int?
    ) -> (width: Int, height: Int) {
        let srcW = max(2, sourceWidth)
        let srcH = max(2, sourceHeight)
        let limitW = maxWidth.map { max(2, min(ANAConstants.maxScreenDimension, $0)) }
        let limitH = maxHeight.map { max(2, min(ANAConstants.maxScreenDimension, $0)) }

        var scale = 1.0
        if let limitW, srcW > limitW {
            scale = min(scale, Double(limitW) / Double(srcW))
        }
        if let limitH, srcH > limitH {
            scale = min(scale, Double(limitH) / Double(srcH))
        }

        let rawW = max(2, Int((Double(srcW) * scale).rounded()))
        let rawH = max(2, Int((Double(srcH) * scale).rounded()))
        let evenW = max(2, min(limitW ?? ANAConstants.maxScreenDimension, rawW & ~1))
        let clampedH = max(2, min(limitH ?? ANAConstants.maxScreenDimension, rawH))
        return (evenW, clampedH)
    }

    /// Convert a top-down 32-bit `BGRA` byte array (matching CoreVideo `kCVPixelFormatType_32BGRA`:
    /// byte 0 = Blue, byte 1 = Green, byte 2 = Red, byte 3 = Alpha) with arbitrary row stride
    /// `bytesPerRow >= width * 4` into a tightly-packed opaque `ANARGBAImage`.
    ///
    /// Pure Swift with zero `unsafe` pointers — safe on macOS, Linux, and WASI.
    public static func convertBGRA(
        bytes: [UInt8],
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) throws -> ANARGBAImage {
        let minRowBytes = width * 4
        guard width > 0, height > 0,
              width <= ANAConstants.maxScreenDimension,
              height <= ANAConstants.maxScreenDimension else {
            throw ANAHostCaptureError.captureFailed("Invalid BGRA dimensions \(width)x\(height)")
        }
        guard bytesPerRow >= minRowBytes else {
            throw ANAHostCaptureError.captureFailed(
                "BGRA bytesPerRow (\(bytesPerRow)) smaller than width*4 (\(minRowBytes))"
            )
        }
        // Last row only strictly requires `minRowBytes`, while preceding rows advance by `bytesPerRow`.
        let requiredBytes = (height - 1) * bytesPerRow + minRowBytes
        guard bytes.count >= requiredBytes else {
            throw ANAHostCaptureError.captureFailed(
                "BGRA buffer too small (\(bytes.count) < \(requiredBytes) bytes)"
            )
        }

        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)
        for y in 0..<height {
            let srcRow = y * bytesPerRow
            let dstRow = y * minRowBytes
            var x = 0
            while x < minRowBytes {
                rgba[dstRow + x]     = bytes[srcRow + x + 2] // R <- B[2]
                rgba[dstRow + x + 1] = bytes[srcRow + x + 1] // G <- G[1]
                rgba[dstRow + x + 2] = bytes[srcRow + x]     // B <- B[0]
                rgba[dstRow + x + 3] = 0xFF                  // Opaque screen alpha
                x += 4
            }
        }
        return try ANARGBAImage(width: width, height: height, rgba: rgba)
    }

    #if !os(WASI)
    /// Convert a top-down 32-bit `BGRA` raw memory buffer (e.g. locked `CVPixelBuffer` base address)
    /// with arbitrary `bytesPerRow` padding directly into a tightly-packed `ANARGBAImage` with
    /// zero intermediate whole-frame copy.
    ///
    /// Marked `@unsafe` and isolated for SE-0458 `.strictMemorySafety()` compatibility across
    /// Swift 6.2 (Linux), Swift 6.3 (macOS CI), and Swift 6.4+ (local Xcode).
    @unsafe
    public static func convertBGRAPointer(
        baseAddress: UnsafeRawPointer,
        byteCount: Int,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) throws -> ANARGBAImage {
        let minRowBytes = width * 4
        guard width > 0, height > 0,
              width <= ANAConstants.maxScreenDimension,
              height <= ANAConstants.maxScreenDimension else {
            throw ANAHostCaptureError.captureFailed("Invalid BGRA dimensions \(width)x\(height)")
        }
        guard bytesPerRow >= minRowBytes else {
            throw ANAHostCaptureError.captureFailed(
                "BGRA bytesPerRow (\(bytesPerRow)) smaller than width*4 (\(minRowBytes))"
            )
        }
        let requiredBytes = (height - 1) * bytesPerRow + minRowBytes
        guard byteCount >= requiredBytes else {
            throw ANAHostCaptureError.captureFailed(
                "BGRA pixel buffer too small (\(byteCount) < \(requiredBytes) bytes)"
            )
        }

        let src = unsafe UnsafeRawBufferPointer(start: baseAddress, count: requiredBytes)
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)
        unsafe withMutableByteBufferCompat(&rgba) { dst in
            for y in 0..<height {
                let srcRow = y * bytesPerRow
                let dstRow = y * minRowBytes
                var x = 0
                while x < minRowBytes {
                    unsafe dst[dstRow + x]     = unsafe src[srcRow + x + 2] // R
                    unsafe dst[dstRow + x + 1] = unsafe src[srcRow + x + 1] // G
                    unsafe dst[dstRow + x + 2] = unsafe src[srcRow + x]     // B
                    unsafe dst[dstRow + x + 3] = 0xFF                       // A
                    x += 4
                }
            }
        }
        return try ANARGBAImage(width: width, height: height, rgba: rgba)
    }

    /// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for
    /// `Array<UInt8>.withUnsafeMutableBytes`.
    @unsafe
    internal static func withMutableByteBufferCompat<R>(
        _ buffer: inout [UInt8],
        _ body: (UnsafeMutableRawBufferPointer) throws -> R
    ) rethrows -> R {
        #if compiler(>=6.4)
        return try buffer.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #else
        return try unsafe buffer.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #endif
    }
    #endif
}

// MARK: - Pure-Swift WASI-Safe Binary PPM (`P6`) Decoder (Netpbm `ppm(5)`)

/// Pure-Swift, WASI-safe, strict-memory-safe Netpbm binary PPM (`P6`) decoder (`ppm(5)` spec).
///
/// Format specification (Netpbm `ppm(5)`):
/// 1. Magic number: two ASCII bytes `"P6"` (`0x50 0x36`).
/// 2. Whitespace (one or more of space, TAB, CR, LF, VT, FF) plus optional `# ... \n` comments.
/// 3. ASCII decimal `width` (`> 0`), whitespace/comments, ASCII decimal `height` (`> 0`),
///    whitespace/comments, ASCII decimal `maxval` (`1...65535`).
/// 4. Exactly ONE single whitespace byte terminating the header (comments are NOT allowed
///    after `maxval` before pixel raster data per `ppm(5)`).
/// 5. Raster of `width * height` RGB triplets: 1 byte per component when `maxval < 256`,
///    or 2 big-endian bytes per component when `256 <= maxval <= 65535`.
///
/// Used by Linux Wayland (`grim -t ppm -`) and X11 (`import -window ... ppm:-`) capture
/// pipelines to avoid PNG compression + Inflate CPU overhead (~20× faster, zero disk I/O).
public enum ANAPPMDecoder {
    /// Decode a binary `P6` PPM `Data` buffer into an opaque straight-alpha `ANARGBAImage`.
    public static func decode(_ data: Data) throws -> ANARGBAImage {
        try decode([UInt8](data))
    }

    /// Decode a binary `P6` PPM `[UInt8]` buffer into an opaque straight-alpha `ANARGBAImage`.
    public static func decode(_ bytes: [UInt8]) throws -> ANARGBAImage {
        guard bytes.count >= 11 else {
            throw ANAHostCaptureError.invalidPPM("PPM buffer too small (\(bytes.count) bytes)")
        }
        // Step 1: Verify "P6" magic number.
        guard bytes[0] == 0x50 && bytes[1] == 0x36 else {
            throw ANAHostCaptureError.invalidPPM("Missing P6 binary PPM signature")
        }
        // Must be followed by whitespace or comment '#' after magic.
        guard isWhitespace(bytes[2]) || bytes[2] == 0x23 else {
            throw ANAHostCaptureError.invalidPPM("Unexpected byte following P6 magic")
        }

        var pos = 2
        let width = try readHeaderInt(bytes, pos: &pos, fieldName: "width")
        let height = try readHeaderInt(bytes, pos: &pos, fieldName: "height")
        let maxval = try readHeaderInt(bytes, pos: &pos, fieldName: "maxval")

        guard width > 0, height > 0,
              width <= ANAConstants.maxScreenDimension,
              height <= ANAConstants.maxScreenDimension else {
            throw ANAHostCaptureError.invalidPPM("Unsupported PPM dimensions \(width)x\(height)")
        }
        guard maxval >= 1 && maxval <= 65535 else {
            throw ANAHostCaptureError.invalidPPM("Invalid PPM maxval \(maxval) (must be 1...65535)")
        }

        // Step 4: Per Netpbm `ppm(5)`, exactly ONE single whitespace byte separates `maxval`
        // from binary pixel data (do NOT skip subsequent bytes, which may be pixel values `0x20`/`0x0A`!).
        guard pos < bytes.count, isWhitespace(bytes[pos]) else {
            throw ANAHostCaptureError.invalidPPM("Missing single whitespace separator after PPM maxval")
        }
        pos += 1

        let pixelCount = width * height
        let bytesPerSample = maxval < 256 ? 1 : 2
        let expectedRasterBytes = pixelCount * 3 * bytesPerSample
        guard bytes.count - pos >= expectedRasterBytes else {
            throw ANAHostCaptureError.invalidPPM(
                "Truncated PPM pixel raster: expected \(expectedRasterBytes) bytes, got \(bytes.count - pos)"
            )
        }

        var rgba = [UInt8](repeating: 0xFF, count: pixelCount * 4)
        if maxval == 255 {
            // Fast path: 8-bit full-range RGB -> RGBA with zero arithmetic.
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                rgba[dst]     = bytes[src]
                rgba[dst + 1] = bytes[src + 1]
                rgba[dst + 2] = bytes[src + 2]
                rgba[dst + 3] = 0xFF
                src += 3
                dst += 4
            }
        } else if bytesPerSample == 1 {
            // 8-bit samples scaled from [0...maxval] -> [0...255].
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                rgba[dst]     = UInt8(min(255, (Int(bytes[src]) * 255) / maxval))
                rgba[dst + 1] = UInt8(min(255, (Int(bytes[src + 1]) * 255) / maxval))
                rgba[dst + 2] = UInt8(min(255, (Int(bytes[src + 2]) * 255) / maxval))
                rgba[dst + 3] = 0xFF
                src += 3
                dst += 4
            }
        } else {
            // 16-bit big-endian samples scaled from [0...maxval] -> [0...255].
            var src = pos
            var dst = 0
            let dstEnd = pixelCount * 4
            while dst < dstEnd {
                let r16 = (Int(bytes[src]) << 8) | Int(bytes[src + 1])
                let g16 = (Int(bytes[src + 2]) << 8) | Int(bytes[src + 3])
                let b16 = (Int(bytes[src + 4]) << 8) | Int(bytes[src + 5])
                rgba[dst]     = UInt8(min(255, (r16 * 255) / maxval))
                rgba[dst + 1] = UInt8(min(255, (g16 * 255) / maxval))
                rgba[dst + 2] = UInt8(min(255, (b16 * 255) / maxval))
                rgba[dst + 3] = 0xFF
                src += 6
                dst += 4
            }
        }

        do {
            return try ANARGBAImage(width: width, height: height, rgba: rgba)
        } catch {
            throw ANAHostCaptureError.invalidPPM("\(error)")
        }
    }

    @inline(__always)
    private static func isWhitespace(_ b: UInt8) -> Bool {
        // ASCII SP (0x20), HT (0x09), LF (0x0A), VT (0x0B), FF (0x0C), CR (0x0D)
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// Skip whitespace and `# ... \n` comments, then parse a positive ASCII decimal integer.
    private static func readHeaderInt(_ bytes: [UInt8], pos: inout Int, fieldName: String) throws -> Int {
        while pos < bytes.count {
            let b = bytes[pos]
            if isWhitespace(b) {
                pos += 1
            } else if b == 0x23 { // '#'
                // Comment runs until LF (0x0A) or CR (0x0D) or EOF.
                pos += 1
                while pos < bytes.count && bytes[pos] != 0x0A && bytes[pos] != 0x0D {
                    pos += 1
                }
            } else {
                break
            }
        }
        guard pos < bytes.count else {
            throw ANAHostCaptureError.invalidPPM("Unexpected EOF reading PPM \(fieldName)")
        }
        var value = 0
        var digits = 0
        while pos < bytes.count {
            let b = bytes[pos]
            guard b >= 0x30 && b <= 0x39 else { break }
            let digit = Int(b - 0x30)
            // Prevent Int overflow on malicious headers.
            if value > 1_000_000 {
                throw ANAHostCaptureError.invalidPPM("PPM \(fieldName) exceeds maximum range")
            }
            value = value * 10 + digit
            digits += 1
            pos += 1
        }
        guard digits > 0 else {
            throw ANAHostCaptureError.invalidPPM("Expected integer for PPM \(fieldName)")
        }
        return value
    }
}

// MARK: - Pure-Swift Linux Wayland & X11 Source-Enumeration Parsers

/// Pure-Swift, WASI-safe structured parsers for Linux Wayland and X11 display/window enumeration
/// (`swaymsg -t get_outputs`, `swaymsg -t get_tree`, `hyprctl monitors -j`, `hyprctl clients -j`,
/// `wlr-randr`, `xrandr --query`, and `wmctrl -lGx` / `wmctrl -lG`).
///
/// Kept platform-independent (outside `#if os(Linux)`) so every parser is exercised by cross-platform
/// unit tests on macOS, Linux, and WASI without spawning external tools, using `JSONDecoder` and
/// structured tokenization (no regex chains).
public enum ANALinuxCaptureParser {

    // MARK: Sway (`swaymsg -t get_outputs` / `swaymsg -t get_tree`)

    private struct SwayRect: Decodable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private struct SwayOutput: Decodable {
        let name: String
        let make: String?
        let model: String?
        let active: Bool?
        let primary: Bool?
        let rect: SwayRect?
    }

    private struct SwayWindowProps: Decodable {
        let `class`: String?
        let instance: String?
        let title: String?
    }

    private struct SwayNode: Decodable {
        let id: Int?
        let name: String?
        let type: String?
        let visible: Bool?
        let pid: Int?
        let app_id: String?
        let rect: SwayRect?
        let window_properties: SwayWindowProps?
        let nodes: [SwayNode]?
        let floating_nodes: [SwayNode]?
    }

    /// Parse `swaymsg -t get_outputs` JSON into `ANAHostDisplay` records.
    public static func parseSwayOutputs(_ jsonData: Data) -> [ANAHostDisplay] {
        guard let outputs = try? JSONDecoder().decode([SwayOutput].self, from: jsonData) else {
            return []
        }
        let activeOutputs = outputs.filter { $0.active ?? true }
        guard !activeOutputs.isEmpty else { return [] }

        // Sort primary output first, then left-to-right, top-to-bottom.
        let sorted = activeOutputs.sorted { a, b in
            let ap = a.primary ?? false
            let bp = b.primary ?? false
            if ap != bp { return ap }
            let ax = a.rect?.x ?? 0
            let bx = b.rect?.x ?? 0
            if ax != bx { return ax < bx }
            return (a.rect?.y ?? 0) < (b.rect?.y ?? 0)
        }

        return sorted.enumerated().map { offset, out in
            let w = out.rect?.width ?? 0
            let h = out.rect?.height ?? 0
            let modelText = [out.make, out.model]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "Unknown" }
                .joined(separator: " ")
            let baseName = modelText.isEmpty ? out.name : "\(out.name) — \(modelText)"
            let label = (w > 0 && h > 0) ? "\(baseName) (\(w)×\(h))" : baseName
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: w,
                height: h,
                nativeID: out.name,
                x: out.rect?.x ?? 0,
                y: out.rect?.y ?? 0,
                isPrimary: (out.primary ?? false) || offset == 0
            )
        }
    }

    /// Parse `swaymsg -t get_tree` JSON recursively into visible application `ANAHostWindow` records.
    public static func parseSwayTreeWindows(
        _ jsonData: Data,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        guard let root = try? JSONDecoder().decode(SwayNode.self, from: jsonData) else {
            return []
        }
        var results: [ANAHostWindow] = []
        collectSwayWindows(from: root, displays: displays, into: &results)
        return results
    }

    private static func collectSwayWindows(
        from node: SwayNode,
        displays: [ANAHostDisplay],
        into results: inout [ANAHostWindow]
    ) {
        let children = (node.nodes ?? []) + (node.floating_nodes ?? [])
        let isLeafContainer = (node.type == "con" || node.type == "floating_con") && children.isEmpty
        if isLeafContainer {
            let rect = node.rect
            let w = rect?.width ?? 0
            let h = rect?.height ?? 0
            let isVisible = node.visible ?? true
            let rawApp = (node.app_id ?? node.window_properties?.class ?? node.window_properties?.instance ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTitle = (node.name ?? node.window_properties?.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let hasIdentity = (node.pid ?? 0) > 0 || !rawApp.isEmpty || !rawTitle.isEmpty
            if isVisible && hasIdentity && w >= 40 && h >= 40 {
                let x = rect?.x ?? 0
                let y = rect?.y ?? 0
                let nodeID = node.id ?? (results.count + 1)
                let winID = UInt32(clamping: max(0, nodeID))
                results.append(ANAHostWindow(
                    id: String(nodeID),
                    windowID: winID,
                    title: rawTitle,
                    appName: rawApp,
                    x: x,
                    y: y,
                    width: w,
                    height: h,
                    displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
                ))
            }
        }
        for child in children {
            collectSwayWindows(from: child, displays: displays, into: &results)
        }
    }

    // MARK: Hyprland (`hyprctl monitors -j` / `hyprctl clients -j`)

    private struct HyprMonitor: Decodable {
        let id: Int?
        let name: String
        let description: String?
        let width: Int
        let height: Int
        let x: Int
        let y: Int
        let focused: Bool?
        let disabled: Bool?
    }

    private struct HyprClient: Decodable {
        let address: String
        let mapped: Bool?
        let hidden: Bool?
        let at: [Int]?
        let size: [Int]?
        let `class`: String?
        let initialClass: String?
        let title: String?
        let monitor: Int?
    }

    /// Parse `hyprctl monitors -j` JSON into `ANAHostDisplay` records.
    public static func parseHyprlandMonitors(_ jsonData: Data) -> [ANAHostDisplay] {
        guard let monitors = try? JSONDecoder().decode([HyprMonitor].self, from: jsonData) else {
            return []
        }
        let active = monitors.filter { !($0.disabled ?? false) }
        guard !active.isEmpty else { return [] }

        let sorted = active.sorted { a, b in
            let af = a.focused ?? false
            let bf = b.focused ?? false
            if af != bf { return af }
            if a.x != b.x { return a.x < b.x }
            return a.y < b.y
        }

        return sorted.enumerated().map { offset, mon in
            let desc = mon.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let base = desc.isEmpty ? mon.name : "\(mon.name) — \(desc)"
            let label = (mon.width > 0 && mon.height > 0) ? "\(base) (\(mon.width)×\(mon.height))" : base
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: mon.width,
                height: mon.height,
                nativeID: mon.name,
                x: mon.x,
                y: mon.y,
                isPrimary: (mon.focused ?? false) || offset == 0
            )
        }
    }

    /// Parse `hyprctl clients -j` JSON into visible `ANAHostWindow` records.
    public static func parseHyprlandClients(
        _ jsonData: Data,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        guard let clients = try? JSONDecoder().decode([HyprClient].self, from: jsonData) else {
            return []
        }
        var out: [ANAHostWindow] = []
        for client in clients {
            if client.mapped == false || client.hidden == true { continue }
            guard let at = client.at, at.count >= 2,
                  let size = client.size, size.count >= 2 else { continue }
            let x = at[0], y = at[1], w = size[0], h = size[1]
            guard w >= 40 && h >= 40 else { continue }
            let app = (client.class ?? client.initialClass ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (client.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !app.isEmpty || !title.isEmpty else { continue }
            out.append(ANAHostWindow(
                id: client.address,
                windowID: 0,
                title: title,
                appName: app,
                x: x,
                y: y,
                width: w,
                height: h,
                displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
            ))
        }
        return out
    }

    // MARK: `wlr-randr` (Generic wlroots Wayland Compositors)

    /// Parse `wlr-randr` plain-text output into `ANAHostDisplay` records.
    public static func parseWlrRandr(_ text: String) -> [ANAHostDisplay] {
        struct PendingOutput {
            var name: String
            var description: String = ""
            var enabled: Bool = true
            var width: Int = 0
            var height: Int = 0
            var x: Int = 0
            var y: Int = 0
        }

        var entries: [PendingOutput] = []
        var current: PendingOutput?

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard !line.isEmpty else { continue }
            let isIndented = line.first == " " || line.first == "\t"
            if !isIndented {
                if let prev = current { entries.append(prev) }
                // Format: `<output-name> "<description>"` or `<output-name>`
                let parts = line.split(separator: " ", maxSplits: 1)
                let outName = String(parts[0])
                var desc = ""
                if parts.count > 1 {
                    desc = String(parts[1])
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
                current = PendingOutput(name: outName, description: desc)
            } else if var cur = current {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Enabled:") {
                    let val = trimmed.dropFirst("Enabled:".count).trimmingCharacters(in: .whitespaces).lowercased()
                    cur.enabled = (val == "yes" || val == "true")
                } else if trimmed.hasPrefix("Position:") {
                    let val = trimmed.dropFirst("Position:".count).trimmingCharacters(in: .whitespaces)
                    let coords = val.split(separator: ",")
                    if coords.count == 2, let px = Int(coords[0].trimmingCharacters(in: .whitespaces)),
                       let py = Int(coords[1].trimmingCharacters(in: .whitespaces)) {
                        cur.x = px
                        cur.y = py
                    }
                } else if trimmed.contains("current") {
                    // Example: `1920x1080 px, 60.000000 Hz (preferred, current)`
                    if let firstToken = trimmed.split(separator: " ").first,
                       let (w, h) = parseDimensionsToken(String(firstToken)) {
                        cur.width = w
                        cur.height = h
                    }
                }
                current = cur
            }
        }
        if let last = current { entries.append(last) }

        let active = entries.filter { $0.enabled }
        return active.enumerated().map { offset, item in
            let base = item.description.isEmpty ? item.name : "\(item.name) — \(item.description)"
            let label = (item.width > 0 && item.height > 0) ? "\(base) (\(item.width)×\(item.height))" : base
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: item.width,
                height: item.height,
                nativeID: item.name,
                x: item.x,
                y: item.y,
                isPrimary: offset == 0
            )
        }
    }

    // MARK: X11 (`xrandr --query` & `wmctrl -lGx` / `wmctrl -lG`)

    /// Parse `xrandr --query` output into connected active `ANAHostDisplay` records.
    public static func parseXrandr(_ text: String) -> [ANAHostDisplay] {
        struct ParsedOutput {
            let name: String
            let width: Int
            let height: Int
            let x: Int
            let y: Int
            let isPrimary: Bool
        }

        var parsed: [ParsedOutput] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 3, tokens[1] == "connected" else { continue }
            let name = tokens[0]
            let isPrimary = tokens.contains("primary")
            // Find the geometry token `<W>x<H>+<X>+<Y>` (e.g. `1920x1080+0+0`).
            guard let geomToken = tokens.dropFirst(2).first(where: { parseXGeometryToken($0) != nil }),
                  let geom = parseXGeometryToken(geomToken) else {
                continue
            }
            parsed.append(ParsedOutput(
                name: name,
                width: geom.w,
                height: geom.h,
                x: geom.x,
                y: geom.y,
                isPrimary: isPrimary
            ))
        }

        let sorted = parsed.sorted { a, b in
            if a.isPrimary != b.isPrimary { return a.isPrimary }
            if a.x != b.x { return a.x < b.x }
            return a.y < b.y
        }

        return sorted.enumerated().map { offset, item in
            let primarySuffix = item.isPrimary ? " (Primary)" : ""
            let label = "\(item.name)\(primarySuffix) (\(item.width)×\(item.height))"
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: item.width,
                height: item.height,
                nativeID: item.name,
                x: item.x,
                y: item.y,
                isPrimary: item.isPrimary || offset == 0
            )
        }
    }

    /// Parse `wmctrl -lGx` (includes WM_CLASS column) or `wmctrl -lG` output into `ANAHostWindow` records.
    ///
    /// Expected column layouts:
    /// - `wmctrl -lGx`: `<hex_id> <desktop> <x> <y> <w> <h> <wm_class> <host> <title...>`
    /// - `wmctrl -lG`:  `<hex_id> <desktop> <x> <y> <w> <h> <host> <title...>`
    public static func parseWmctrl(
        _ text: String,
        includesWMClass: Bool = true,
        displays: [ANAHostDisplay] = []
    ) -> [ANAHostWindow] {
        var windows: [ANAHostWindow] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Extract fixed leading whitespace-delimited tokens while preserving internal spaces in title.
            let leadingCount = includesWMClass ? 8 : 7
            guard let (cols, remainder) = splitLeadingColumns(line, count: leadingCount) else {
                continue
            }
            let hexID = cols[0]
            guard let desktop = Int(cols[1]), desktop >= 0 else {
                // Skip sticky desktop/dock chrome (`desktop == -1`) such as panels/taskbars.
                continue
            }
            guard let x = Int(cols[2]),
                  let y = Int(cols[3]),
                  let w = Int(cols[4]),
                  let h = Int(cols[5]),
                  w >= 40, h >= 40 else {
                continue
            }

            let appName: String
            if includesWMClass {
                // `wm_class` is formatted as `instance.Class` (e.g. `Navigator.Firefox`).
                let wmClass = cols[6]
                if let dotIdx = wmClass.lastIndex(of: ".") {
                    appName = String(wmClass[wmClass.index(after: dotIdx)...])
                } else {
                    appName = wmClass == "N/A" ? "" : wmClass
                }
            } else {
                appName = ""
            }
            let title = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !appName.isEmpty else { continue }

            let numericID: UInt32
            if hexID.lowercased().hasPrefix("0x") {
                numericID = UInt32(hexID.dropFirst(2), radix: 16) ?? 0
            } else {
                numericID = UInt32(hexID) ?? 0
            }

            windows.append(ANAHostWindow(
                id: hexID,
                windowID: numericID,
                title: title,
                appName: appName,
                x: x,
                y: y,
                width: w,
                height: h,
                displayIndex: findContainingDisplayIndex(x: x, y: y, width: w, height: h, displays: displays)
            ))
        }
        return windows
    }

    // MARK: Tokenization Helpers (Zero Regexes)

    private static func parseDimensionsToken(_ token: String) -> (Int, Int)? {
        let parts = token.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }

    private static func parseXGeometryToken(_ token: String) -> (w: Int, h: Int, x: Int, y: Int)? {
        // Parse `<W>x<H>+<X>+<Y>` (also tolerates negative offsets like `1920x1080+-1920+0` or `-1920`).
        guard let xIdx = token.firstIndex(of: "x") else { return nil }
        guard let w = Int(token[..<xIdx]), w > 0 else { return nil }
        let afterX = token[token.index(after: xIdx)...]
        guard let firstSign = afterX.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        guard let h = Int(afterX[..<firstSign]), h > 0 else { return nil }

        let rest = afterX[firstSign...]
        guard let secondSign = rest.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        guard let ox = Int(rest[..<secondSign]), let oy = Int(rest[secondSign...]) else { return nil }
        return (w, h, ox, oy)
    }

    private static func splitLeadingColumns(_ line: String, count: Int) -> ([String], String)? {
        var cols: [String] = []
        cols.reserveCapacity(count)
        var idx = line.startIndex
        while cols.count < count {
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { return nil }
            let start = idx
            while idx < line.endIndex && !line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            cols.append(String(line[start..<idx]))
        }
        while idx < line.endIndex && line[idx].isWhitespace {
            idx = line.index(after: idx)
        }
        return (cols, String(line[idx...]))
    }

    internal static func findContainingDisplayIndex(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        displays: [ANAHostDisplay]
    ) -> Int? {
        guard !displays.isEmpty else { return nil }
        let cx = x + width / 2
        let cy = y + height / 2
        for d in displays where d.width > 0 && d.height > 0 {
            if cx >= d.x && cx < d.x + d.width && cy >= d.y && cy < d.y + d.height {
                return d.index
            }
        }
        return displays.first?.index
    }
}

// MARK: - Pure-Swift Strict-Memory-Safe PNG Decoder (RFC 2083 + RFC 1950/1951)

/// Pure-Swift, WASI-safe, strict-memory-safe PNG decoder (RFC 2083 + RFC 1950 zlib + RFC 1951
/// DEFLATE) supporting 1/2/4/8/16-bit Grayscale, Truecolor RGB, Indexed (`PLTE` + `tRNS`),
/// Grayscale+Alpha, and RGBA images (both non-interlaced and Adam7 interlaced).
///
/// Enables headless `--image <png>` Share Screen everywhere — macOS, Linux Docker, and WASI —
/// with zero C library dependencies and zero `unsafe` pointer usage.
public enum ANAPNGDecoder {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Decode a PNG byte buffer into a straight-alpha RGBA8888 `ANARGBAImage`.
    public static func decode(_ data: Data) throws -> ANARGBAImage {
        let bytes = [UInt8](data)
        guard bytes.count >= 33 else {
            throw ANAHostCaptureError.invalidPNG("File too small (\(bytes.count) bytes)")
        }
        for i in 0..<8 {
            if bytes[i] != pngSignature[i] {
                throw ANAHostCaptureError.invalidPNG("Missing PNG signature")
            }
        }

        var pos = 8
        var width = 0
        var height = 0
        var bitDepth = 0
        var colorType = 0
        var interlaceMethod = 0
        var sawIHDR = false
        var palette: [(UInt8, UInt8, UInt8)] = []
        var paletteAlpha: [UInt8] = []
        var idatBytes: [UInt8] = []

        while pos + 12 <= bytes.count {
            let chunkLen = Int(readBE32(bytes, at: pos))
            let typeStart = pos + 4
            let dataStart = pos + 8
            guard chunkLen >= 0, dataStart + chunkLen + 4 <= bytes.count else {
                throw ANAHostCaptureError.invalidPNG("Truncated PNG chunk at offset \(pos)")
            }
            let c0 = bytes[typeStart]
            let c1 = bytes[typeStart + 1]
            let c2 = bytes[typeStart + 2]
            let c3 = bytes[typeStart + 3]

            // "IHDR"
            if c0 == 0x49 && c1 == 0x48 && c2 == 0x44 && c3 == 0x52 {
                guard chunkLen >= 13 else {
                    throw ANAHostCaptureError.invalidPNG("IHDR chunk too short")
                }
                width = Int(readBE32(bytes, at: dataStart))
                height = Int(readBE32(bytes, at: dataStart + 4))
                bitDepth = Int(bytes[dataStart + 8])
                colorType = Int(bytes[dataStart + 9])
                let compression = bytes[dataStart + 10]
                let filter = bytes[dataStart + 11]
                interlaceMethod = Int(bytes[dataStart + 12])
                guard width > 0, height > 0,
                      width <= ANAConstants.maxScreenDimension,
                      height <= ANAConstants.maxScreenDimension else {
                    throw ANAHostCaptureError.invalidPNG("Unsupported PNG dimensions \(width)x\(height)")
                }
                guard compression == 0, filter == 0, interlaceMethod == 0 || interlaceMethod == 1 else {
                    throw ANAHostCaptureError.invalidPNG("Unsupported PNG compression/filter/interlace method")
                }
                sawIHDR = true
            } else if c0 == 0x50 && c1 == 0x4C && c2 == 0x54 && c3 == 0x45 {
                // "PLTE"
                let count = chunkLen / 3
                palette.reserveCapacity(count)
                for i in 0..<count {
                    let off = dataStart + i * 3
                    palette.append((bytes[off], bytes[off + 1], bytes[off + 2]))
                }
            } else if c0 == 0x74 && c1 == 0x52 && c2 == 0x4E && c3 == 0x53 {
                // "tRNS"
                paletteAlpha = Array(bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x44 && c2 == 0x41 && c3 == 0x54 {
                // "IDAT"
                idatBytes.append(contentsOf: bytes[dataStart..<(dataStart + chunkLen)])
            } else if c0 == 0x49 && c1 == 0x45 && c2 == 0x4E && c3 == 0x44 {
                // "IEND"
                break
            }

            pos = dataStart + chunkLen + 4
        }

        guard sawIHDR, !idatBytes.isEmpty else {
            throw ANAHostCaptureError.invalidPNG("Missing IHDR or IDAT chunks")
        }

        let channels: Int
        switch colorType {
        case 0: channels = 1 // Grayscale
        case 2: channels = 3 // RGB
        case 3: channels = 1 // Indexed palette
        case 4: channels = 2 // Grayscale + Alpha
        case 6: channels = 4 // RGBA
        default:
            throw ANAHostCaptureError.invalidPNG("Unsupported PNG color type \(colorType)")
        }
        guard bitDepth == 1 || bitDepth == 2 || bitDepth == 4 || bitDepth == 8 || bitDepth == 16 else {
            throw ANAHostCaptureError.invalidPNG("Unsupported PNG bit depth \(bitDepth)")
        }

        let raw = try inflateZlib(idatBytes)
        let bitsPerPixel = channels * bitDepth
        let filterBpp = max(1, (bitsPerPixel + 7) / 8)
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)

        if interlaceMethod == 0 {
            let rowBytes = (width * bitsPerPixel + 7) / 8
            guard raw.count >= height * (rowBytes + 1) else {
                throw ANAHostCaptureError.invalidPNG("Inflated scanlines shorter than expected")
            }
            let unfiltered = try unfilterPass(
                raw: raw,
                startOffset: 0,
                passWidth: width,
                passHeight: height,
                rowBytes: rowBytes,
                bpp: filterBpp
            )
            try decodeScanlines(
                unfiltered: unfiltered.bytes,
                passWidth: width,
                passHeight: height,
                rowBytes: rowBytes,
                colorType: colorType,
                bitDepth: bitDepth,
                palette: palette,
                paletteAlpha: paletteAlpha,
                into: &rgba,
                fullWidth: width,
                xStart: 0,
                xStep: 1,
                yStart: 0,
                yStep: 1
            )
        } else {
            // Adam7 interlacing (RFC 2083 §8.2)
            let xStarts = [0, 4, 0, 2, 0, 1, 0]
            let xSteps  = [8, 8, 4, 4, 2, 2, 1]
            let yStarts = [0, 0, 4, 0, 2, 0, 1]
            let ySteps  = [8, 8, 8, 4, 4, 2, 2]
            var offset = 0
            for pass in 0..<7 {
                let pw = (width - xStarts[pass] + xSteps[pass] - 1) / xSteps[pass]
                let ph = (height - yStarts[pass] + ySteps[pass] - 1) / ySteps[pass]
                guard pw > 0, ph > 0 else { continue }
                let rowBytes = (pw * bitsPerPixel + 7) / 8
                let unfiltered = try unfilterPass(
                    raw: raw,
                    startOffset: offset,
                    passWidth: pw,
                    passHeight: ph,
                    rowBytes: rowBytes,
                    bpp: filterBpp
                )
                offset = unfiltered.nextOffset
                try decodeScanlines(
                    unfiltered: unfiltered.bytes,
                    passWidth: pw,
                    passHeight: ph,
                    rowBytes: rowBytes,
                    colorType: colorType,
                    bitDepth: bitDepth,
                    palette: palette,
                    paletteAlpha: paletteAlpha,
                    into: &rgba,
                    fullWidth: width,
                    xStart: xStarts[pass],
                    xStep: xSteps[pass],
                    yStart: yStarts[pass],
                    yStep: ySteps[pass]
                )
            }
        }

        do {
            return try ANARGBAImage(width: width, height: height, rgba: rgba)
        } catch {
            throw ANAHostCaptureError.invalidPNG("\(error)")
        }
    }

    // MARK: PNG Scanline Unfiltering (RFC 2083 §6)

    private static func unfilterPass(
        raw: [UInt8],
        startOffset: Int,
        passWidth: Int,
        passHeight: Int,
        rowBytes: Int,
        bpp: Int
    ) throws -> (bytes: [UInt8], nextOffset: Int) {
        let needed = passHeight * (rowBytes + 1)
        guard startOffset + needed <= raw.count else {
            throw ANAHostCaptureError.invalidPNG("Truncated filtered scanline data")
        }
        var out = [UInt8](repeating: 0, count: passHeight * rowBytes)
        var inPos = startOffset
        for y in 0..<passHeight {
            let filterType = raw[inPos]
            inPos += 1
            let rowBase = y * rowBytes
            let prevBase = (y - 1) * rowBytes

            switch filterType {
            case 0: // None
                for i in 0..<rowBytes {
                    out[rowBase + i] = raw[inPos + i]
                }
            case 1: // Sub
                for i in 0..<rowBytes {
                    let left: UInt8 = i >= bpp ? out[rowBase + i - bpp] : 0
                    out[rowBase + i] = raw[inPos + i] &+ left
                }
            case 2: // Up
                for i in 0..<rowBytes {
                    let up: UInt8 = y > 0 ? out[prevBase + i] : 0
                    out[rowBase + i] = raw[inPos + i] &+ up
                }
            case 3: // Average
                for i in 0..<rowBytes {
                    let left = i >= bpp ? Int(out[rowBase + i - bpp]) : 0
                    let up = y > 0 ? Int(out[prevBase + i]) : 0
                    out[rowBase + i] = raw[inPos + i] &+ UInt8((left + up) >> 1)
                }
            case 4: // Paeth
                for i in 0..<rowBytes {
                    let a = i >= bpp ? Int(out[rowBase + i - bpp]) : 0
                    let b = y > 0 ? Int(out[prevBase + i]) : 0
                    let c = (i >= bpp && y > 0) ? Int(out[prevBase + i - bpp]) : 0
                    out[rowBase + i] = raw[inPos + i] &+ paethPredictor(a, b, c)
                }
            default:
                throw ANAHostCaptureError.invalidPNG("Invalid PNG scanline filter type \(filterType)")
            }
            inPos += rowBytes
        }
        return (out, inPos)
    }

    @inline(__always)
    private static func paethPredictor(_ a: Int, _ b: Int, _ c: Int) -> UInt8 {
        let p = a + b - c
        let pa = abs(p - a)
        let pb = abs(p - b)
        let pc = abs(p - c)
        if pa <= pb && pa <= pc { return UInt8(a) }
        if pb <= pc { return UInt8(b) }
        return UInt8(c)
    }

    private static func decodeScanlines(
        unfiltered: [UInt8],
        passWidth: Int,
        passHeight: Int,
        rowBytes: Int,
        colorType: Int,
        bitDepth: Int,
        palette: [(UInt8, UInt8, UInt8)],
        paletteAlpha: [UInt8],
        into rgba: inout [UInt8],
        fullWidth: Int,
        xStart: Int,
        xStep: Int,
        yStart: Int,
        yStep: Int
    ) throws {
        let maxSample = (1 << bitDepth) - 1
        for py in 0..<passHeight {
            let y = yStart + py * yStep
            let srcRow = py * rowBytes
            for px in 0..<passWidth {
                let x = xStart + px * xStep
                let dst = (y * fullWidth + x) * 4

                switch (colorType, bitDepth) {
                case (6, 8):
                    let s = srcRow + px * 4
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 1]
                    rgba[dst + 2] = unfiltered[s + 2]
                    rgba[dst + 3] = unfiltered[s + 3]
                case (6, 16):
                    let s = srcRow + px * 8
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 2]
                    rgba[dst + 2] = unfiltered[s + 4]
                    rgba[dst + 3] = unfiltered[s + 6]
                case (2, 8):
                    let s = srcRow + px * 3
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 1]
                    rgba[dst + 2] = unfiltered[s + 2]
                    rgba[dst + 3] = 0xFF
                case (2, 16):
                    let s = srcRow + px * 6
                    rgba[dst] = unfiltered[s]
                    rgba[dst + 1] = unfiltered[s + 2]
                    rgba[dst + 2] = unfiltered[s + 4]
                    rgba[dst + 3] = 0xFF
                case (4, 8):
                    let s = srcRow + px * 2
                    let g = unfiltered[s]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = unfiltered[s + 1]
                case (4, 16):
                    let s = srcRow + px * 4
                    let g = unfiltered[s]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g
                    rgba[dst + 3] = unfiltered[s + 2]
                case (0, 8):
                    let g = unfiltered[srcRow + px]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
                case (0, 16):
                    let g = unfiltered[srcRow + px * 2]
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
                case (0, 1), (0, 2), (0, 4):
                    let bitIdx = px * bitDepth
                    let byteVal = unfiltered[srcRow + (bitIdx >> 3)]
                    let shift = 8 - bitDepth - (bitIdx & 7)
                    let sample = Int((byteVal >> shift) & UInt8(maxSample))
                    let g = UInt8((sample * 255) / maxSample)
                    rgba[dst] = g; rgba[dst + 1] = g; rgba[dst + 2] = g; rgba[dst + 3] = 0xFF
                case (3, 1), (3, 2), (3, 4), (3, 8):
                    let idx: Int
                    if bitDepth == 8 {
                        idx = Int(unfiltered[srcRow + px])
                    } else {
                        let bitIdx = px * bitDepth
                        let byteVal = unfiltered[srcRow + (bitIdx >> 3)]
                        let shift = 8 - bitDepth - (bitIdx & 7)
                        idx = Int((byteVal >> shift) & UInt8(maxSample))
                    }
                    guard idx < palette.count else {
                        throw ANAHostCaptureError.invalidPNG("Palette index \(idx) out of range (\(palette.count))")
                    }
                    let rgb = palette[idx]
                    rgba[dst] = rgb.0
                    rgba[dst + 1] = rgb.1
                    rgba[dst + 2] = rgb.2
                    rgba[dst + 3] = idx < paletteAlpha.count ? paletteAlpha[idx] : 0xFF
                default:
                    throw ANAHostCaptureError.invalidPNG("Unsupported colorType=\(colorType) bitDepth=\(bitDepth)")
                }
            }
        }
    }

    // MARK: Pure-Swift RFC 1950 Zlib + RFC 1951 DEFLATE Inflate

    private struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        init(bytes: [UInt8], startOffset: Int) {
            self.bytes = bytes
            self.bytePos = startOffset
        }

        mutating func ensure(_ count: Int) throws {
            while bitCount < count {
                guard bytePos < bytes.count else {
                    throw ANAHostCaptureError.invalidPNG("Unexpected EOF in DEFLATE stream")
                }
                bitBuf |= UInt32(bytes[bytePos]) << UInt32(bitCount)
                bytePos += 1
                bitCount += 8
            }
        }

        mutating func readBits(_ count: Int) throws -> Int {
            guard count > 0 else { return 0 }
            try ensure(count)
            let mask = (UInt32(1) << UInt32(count)) - 1
            let val = Int(bitBuf & mask)
            bitBuf >>= UInt32(count)
            bitCount -= count
            return val
        }

        mutating func alignToByte() {
            let drop = bitCount & 7
            bitBuf >>= UInt32(drop)
            bitCount -= drop
        }

        mutating func readAlignedByte() throws -> UInt8 {
            if bitCount >= 8 {
                let b = UInt8(bitBuf & 0xFF)
                bitBuf >>= 8
                bitCount -= 8
                return b
            }
            guard bytePos < bytes.count else {
                throw ANAHostCaptureError.invalidPNG("Unexpected EOF in stored DEFLATE block")
            }
            let b = bytes[bytePos]
            bytePos += 1
            return b
        }
    }

    private struct HuffmanTree {
        var counts: [Int] // length 1...15
        var symbols: [Int]
        var maxBits: Int

        init(codeLengths: [Int]) throws {
            var cnt = [Int](repeating: 0, count: 16)
            var maxLen = 0
            for len in codeLengths {
                guard len >= 0 && len <= 15 else {
                    throw ANAHostCaptureError.invalidPNG("Invalid Huffman code length \(len)")
                }
                if len > 0 {
                    cnt[len] += 1
                    if len > maxLen { maxLen = len }
                }
            }
            var offsets = [Int](repeating: 0, count: 16)
            var total = 0
            for bits in 1...15 {
                offsets[bits] = total
                total += cnt[bits]
            }
            var syms = [Int](repeating: 0, count: total)
            for (sym, len) in codeLengths.enumerated() where len > 0 {
                syms[offsets[len]] = sym
                offsets[len] += 1
            }
            self.counts = cnt
            self.symbols = syms
            self.maxBits = maxLen
        }

        func decode(from reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for len in 1...max(1, maxBits) {
                code = (code << 1) | (try reader.readBits(1))
                let count = counts[len]
                if code - count < first {
                    return symbols[index + (code - first)]
                }
                index += count
                first = (first + count) << 1
            }
            throw ANAHostCaptureError.invalidPNG("Invalid Huffman code in DEFLATE stream")
        }
    }

    private static let fixedLiteralTree: HuffmanTree = {
        var lengths = [Int](repeating: 0, count: 288)
        for i in 0...143 { lengths[i] = 8 }
        for i in 144...255 { lengths[i] = 9 }
        for i in 256...279 { lengths[i] = 7 }
        for i in 280...287 { lengths[i] = 8 }
        return (try? HuffmanTree(codeLengths: lengths)) ?? HuffmanTreeFallback()
    }()

    private static let fixedDistanceTree: HuffmanTree = {
        let lengths = [Int](repeating: 5, count: 32)
        return (try? HuffmanTree(codeLengths: lengths)) ?? HuffmanTreeFallback()
    }()

    private static func HuffmanTreeFallback() -> HuffmanTree {
        // Unreachable for valid fixed tables; satisfies non-optional static initializer cleanly.
        try! HuffmanTree(codeLengths: [1])
    }

    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ]
    private static let distExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeLenOrder = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ]

    private static func inflateZlib(_ zlibBytes: [UInt8]) throws -> [UInt8] {
        guard zlibBytes.count >= 6 else {
            throw ANAHostCaptureError.invalidPNG("Zlib stream too short")
        }
        let cmf = zlibBytes[0]
        let flg = zlibBytes[1]
        guard (cmf & 0x0F) == 8, ((Int(cmf) * 256 + Int(flg)) % 31) == 0 else {
            throw ANAHostCaptureError.invalidPNG("Invalid zlib header")
        }
        var startOffset = 2
        if (flg & 0x20) != 0 {
            startOffset += 4 // Preset dictionary ID
        }

        var reader = BitReader(bytes: zlibBytes, startOffset: startOffset)
        var out: [UInt8] = []
        out.reserveCapacity(zlibBytes.count * 4)

        var isFinal = false
        while !isFinal {
            isFinal = (try reader.readBits(1)) != 0
            let btype = try reader.readBits(2)
            switch btype {
            case 0: // Uncompressed stored block
                reader.alignToByte()
                let lo = Int(try reader.readAlignedByte())
                let hi = Int(try reader.readAlignedByte())
                let nlo = Int(try reader.readAlignedByte())
                let nhi = Int(try reader.readAlignedByte())
                let len = lo | (hi << 8)
                let nlen = nlo | (nhi << 8)
                guard (len ^ 0xFFFF) == nlen else {
                    throw ANAHostCaptureError.invalidPNG("Corrupt stored DEFLATE length")
                }
                for _ in 0..<len {
                    out.append(try reader.readAlignedByte())
                }

            case 1: // Fixed Huffman
                try inflateBlock(reader: &reader, litTree: fixedLiteralTree, distTree: fixedDistanceTree, into: &out)

            case 2: // Dynamic Huffman
                let hlit = (try reader.readBits(5)) + 257
                let hdist = (try reader.readBits(5)) + 1
                let hclen = (try reader.readBits(4)) + 4
                var codeLenLengths = [Int](repeating: 0, count: 19)
                for i in 0..<hclen {
                    codeLenLengths[codeLenOrder[i]] = try reader.readBits(3)
                }
                let codeLenTree = try HuffmanTree(codeLengths: codeLenLengths)
                var lengths = [Int](repeating: 0, count: hlit + hdist)
                var idx = 0
                while idx < lengths.count {
                    let sym = try codeLenTree.decode(from: &reader)
                    if sym < 16 {
                        lengths[idx] = sym
                        idx += 1
                    } else if sym == 16 {
                        guard idx > 0 else { throw ANAHostCaptureError.invalidPNG("Invalid repeat in dynamic Huffman") }
                        let rep = (try reader.readBits(2)) + 3
                        let prev = lengths[idx - 1]
                        for _ in 0..<rep {
                            guard idx < lengths.count else { break }
                            lengths[idx] = prev
                            idx += 1
                        }
                    } else if sym == 17 {
                        let rep = (try reader.readBits(3)) + 3
                        idx = min(lengths.count, idx + rep)
                    } else if sym == 18 {
                        let rep = (try reader.readBits(7)) + 11
                        idx = min(lengths.count, idx + rep)
                    } else {
                        throw ANAHostCaptureError.invalidPNG("Unexpected code length symbol \(sym)")
                    }
                }
                let litTree = try HuffmanTree(codeLengths: Array(lengths[0..<hlit]))
                let distTree = try HuffmanTree(codeLengths: Array(lengths[hlit..<(hlit + hdist)]))
                try inflateBlock(reader: &reader, litTree: litTree, distTree: distTree, into: &out)

            default:
                throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE block type \(btype)")
            }
        }
        return out
    }

    private static func inflateBlock(
        reader: inout BitReader,
        litTree: HuffmanTree,
        distTree: HuffmanTree,
        into out: inout [UInt8]
    ) throws {
        while true {
            let sym = try litTree.decode(from: &reader)
            if sym < 256 {
                out.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let lenIdx = sym - 257
                guard lenIdx >= 0 && lenIdx < lengthBase.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE length symbol \(sym)")
                }
                let length = lengthBase[lenIdx] + (try reader.readBits(lengthExtra[lenIdx]))
                let distSym = try distTree.decode(from: &reader)
                guard distSym >= 0 && distSym < distBase.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE distance symbol \(distSym)")
                }
                let distance = distBase[distSym] + (try reader.readBits(distExtra[distSym]))
                guard distance > 0 && distance <= out.count else {
                    throw ANAHostCaptureError.invalidPNG("Invalid DEFLATE back-reference distance \(distance)")
                }
                for _ in 0..<length {
                    out.append(out[out.count - distance])
                }
            }
        }
    }

    @inline(__always)
    private static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }
}

// MARK: - Cross-Platform Host Display, Window & Image Capture Facade

/// Cross-platform host capture facade for ANA Share Screen supporting:
/// 1. Headless PNG and PPM decoding on macOS, Linux, and WASI (`loadImageFile`, `decodePNG`, `decodePPM`).
/// 2. Live display and window enumeration (`listCaptureSources()`).
/// 3. Fast native real-time frame streaming (`startStream(configuration:)`) using `ScreenCaptureKit`
///    on macOS and `grim` PPM / `ffmpeg` X11 rawvideo pipes on Linux.
/// 4. Fast native one-shot frame capture (`captureFrame(...)` / `captureDisplay(displayIndex:)`).
public enum ANAHostScreenCapture {
    /// Load and decode a PNG or binary `P6` PPM image file from disk into an `ANARGBAImage`.
    public static func loadImageFile(at path: String) throws -> ANARGBAImage {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ANAHostCaptureError.fileReadFailed("\(path): \(error.localizedDescription)")
        }
        // Auto-detect Netpbm P6 binary PPM vs PNG by 2-byte magic.
        if data.count >= 2 && data[data.startIndex] == 0x50 && data[data.startIndex + 1] == 0x36 {
            return try ANAPPMDecoder.decode(data)
        }
        return try ANAPNGDecoder.decode(data)
    }

    /// Decode raw PNG bytes (e.g., from MCP `image_base64` or embedded assets) into an `ANARGBAImage`.
    public static func decodePNG(_ data: Data) throws -> ANARGBAImage {
        try ANAPNGDecoder.decode(data)
    }

    /// Decode raw binary `P6` PPM bytes into an `ANARGBAImage`.
    public static func decodePPM(_ data: Data) throws -> ANARGBAImage {
        try ANAPPMDecoder.decode(data)
    }

    /// Synchronous lightweight display list for quick fallback rendering before async enumeration completes.
    public static func listDisplays() -> [ANAHostDisplay] {
        #if os(macOS)
        return listDisplaysSyncMacOS()
        #elseif os(Linux)
        return listDisplaysSyncLinux()
        #else
        return []
        #endif
    }

    /// Prompt the OS for Screen Recording permission on macOS (`CGRequestScreenCaptureAccess()`).
    /// Returns `true` immediately on Linux and `false` on WASI.
    @discardableResult
    public static func requestPermission() -> Bool {
        #if os(macOS)
        return requestPermissionMacOS()
        #elseif os(Linux)
        return true
        #else
        return false
        #endif
    }

    /// Enumerate all shareable host displays and visible on-screen windows asynchronously
    /// without blocking Swift's cooperative thread pool.
    public static func listCaptureSources() async throws -> ANAHostCaptureSources {
        #if os(macOS)
        return try await listCaptureSourcesMacOS()
        #elseif os(Linux)
        return try await listCaptureSourcesLinux()
        #else
        return ANAHostCaptureSources(
            displays: [],
            windows: [],
            backend: "unsupported (WASI)",
            permissionGranted: false
        )
        #endif
    }

    /// Resolve a requested `ANAHostCaptureTarget` against an enumerated `ANAHostCaptureSources` snapshot.
    public static func resolveTarget(
        _ target: ANAHostCaptureTarget,
        in sources: ANAHostCaptureSources
    ) throws -> ANAResolvedCaptureTarget {
        switch target {
        case .display(let index):
            let clamped = max(1, index)
            if let match = sources.displays.first(where: { $0.index == clamped }) {
                return ANAResolvedCaptureTarget(
                    display: match,
                    width: match.width,
                    height: match.height,
                    label: match.name
                )
            }
            if let first = sources.displays.first, clamped == 1 {
                return ANAResolvedCaptureTarget(
                    display: first,
                    width: first.width,
                    height: first.height,
                    label: first.name
                )
            }
            throw ANAHostCaptureError.sourceNotFound(
                "Display \(clamped) not found (\(sources.displays.count) display(s) available)."
            )

        case .displayNamed(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numeric = Int(trimmed) {
                return try resolveTarget(.display(index: numeric), in: sources)
            }
            let lower = trimmed.lowercased()
            if let exact = sources.displays.first(where: {
                $0.nativeID.lowercased() == lower || $0.name.lowercased() == lower
            }) {
                return ANAResolvedCaptureTarget(
                    display: exact,
                    width: exact.width,
                    height: exact.height,
                    label: exact.name
                )
            }
            if let partial = sources.displays.first(where: {
                $0.nativeID.lowercased().contains(lower) || $0.name.lowercased().contains(lower)
            }) {
                return ANAResolvedCaptureTarget(
                    display: partial,
                    width: partial.width,
                    height: partial.height,
                    label: partial.name
                )
            }
            throw ANAHostCaptureError.sourceNotFound("Display '\(trimmed)' not found.")

        case .windowID(let rawID):
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            if let exact = sources.windows.first(where: { $0.id.lowercased() == lower }) {
                return ANAResolvedCaptureTarget(
                    window: exact,
                    width: exact.width,
                    height: exact.height,
                    label: exact.displayName
                )
            }
            if let numeric = UInt32(trimmed), numeric > 0,
               let byNum = sources.windows.first(where: { $0.windowID == numeric }) {
                return ANAResolvedCaptureTarget(
                    window: byNum,
                    width: byNum.width,
                    height: byNum.height,
                    label: byNum.displayName
                )
            }
            throw ANAHostCaptureError.sourceNotFound("Window ID '\(trimmed)' not found.")

        case .windowTitle(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ANAHostCaptureError.sourceNotFound("Window title query cannot be empty.")
            }
            let lower = trimmed.lowercased()
            // Allow passing a numeric/hex ID via `--window` seamlessly.
            if let byID = sources.windows.first(where: { $0.id.lowercased() == lower }) {
                return ANAResolvedCaptureTarget(
                    window: byID,
                    width: byID.width,
                    height: byID.height,
                    label: byID.displayName
                )
            }
            if let match = sources.windows.first(where: {
                $0.displayName.lowercased().contains(lower)
                    || $0.title.lowercased().contains(lower)
                    || $0.appName.lowercased().contains(lower)
            }) {
                return ANAResolvedCaptureTarget(
                    window: match,
                    width: match.width,
                    height: match.height,
                    label: match.displayName
                )
            }
            throw ANAHostCaptureError.sourceNotFound(
                "No visible window matching '\(trimmed)'. Run --list-sources to see available windows."
            )
        }
    }

    /// Start a real-time native capture stream (`SCStream` on macOS, `grim` PPM / `ffmpeg` X11 on Linux)
    /// yielding GPU/pipeline-scaled `ANARGBAImage` frames at `configuration.framesPerSecond`.
    public static func startStream(
        configuration: ANAHostCaptureConfiguration = ANAHostCaptureConfiguration()
    ) async throws -> ANAHostCaptureStream {
        #if os(macOS)
        return try await startStreamMacOS(configuration: configuration)
        #elseif os(Linux)
        return try await startStreamLinux(configuration: configuration)
        #else
        throw ANAHostCaptureError.unsupportedPlatform(
            "Host screen streaming is unavailable on WASI; pass a decoded ANARGBAImage or PNG/PPM buffer."
        )
        #endif
    }

    /// Capture a single RGBA frame from a host display or window (`SCScreenshotManager` on macOS,
    /// `grim -t ppm` / `import ppm:-` / `ffmpeg` on Linux).
    public static func captureFrame(
        target: ANAHostCaptureTarget = .display(index: 1),
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        showsCursor: Bool = true
    ) async throws -> ANARGBAImage {
        #if os(macOS)
        return try await captureFrameMacOS(
            target: target,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            showsCursor: showsCursor
        )
        #elseif os(Linux)
        return try await captureFrameLinux(
            target: target,
            maxWidth: maxWidth,
            maxHeight: maxHeight
        )
        #else
        throw ANAHostCaptureError.unsupportedPlatform(
            "Host display capture is unavailable on WASI; pass a decoded ANARGBAImage or PNG/PPM buffer."
        )
        #endif
    }

    /// Convenience single-frame capture for a 1-based host display index (`1` = primary display).
    public static func captureDisplay(
        displayIndex: Int = 1,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil
    ) async throws -> ANARGBAImage {
        try await captureFrame(
            target: .display(index: max(1, displayIndex)),
            maxWidth: maxWidth,
            maxHeight: maxHeight
        )
    }
}
