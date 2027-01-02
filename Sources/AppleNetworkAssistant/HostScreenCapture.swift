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

public import Foundation
import Utilities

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
    /// Pixels of `width` per unit of the coordinates that windows and `x`/`y` use: 2 for a doubled display whose size
    /// is given in real pixels, 1 where the size is in the same units.
    public let scale: Double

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
        isPrimary: Bool? = nil,
        scale: Double = 1
    ) {
        self.scale = scale > 0 ? scale : 1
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
        // The largest picture the protocol code accepts is a limit like the caller's: a wider screen is made
        // smaller in both directions, not squeezed in one.
        let limitW = max(2, min(ANAConstants.maxScreenDimension, maxWidth ?? .max))
        let limitH = max(2, min(ANAConstants.maxScreenDimension, maxHeight ?? .max))
        let scale = min(1.0, Double(limitW) / Double(srcW), Double(limitH) / Double(srcH))

        let rawW = max(2, Int((Double(srcW) * scale).rounded()))
        let rawH = max(2, Int((Double(srcH) * scale).rounded()))
        let evenW = max(2, min(limitW, rawW & ~1))
        let clampedH = max(2, min(limitH, rawH))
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

// MARK: - Pure-Swift Strict-Memory-Safe PNG Decoder (Delegates to Utilities.MacPNGDecoder)

/// Reads PNG pictures with the shared `MacPNGDecoder` of Utilities.
public enum ANAPNGDecoder {
    /// Decode a PNG byte buffer into a straight-alpha RGBA8888 `ANARGBAImage`.
    public static func decode(_ data: Data) throws -> ANARGBAImage {
        let decoded: DecodedPNGImage
        do {
            decoded = try MacPNGDecoder.decode(data, maxDimension: ANAConstants.maxScreenDimension)
        } catch let err as MacPNGDecodeError {
            switch err {
            case .invalidPNG(let reason):
                throw ANAHostCaptureError.invalidPNG(reason)
            }
        }
        do {
            return try ANARGBAImage(width: decoded.width, height: decoded.height, rgba: decoded.rgba)
        } catch {
            throw ANAHostCaptureError.invalidPNG("\(error)")
        }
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
}
