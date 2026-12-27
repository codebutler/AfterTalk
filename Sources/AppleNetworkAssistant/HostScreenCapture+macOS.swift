// HostScreenCapture+macOS.swift
// AppleNetworkAssistant
//
// Native macOS real-time screen & window capture powered by Apple `ScreenCaptureKit`
// (`SCShareableContent`, `SCStream`, `SCStreamConfiguration`, `SCContentFilter`,
// `SCScreenshotManager`) with GPU hardware downscaling directly to the target Classic Mac
// resolution and zero-disk-I/O in-memory `CVPixelBuffer` (32BGRA) -> `ANARGBAImage` conversion.
//
// Concurrency & strict-memory-safety (`AGENTS.md`):
// - `SCStreamOutput` callbacks execute strictly on a dedicated serial `DispatchQueue`,
//   never blocking Swift's cooperative thread pool.
// - All `CVPixelBufferGetBaseAddress` and `CGContext` raw pointer operations are isolated
//   in `@unsafe` helpers using `#if compiler(>=6.4)` guards so Swift 6.2, Swift 6.3.3 (macOS CI),
//   and Swift 6.4+ compile with zero warnings under `.strictMemorySafety()` + `-warnings-as-errors`.

#if os(macOS)
import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit

// MARK: - macOS Permission & Display Helpers

extension ANAHostScreenCapture {
    /// Excluded system/chrome owning app names filtered out of user-facing window pickers.
    private static let excludedMacOSWindowApps: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "Notification Center",
        "Wallpaper",
        "SystemUIServer",
        "Spotlight",
        "ScreenCapture",
    ]

    /// Actionable Screen Recording permission message for CLI, GUI, and MCP users.
    internal static let macOSPermissionMessage =
        "Grant Screen Recording access to AfterTalk (or your terminal) in "
        + "System Settings > Privacy & Security > Screen Recording, or share a PNG image with --image."

    /// Synchronous display listing via `CoreGraphics` for immediate UI hydration prior to async `SCShareableContent`.
    internal static func listDisplaysSyncMacOS() -> [ANAHostDisplay] {
        let mainID = CGMainDisplayID()
        let w = Int(CGDisplayPixelsWide(mainID))
        let h = Int(CGDisplayPixelsHigh(mainID))
        let label = (w > 0 && h > 0) ? "Main Display (\(w)×\(h))" : "Main Display"
        let bounds = CGDisplayBounds(mainID)
        return [
            ANAHostDisplay(
                index: 1,
                name: label,
                width: w,
                height: h,
                nativeID: String(mainID),
                x: Int(bounds.origin.x.rounded()),
                y: Int(bounds.origin.y.rounded()),
                isPrimary: true
            ),
        ]
    }

    /// Request Screen Recording permission via `CGRequestScreenCaptureAccess()`.
    internal static func requestPermissionMacOS() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Enumerate all shareable displays (`SCDisplay`) and visible on-screen windows (`SCWindow`)
    /// via `ScreenCaptureKit`.
    internal static func listCaptureSourcesMacOS() async throws -> ANAHostCaptureSources {
        // Initialize CoreGraphics / SkyLight in headless CLI/MCP binaries before touching ScreenCaptureKit
        // (avoids `CGS_REQUIRE_INIT` abort inside `SCContentFilter(desktopIndependentWindow:)`).
        _ = CGMainDisplayID()
        let hasPermission = CGPreflightScreenCaptureAccess()
        guard hasPermission else {
            // Avoid blocking on a hidden system TCC prompt during background UI enumeration;
            // return CoreGraphics display metadata with `permissionGranted: false`.
            return ANAHostCaptureSources(
                displays: listDisplaysSyncMacOS(),
                windows: [],
                backend: "ScreenCaptureKit",
                permissionGranted: false
            )
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            if !CGPreflightScreenCaptureAccess() {
                return ANAHostCaptureSources(
                    displays: listDisplaysSyncMacOS(),
                    windows: [],
                    backend: "ScreenCaptureKit",
                    permissionGranted: false
                )
            }
            throw mapSCError(error)
        }

        let mainDisplayID = CGMainDisplayID()
        let sortedDisplays = sortSCDisplays(content.displays, mainDisplayID: mainDisplayID)

        let displays: [ANAHostDisplay] = sortedDisplays.enumerated().map { offset, scDisplay in
            let isMain = scDisplay.displayID == mainDisplayID
            let pixelW = max(Int(CGDisplayPixelsWide(scDisplay.displayID)), scDisplay.width)
            let pixelH = max(Int(CGDisplayPixelsHigh(scDisplay.displayID)), scDisplay.height)
            let baseTitle = isMain ? "Main Display" : "Display \(offset + 1)"
            let label = (pixelW > 0 && pixelH > 0) ? "\(baseTitle) (\(pixelW)×\(pixelH))" : baseTitle
            return ANAHostDisplay(
                index: offset + 1,
                name: label,
                width: pixelW,
                height: pixelH,
                nativeID: String(scDisplay.displayID),
                x: Int(scDisplay.frame.origin.x.rounded()),
                y: Int(scDisplay.frame.origin.y.rounded()),
                isPrimary: isMain || offset == 0
            )
        }

        // Filter on-screen normal-layer application windows, skipping desktop wallpaper,
        // tiny utility overlays, and empty-title chrome.
        var windows: [ANAHostWindow] = []
        for scWin in content.windows {
            guard scWin.isOnScreen else { continue }
            guard scWin.windowLayer == 0 else { continue }
            let w = Int(scWin.frame.width.rounded())
            let h = Int(scWin.frame.height.rounded())
            guard w >= 80 && h >= 60 else { continue }

            let appName = (scWin.owningApplication?.applicationName ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (scWin.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !appName.isEmpty, !excludedMacOSWindowApps.contains(appName) else { continue }
            guard !title.isEmpty else { continue }

            let x = Int(scWin.frame.origin.x.rounded())
            let y = Int(scWin.frame.origin.y.rounded())
            let dispIdx = findContainingSCDisplayIndex(frame: scWin.frame, displays: sortedDisplays)
            windows.append(ANAHostWindow(
                id: String(scWin.windowID),
                windowID: scWin.windowID,
                title: title,
                appName: appName,
                x: x,
                y: y,
                width: w,
                height: h,
                displayIndex: dispIdx
            ))
        }

        // Keep window list stable and easy to scan in CLI/GUI pickers.
        windows.sort { a, b in
            let appCmp = a.appName.localizedCaseInsensitiveCompare(b.appName)
            if appCmp != .orderedSame { return appCmp == .orderedAscending }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }

        return ANAHostCaptureSources(
            displays: displays,
            windows: windows,
            backend: "ScreenCaptureKit",
            permissionGranted: true
        )
    }

    // MARK: - macOS Real-Time `SCStream` Capture

    /// Start a real-time GPU-scaled `ScreenCaptureKit` (`SCStream`) capture stream.
    internal static func startStreamMacOS(
        configuration: ANAHostCaptureConfiguration
    ) async throws -> ANAHostCaptureStream {
        _ = CGMainDisplayID()
        guard CGPreflightScreenCaptureAccess() else {
            throw ANAHostCaptureError.permissionDenied(macOSPermissionMessage)
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw mapSCError(error)
        }

        let resolved = try resolveSCFilter(target: configuration.target, content: content)
        let streamConfig = makeSCStreamConfiguration(
            sourceWidth: resolved.width,
            sourceHeight: resolved.height,
            configuration: configuration
        )

        let videoQueue = DispatchQueue(
            label: "com.codebutler.aftertalk.ana.screencapturekit.video",
            qos: .userInitiated
        )

        let controller = ANASCStreamController()
        let stream = AsyncThrowingStream<ANARGBAImage, any Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            controller.attach(continuation: continuation)
            continuation.onTermination = { _ in
                controller.stop()
            }
        }

        let scStream = SCStream(filter: resolved.filter, configuration: streamConfig, delegate: controller)
        controller.attach(stream: scStream)

        do {
            try scStream.addStreamOutput(controller, type: .screen, sampleHandlerQueue: videoQueue)
            try await scStream.startCapture()
        } catch {
            controller.stop()
            throw mapSCError(error)
        }

        return ANAHostCaptureStream(
            frames: stream,
            initialSourceSize: (resolved.width, resolved.height),
            backend: "ScreenCaptureKit",
            onStop: {
                controller.stop()
            }
        )
    }

    // MARK: - macOS One-Shot `SCScreenshotManager` Capture

    /// Capture a single GPU-scaled RGBA frame via `SCScreenshotManager.captureImage` (zero disk I/O).
    internal static func captureFrameMacOS(
        target: ANAHostCaptureTarget,
        maxWidth: Int?,
        maxHeight: Int?,
        showsCursor: Bool
    ) async throws -> ANARGBAImage {
        _ = CGMainDisplayID()
        guard CGPreflightScreenCaptureAccess() else {
            throw ANAHostCaptureError.permissionDenied(macOSPermissionMessage)
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        } catch {
            throw mapSCError(error)
        }

        let resolved = try resolveSCFilter(target: target, content: content)
        let cfg = makeSCStreamConfiguration(
            sourceWidth: resolved.width,
            sourceHeight: resolved.height,
            configuration: ANAHostCaptureConfiguration(
                target: target,
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                framesPerSecond: 1.0,
                showsCursor: showsCursor,
                queueDepth: 1
            )
        )

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: resolved.filter, configuration: cfg)
        } catch {
            throw mapSCError(error)
        }
        return try cgImageToRGBAImage(cgImage)
    }

    // MARK: - ScreenCaptureKit Filter & Configuration Builders

    private struct ResolvedSCFilter {
        let filter: SCContentFilter
        let width: Int
        let height: Int
    }

    private static func sortSCDisplays(_ displays: [SCDisplay], mainDisplayID: CGDirectDisplayID) -> [SCDisplay] {
        displays.sorted { a, b in
            let aMain = a.displayID == mainDisplayID
            let bMain = b.displayID == mainDisplayID
            if aMain != bMain { return aMain }
            if a.frame.origin.x != b.frame.origin.x { return a.frame.origin.x < b.frame.origin.x }
            return a.frame.origin.y < b.frame.origin.y
        }
    }

    private static func findContainingSCDisplayIndex(frame: CGRect, displays: [SCDisplay]) -> Int? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        for (offset, d) in displays.enumerated() where d.frame.contains(center) {
            return offset + 1
        }
        return displays.isEmpty ? nil : 1
    }

    private static func resolveSCFilter(
        target: ANAHostCaptureTarget,
        content: SCShareableContent
    ) throws -> ResolvedSCFilter {
        let mainID = CGMainDisplayID()
        let sortedDisplays = sortSCDisplays(content.displays, mainDisplayID: mainID)

        switch target {
        case .display(let index):
            let idx = max(1, index) - 1
            guard idx < sortedDisplays.count else {
                if sortedDisplays.isEmpty && CGDisplayIsAsleep(mainID) != 0 {
                    throw ANAHostCaptureError.captureFailed(
                        "No active displays available because the host display is asleep or locked. Wake the display or share an image with --image."
                    )
                }
                throw ANAHostCaptureError.sourceNotFound(
                    "Display \(index) not found (\(sortedDisplays.count) display(s) available)."
                )
            }
            let scDisplay = sortedDisplays[idx]
            let w = max(Int(CGDisplayPixelsWide(scDisplay.displayID)), scDisplay.width)
            let h = max(Int(CGDisplayPixelsHigh(scDisplay.displayID)), scDisplay.height)
            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            return ResolvedSCFilter(filter: filter, width: w, height: h)

        case .displayNamed(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if let numeric = Int(trimmed) {
                // Treat small integers as 1-based display index, large values as CGDirectDisplayID.
                if numeric >= 1 && numeric <= sortedDisplays.count {
                    return try resolveSCFilter(target: .display(index: numeric), content: content)
                }
                if let byCGID = sortedDisplays.first(where: { Int($0.displayID) == numeric }) {
                    let w = max(Int(CGDisplayPixelsWide(byCGID.displayID)), byCGID.width)
                    let h = max(Int(CGDisplayPixelsHigh(byCGID.displayID)), byCGID.height)
                    return ResolvedSCFilter(
                        filter: SCContentFilter(display: byCGID, excludingWindows: []),
                        width: w,
                        height: h
                    )
                }
            }
            let lower = trimmed.lowercased()
            if lower == "main" || lower == "main display" || lower == "primary" {
                return try resolveSCFilter(target: .display(index: 1), content: content)
            }
            for (offset, scDisplay) in sortedDisplays.enumerated() {
                let label = offset == 0 ? "main display" : "display \(offset + 1)"
                if String(scDisplay.displayID) == trimmed || label.contains(lower) {
                    let w = max(Int(CGDisplayPixelsWide(scDisplay.displayID)), scDisplay.width)
                    let h = max(Int(CGDisplayPixelsHigh(scDisplay.displayID)), scDisplay.height)
                    return ResolvedSCFilter(
                        filter: SCContentFilter(display: scDisplay, excludingWindows: []),
                        width: w,
                        height: h
                    )
                }
            }
            throw ANAHostCaptureError.sourceNotFound("Display '\(trimmed)' not found.")

        case .windowID(let rawID):
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let numericID = UInt32(trimmed),
                  let scWindow = content.windows.first(where: { $0.windowID == numericID }) else {
                throw ANAHostCaptureError.sourceNotFound("Window ID '\(trimmed)' not found.")
            }
            return makeWindowFilter(scWindow)

        case .windowTitle(let query):
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ANAHostCaptureError.sourceNotFound("Window query cannot be empty.")
            }
            if let numericID = UInt32(trimmed),
               let byID = content.windows.first(where: { $0.windowID == numericID }) {
                return makeWindowFilter(byID)
            }
            let lower = trimmed.lowercased()
            let matching = content.windows.first { win in
                guard win.isOnScreen && win.windowLayer == 0 else { return false }
                let app = (win.owningApplication?.applicationName ?? "").lowercased()
                let title = (win.title ?? "").lowercased()
                guard !title.isEmpty else { return false }
                let combined = "\(app) — \(title)"
                return combined.contains(lower) || title.contains(lower) || app.contains(lower)
            }
            guard let scWindow = matching else {
                throw ANAHostCaptureError.sourceNotFound(
                    "No visible window matching '\(trimmed)'. Run --list-sources to see available windows."
                )
            }
            return makeWindowFilter(scWindow)
        }
    }

    private static func makeWindowFilter(_ scWindow: SCWindow) -> ResolvedSCFilter {
        // Compute backing pixel dimensions accounting for Retina display scale factor when possible.
        let logicalW = max(2, Int(scWindow.frame.width.rounded()))
        let logicalH = max(2, Int(scWindow.frame.height.rounded()))
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let scale = max(1.0, Double(filter.pointPixelScale))
        let pixelW = max(2, Int((Double(logicalW) * scale).rounded()))
        let pixelH = max(2, Int((Double(logicalH) * scale).rounded()))
        return ResolvedSCFilter(filter: filter, width: pixelW, height: pixelH)
    }

    private static func makeSCStreamConfiguration(
        sourceWidth: Int,
        sourceHeight: Int,
        configuration: ANAHostCaptureConfiguration
    ) -> SCStreamConfiguration {
        let targetSize = ANAPixelConverter.computeCaptureSize(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maxWidth: configuration.maxWidth,
            maxHeight: configuration.maxHeight
        )
        let scConfig = SCStreamConfiguration()
        scConfig.width = targetSize.width
        scConfig.height = targetSize.height
        scConfig.pixelFormat = kCVPixelFormatType_32BGRA
        scConfig.scalesToFit = true
        scConfig.showsCursor = configuration.showsCursor
        scConfig.queueDepth = configuration.queueDepth
        scConfig.capturesAudio = false

        // Express minimumFrameInterval precisely in 1/600s ticks (covers fractional FPS like 0.5 / 2.5 cleanly).
        let clampedFPS = max(0.5, min(30.0, configuration.framesPerSecond))
        let frameTicks = max(1, Int64((600.0 / clampedFPS).rounded()))
        scConfig.minimumFrameInterval = CMTime(value: frameTicks, timescale: 600)
        return scConfig
    }

    private static func mapSCError(_ error: any Error) -> ANAHostCaptureError {
        let nsError = error as NSError
        // `SCStreamErrorDomain` code -3801 (`userDeclined`) indicates Screen Recording permission denied.
        if nsError.domain == SCStreamErrorDomain && nsError.code == SCStreamError.userDeclined.rawValue {
            return .permissionDenied(macOSPermissionMessage)
        }
        if nsError.domain == SCStreamErrorDomain && CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            return .captureFailed(
                "\(error.localizedDescription) (host display appears asleep or locked; wake the display or pass --image <png>)"
            )
        }
        return .captureFailed(error.localizedDescription)
    }

    /// Render a `CGImage` into a tightly-packed opaque straight-alpha RGBA8888 `ANARGBAImage`
    /// in sRGB/device RGB space via `CGContext` (zero disk I/O, strict-memory-safe).
    private static func cgImageToRGBAImage(_ cgImage: CGImage) throws -> ANARGBAImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw ANAHostCaptureError.captureFailed("Captured CGImage has empty dimensions \(width)x\(height)")
        }
        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0xFF, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue

        let rendered: Bool = unsafe ANAPixelConverter.withMutableByteBufferCompat(&rgba) { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = unsafe CGContext(
                    data: ptr,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else {
            throw ANAHostCaptureError.captureFailed("Failed to create RGBA CGContext for captured frame")
        }
        return try ANARGBAImage(width: width, height: height, rgba: rgba)
    }
}

// MARK: - `SCStreamOutput` & `SCStreamDelegate` Bridge

/// Thread-safe bridge delivering `SCStream` GPU-scaled `CVPixelBuffer` frames onto an
/// `AsyncThrowingStream<ANARGBAImage, any Error>` without ever touching Swift's cooperative pool.
private final class ANASCStreamController: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation?
    private var scStream: SCStream?
    private var stopped = false

    func attach(continuation: AsyncThrowingStream<ANARGBAImage, any Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        let alreadyStopped = stopped
        lock.unlock()
        if alreadyStopped {
            continuation.finish()
        }
    }

    func attach(stream: SCStream) {
        lock.lock()
        self.scStream = stream
        lock.unlock()
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let cont = continuation
        continuation = nil
        let stream = scStream
        scStream = nil
        lock.unlock()

        cont?.finish()
        if let stream {
            // Tear down SCStream asynchronously on ScreenCaptureKit's completion path.
            stream.stopCapture { _ in }
        }
    }

    // MARK: SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }

        // Check `SCStreamFrameInfo.status`: only deliver `.complete` frames (skip `.idle`/`.blank`/`.suspended`).
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first,
           let statusRaw = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let image = try? convertPixelBufferToRGBA(pixelBuffer) else { return }

        lock.lock()
        let cont = stopped ? nil : continuation
        lock.unlock()
        cont?.yield(image)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let cont = continuation
        continuation = nil
        scStream = nil
        lock.unlock()

        cont?.finish(throwing: ANAHostCaptureError.captureFailed(error.localizedDescription))
    }

    /// Lock a `CVPixelBuffer` (`kCVPixelFormatType_32BGRA`) read-only and convert its bytes
    /// directly into an `ANARGBAImage` respecting arbitrary `CVPixelBufferGetBytesPerRow` stride.
    private func convertPixelBufferToRGBA(_ pixelBuffer: CVPixelBuffer) throws -> ANARGBAImage {
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else {
            throw ANAHostCaptureError.captureFailed("CVPixelBufferLockBaseAddress failed (\(lockResult))")
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dataSize = CVPixelBufferGetDataSize(pixelBuffer)
        let effectiveBytes = max(dataSize, bytesPerRow * height)

        guard let baseAddr = unsafe CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw ANAHostCaptureError.captureFailed("CVPixelBuffer base address is nil")
        }
        return try unsafe ANAPixelConverter.convertBGRAPointer(
            baseAddress: baseAddr,
            byteCount: effectiveBytes,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
    }
}
#endif // os(macOS)
