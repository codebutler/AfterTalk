// HeadlessCaptureConfig.swift
// SwiftImGui
//
// Automatic headless offscreen Metal capture detection, Retina backing scale,
// offscreen MTLTexture descriptor construction, and BGRA8 PNG writeback.

import Foundation

#if os(macOS)
import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
#endif

/// Configuration and Metal offscreen helpers for 100% headless screenshot capture
/// and idle-purity verification.
///
/// When `AFTERTALK_CAPTURE_DIR` is non-empty or `AFTERTALK_IDLE_PURITY_CHECK=1`
/// (unless explicitly opted out with `AFTERTALK_VISIBLE_CAPTURE=1`), macOS runs
/// with `NSApplication.ActivationPolicy.prohibited`, zero `NSWindow` instances,
/// no Dock icon, no menu bar takeover, and renders directly into 2× Retina
/// offscreen `MTLTexture` targets.
public enum HeadlessCaptureConfig {
    /// Fixed 2× Retina backing scale used in headless offscreen Metal mode so
    /// captured screenshots are pixel-exact Retina resolution even on headless CI
    /// or non-Retina displays.
    public static let headlessRetinaScale: Float = 2.0

    /// Fast frame tick interval used in headless mode (120 Hz, independent of
    /// display vsync / `CVDisplayLink` / `CAMetalLayer.nextDrawable()`).
    public static let headlessFrameInterval: TimeInterval = 1.0 / 120.0

    /// Returns `true` when automated screenshot capture (`AFTERTALK_CAPTURE_DIR`)
    /// or idle-purity checking (`AFTERTALK_IDLE_PURITY_CHECK=1`) is active,
    /// regardless of whether visible windows were requested.
    public static func isCaptureOrCheckActive(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let hasCaptureDir = environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false
        let isIdlePurity = environment["AFTERTALK_IDLE_PURITY_CHECK"] == "1"
        return hasCaptureDir || isIdlePurity
    }

    /// Returns `true` when macOS should run in 100% headless offscreen Metal mode
    /// (zero visible windows, `.prohibited` activation policy, no focus steal).
    ///
    /// Active automatically whenever `AFTERTALK_CAPTURE_DIR` is non-empty or
    /// `AFTERTALK_IDLE_PURITY_CHECK=1`, unless explicitly opted out via
    /// `AFTERTALK_VISIBLE_CAPTURE=1`.
    public static func isHeadlessCaptureMode(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isCaptureOrCheckActive(environment: environment) else {
            return false
        }
        return environment["AFTERTALK_VISIBLE_CAPTURE"] != "1"
    }

    /// Computes the backing scale factor for the application:
    /// always `2.0` (`headlessRetinaScale`) in headless capture mode, or
    /// `max(1.0, screenScale)` in normal interactive mode.
    public static func effectiveBackingScale(
        screenScale: Float,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Float {
        if isHeadlessCaptureMode(environment: environment) {
            return headlessRetinaScale
        }
        return max(1.0, screenScale)
    }

    #if os(macOS)
    /// Builds a Metal 2D texture descriptor suitable for offscreen ImGui rendering
    /// and direct CPU PNG readback.
    ///
    /// - Uses `.bgra8Unorm` pixel format and `[.renderTarget, .shaderRead]` usage.
    /// - Uses `.shared` storage on unified-memory GPUs (Apple Silicon / integrated)
    ///   and `.managed` on discrete GPUs (paired with `synchronizeTextureIfManaged`).
    public static func makeOffscreenTextureDescriptor(
        logicalWidth: Float,
        logicalHeight: Float,
        scale: Float = headlessRetinaScale,
        hasUnifiedMemory: Bool = true
    ) -> MTLTextureDescriptor {
        let clampedScale = max(1.0, scale)
        let pixelW = max(1, Int(roundf(max(1.0, logicalWidth) * clampedScale)))
        let pixelH = max(1, Int(roundf(max(1.0, logicalHeight) * clampedScale)))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pixelW,
            height: pixelH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = hasUnifiedMemory ? .shared : .managed
        return desc
    }

    /// Synchronizes a `.managed` offscreen render target to CPU memory before readback.
    /// No-op on `.shared` unified-memory textures (Apple Silicon).
    public static func synchronizeTextureIfManaged(
        _ texture: any MTLTexture,
        commandBuffer: any MTLCommandBuffer
    ) {
        guard texture.storageMode == .managed,
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            return
        }
        blit.synchronize(resource: texture)
        blit.endEncoding()
    }

    /// Reads back a completed `.bgra8Unorm` CPU-accessible `MTLTexture` and writes it as a PNG.
    @discardableResult
    public static func writeBGRA8Texture(_ texture: any MTLTexture, to path: String) -> Bool {
        let width = texture.width
        let height = texture.height
        guard width > 0, height > 0 else { return false }

        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        )
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            fputs("Framebuffer capture: could not build CGImage\n", stderr)
            return false
        }

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            fputs("Framebuffer capture: could not create PNG destination\n", stderr)
            return false
        }
        CGImageDestinationAddImage(dest, image, nil)
        if CGImageDestinationFinalize(dest) {
            fputs("Wrote framebuffer capture to \(path)\n", stderr)
            return true
        } else {
            fputs("Framebuffer capture: PNG finalize failed\n", stderr)
            return false
        }
    }
    #endif
}
