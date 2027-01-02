// PlatformBridge.swift
// AfterTalkGUI
//
// Shared platform-abstraction facade, capability flags, and window placement roles.
// Platform-specific implementations live in `PlatformBridge+Native.swift` (macOS/Linux)
// and `WASI/PlatformBridge+WASI.swift` (WebAssembly browser host) so shared screens,
// dialogs, models, and AppState contain zero `#if os(WASI)` guards.

import Foundation
import CImGui
import SwiftImGui
import ClassicMacFormats
import Utilities

/// Cross-platform state for the "Launch automatically at login" toggle.
enum LoginItemState: Equatable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable(String)

    var isEnabled: Bool {
        self == .enabled || self == .requiresApproval
    }
}

/// Which window it is, to choose where it opens when all windows share one canvas.
///
/// Logical desktop window role used by single-canvas hosts (such as WebAssembly) to choose
/// non-overlapping initial window placement, while native multi-window hosts return `nil`.
enum DesktopWindowRole {
    case mainChooser
    case fileBrowser(openIndex: Int)
    case textViewer
    case resourceViewer
}

/// Static runtime capability flags describing host platform features.
/// Implemented in `PlatformBridge+Native.swift` and `WASI/PlatformBridge+WASI.swift`.
enum PlatformCapabilities {
    static var isBrowserHosted: Bool { PlatformBridge.isBrowserHosted }
    static var supportsLocalNetworkDiscovery: Bool { PlatformBridge.supportsLocalNetworkDiscovery }
    static var supportsMCP: Bool { PlatformBridge.supportsMCP }
    static var skipsSetupWizardByDefault: Bool { PlatformBridge.skipsSetupWizardByDefault }
    static var supportsDesktopServices: Bool { PlatformBridge.supportsDesktopServices }
    static var supportsSNTP: Bool { PlatformBridge.supportsSNTP }
    static var supportsAirPrintBridge: Bool { PlatformBridge.supportsAirPrintBridge }
    static var supportsPrivilegedHelper: Bool { PlatformBridge.supportsPrivilegedHelper }
    static var supportsSoftwareUpdates: Bool { PlatformBridge.supportsSoftwareUpdates }
}

/// What the app needs from the operating system or the browser.
///
/// Shared facade for OS/host integration (clipboard, file pickers/downloads, URL opening,
/// PNG encoding/decoding, resource loading, appearance, and transport factories).
@MainActor
enum PlatformBridge {
    /// Save an exported binary payload either via the OS Save panel (native) or a browser
    /// download (WASI). A write failure is reported through `reportFileError`.
    /// `completion` gets `true` once the file is written and `false` after a failure or Cancel.
    static func exportFile(
        title: String, defaultName: String, data: Data, completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        if PlatformCapabilities.isBrowserHosted {
            let saved = write(data, to: URL(fileURLWithPath: "/\(defaultName)"))
            completion?(saved)
            return
        }
        chooseSaveURLAsync(title: title, defaultName: defaultName) { url in
            let saved = url.map { write(data, to: $0) } ?? false
            completion?(saved)
        }
    }

    /// Saves a picture as a PNG file. It is the one that was there when the user asked, whatever is shown by the
    /// time the file is chosen.
    static func exportPNG(title: String, defaultName: String, rgba: [UInt8], width: Int, height: Int) {
        guard let png = MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height) else {
            reportFileError?("The picture could not be made into a PNG file.")
            return
        }
        exportFile(title: title, defaultName: defaultName, data: png)
    }

    /// Shows file panel and export failures. Set by `AppState`.
    static var reportFileError: ((String) -> Void)?

    private static func write(_ data: Data, to url: URL) -> Bool {
        do {
            try writeExportFile(data: data, to: url)
            return true
        } catch {
            reportFileError?("\"\(url.lastPathComponent)\" could not be saved: \(error.localizedDescription)")
            return false
        }
    }

    /// Reads the host OS/browser clipboard into a unified ``MacClipboardContent`` snapshot
    /// containing UTF-8 text and/or PNG image data.
    static func readClipboardContent() -> MacClipboardContent? {
        let text = readClipboardText()
        let png = readClipboardImagePNG()
        let nonEmptyText = (text?.isEmpty == false) ? text : nil
        guard nonEmptyText != nil || png != nil else { return nil }
        var width: Int?
        var height: Int?
        if let png, let decoded = try? MacPNGDecoder.decode(png) {
            width = decoded.width
            height = decoded.height
        }
        return MacClipboardContent(
            text: nonEmptyText,
            pngImage: png,
            imageWidth: width,
            imageHeight: height
        )
    }

    /// Puts what was on a Classic Mac's clipboard on the clipboard here, and returns a status text on the result.
    ///
    /// The clipboard takes PNG images only. A JPEG is converted by the system or the browser; on Linux there is no
    /// decoder for it. Nothing changes when there is nothing that can be put on the clipboard.
    static func writeClipboardContent(_ content: MacClipboardContent) async -> String {
        var png = content.pngImage
        // The file says itself how large it is, whatever the picture around it says.
        if png == nil, let jpeg = content.jpegImage, let size = JPEGFrame.size(of: jpeg),
           size.width <= MacPICTDecoder.maxPixels / size.height, let image = await decodeImageAsync(jpeg) {
            png = MacIconParser.encodePNG(rgba: Data(image.rgba), width: image.width, height: image.height)
        }
        // Here there was no decoder for a JPEG beside other content, so the picture has a box in its place.
        if png != nil, let pict = content.rawFlavors.first(where: { $0.type == MacScrapFlavor.typePICT }),
           let drawn = await PICTImages.draw(in: pict.data) {
            png = MacIconParser.encodePNG(rgba: Data(drawn.rgba), width: drawn.width, height: drawn.height)
        }
        let isImageMissing = png == nil && content.jpegImage != nil
        guard content.text != nil || png != nil else {
            return isImageMissing ? "The JPEG image can't be copied here" : "Nothing that can be copied here"
        }
        let isImageStored = writeClipboard(text: content.text, pngImage: png)
        if png != nil, !isImageStored {
            guard let text = content.text else { return "The image can't be copied here" }
            return "Pulled text (\(text.count) chars), the image can't be copied here"
        }
        if isImageMissing, let text = content.text {
            return "Pulled text (\(text.count) chars), the JPEG image can't be copied here"
        }
        return "Pulled \(content.summaryDescription)"
    }
}
