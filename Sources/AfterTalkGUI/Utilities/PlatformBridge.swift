// PlatformBridge.swift
// AfterTalkGUI
//
// Cross-platform OS utilities (clipboard, file pickers, URL opening, PNG decoding, xattrs, exit).
// Uses AppKit/CoreGraphics/Darwin on macOS and SDL3/libpng/xdg-open/Glibc on Linux.

import Foundation
import AfterTalkClient
import CImGui
import SwiftImGui
#if os(macOS)
import AppKit
import Darwin
import ServiceManagement
import UserNotifications
#elseif os(Linux)
import Glibc
#endif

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

@MainActor
enum PlatformBridge {
    /// Query whether AfterTalk is registered to launch automatically at login.
    static func loginItemState() -> LoginItemState {
        #if os(macOS)
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return .unavailable("Available when running AfterTalk.app (bundled app).")
        }
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered, .notFound:
            return .disabled
        @unknown default:
            return .disabled
        }
        #elseif os(Linux)
        let desktopFile = linuxAutostartFileURL()
        return FileManager.default.fileExists(atPath: desktopFile.path) ? .enabled : .disabled
        #else
        return .unavailable("Not supported on this platform.")
        #endif
    }

    /// Register or unregister AfterTalk as a login item (macOS SMAppService / Linux XDG autostart).
    static func setLaunchAtLogin(_ enabled: Bool) throws -> LoginItemState {
        #if os(macOS)
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return .unavailable("Move or build AfterTalk.app to enable Launch at Login.")
        }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
        return loginItemState()
        #elseif os(Linux)
        let fileURL = linuxAutostartFileURL()
        if enabled {
            let dirURL = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let execPath = ProcessInfo.processInfo.arguments.first ?? "AfterTalkGUI"
            let desktopContent = """
            [Desktop Entry]
            Type=Application
            Name=AfterTalk
            Comment=Classic Mac AppleTalk & AFP Suite
            Exec=\(execPath)
            Icon=aftertalk
            Terminal=false
            X-GNOME-Autostart-enabled=true
            """
            try desktopContent.write(to: fileURL, atomically: true, encoding: .utf8)
            return .enabled
        } else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return .disabled
        }
        #else
        return .unavailable("Not supported on this platform.")
        #endif
    }

    #if os(Linux)
    private static func linuxAutostartFileURL() -> URL {
        let configHome: URL = {
            if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
                return URL(fileURLWithPath: xdg, isDirectory: true)
            }
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config", isDirectory: true)
        }()
        return configHome
            .appendingPathComponent("autostart", isDirectory: true)
            .appendingPathComponent("aftertalk.desktop")
    }
    #endif

    /// Copy plain text to the system clipboard.
    static func copyToClipboard(_ text: String) {
        #if os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        #else
        text.withCString { ptr in
            CImGui_SetClipboardText(ptr)
        }
        #endif
    }

    /// Post a native desktop notification (macOS / Linux notify-send) when a P2P request or approval arrives.
    static func postNotification(title: String, body: String) {
        #if os(macOS)
        // Works both in bundled .app and unbundled `swift run` builds without requiring notification entitlements
        let escapedTitle = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try? process.run()
        #elseif os(WASI)
        // Browser notifications are skipped to avoid permission prompts.
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["notify-send", "--app-name=AfterTalk", title, body]
        try? process.run()
        #endif
    }

    /// Open a file URL or web URL using the host desktop handler.
    ///
    /// On Linux (including Omarchy / Hyprland / Sway), delegates to freedesktop
    /// `xdg-open(1)` with detached stdio so graphical file managers opening
    /// FUSE-mounted AFP directories never block on or pollute AfterTalk's
    /// terminal streams.
    static func openURL(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif os(WASI)
        WASIAssetRegistry.openURL(url.absoluteString)
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: LinuxDesktopOpenCommand.executablePath)
        process.arguments = LinuxDesktopOpenCommand.arguments(for: url)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        #endif
    }

    /// Reveal a file in macOS Finder (or open its containing folder in the Linux file manager).
    static func revealInFileManager(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #elseif os(WASI)
        _ = url
        #else
        openURL(url.deletingLastPathComponent())
        #endif
    }

    /// Present an OS open panel to choose files or directories.
    static func chooseOpenURLs(
        title: String,
        prompt: String? = nil,
        canChooseFiles: Bool = true,
        canChooseDirectories: Bool = false,
        allowsMultipleSelection: Bool = false
    ) -> [URL] {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = title
        if let prompt { panel.prompt = prompt }
        panel.canChooseFiles = canChooseFiles
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = allowsMultipleSelection
        return panel.runModal() == .OK ? panel.urls : []
        #elseif os(WASI)
        return []
        #else
        return runZenityFileDialog(
            title: title,
            isSave: false,
            directoryOnly: canChooseDirectories && !canChooseFiles,
            multiple: allowsMultipleSelection,
            defaultName: nil
        )
        #endif
    }

    /// Present an OS save panel to choose a single destination path.
    static func chooseSaveURL(title: String, defaultName: String) -> URL? {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultName
        return panel.runModal() == .OK ? panel.url : nil
        #elseif os(WASI)
        return nil
        #else
        return runZenityFileDialog(
            title: title,
            isSave: true,
            directoryOnly: false,
            multiple: false,
            defaultName: defaultName
        ).first
        #endif
    }

    /// Decode raw PNG bytes into RGBA8888 pixel buffer.
    nonisolated static func decodePNG(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        #if os(macOS)
        guard let image = NSImage(data: data),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (rgba, width, height)
        #elseif os(WASI)
        return nil
        #else
        var w: Int32 = 0
        var h: Int32 = 0
        guard let rawPtr = data.withUnsafeBytes({ buf -> UnsafeMutablePointer<UInt8>? in
            guard let base = buf.baseAddress else { return nil }
            return CImGui_DecodePNG(base, buf.count, &w, &h)
        }) else {
            return nil
        }
        defer { CImGui_FreeBuffer(rawPtr) }
        let width = Int(w), height = Int(h)
        guard width > 0, height > 0 else { return nil }
        let count = width * height * 4
        let rgba = Array(UnsafeBufferPointer(start: rawPtr, count: count))
        return (rgba, width, height)
        #endif
    }

    /// Decode any image data supported by the platform (PNG/JPEG/GIF/TIFF/BMP on macOS; PNG on Linux).
    nonisolated static func decodeImage(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        #if os(macOS)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (rgba, width, height)
        #else
        return decodePNG(data)
        #endif
    }

    /// Encode and write an RGBA8888 pixel buffer to a PNG file on disk (macOS ImageIO / Linux libpng).
    @discardableResult
    nonisolated static func writePNG(rgba: [UInt8], width: Int, height: Int, to url: URL) -> Bool {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return false }
        #if os(macOS)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let data = Data(rgba.prefix(width * height * 4))
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination)
        #elseif os(WASI)
        return false
        #else
        return url.path.withCString { pathPtr in
            rgba.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return false }
                return CImGui_WritePNG(pathPtr, base, Int32(width), Int32(height), false)
            }
        }
        #endif
    }

    /// Read a macOS extended attribute (returns nil on Linux).
    nonisolated static func readXattr(_ path: String, name: String) -> Data? {
        #if os(macOS)
        let sz = getxattr(path, name, nil, 0, 0, 0)
        guard sz > 0 else { return nil }
        var buf = Data(count: sz)
        let n = buf.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, ptr.count, 0, 0)
        }
        guard n > 0 else { return nil }
        return n < sz ? buf.prefix(n) : buf
        #else
        return nil
        #endif
    }

    /// Write a macOS extended attribute (no-op on Linux).
    nonisolated static func writeXattr(_ path: String, name: String, data: Data) {
        #if os(macOS)
        data.withUnsafeBytes { ptr in
            _ = setxattr(path, name, ptr.baseAddress, ptr.count, 0, 0)
        }
        #endif
    }

    /// Terminate immediately (used by automated screenshot capture).
    nonisolated static func exitProcess(_ code: Int32) -> Never {
        #if os(macOS)
        Darwin._exit(code)
        #elseif os(WASI)
        fatalError("exitProcess(\(code))")
        #else
        Glibc._exit(code)
        #endif
    }

    /// True when the AfterTalkGUI application is currently active in the foreground.
    /// Uses `NSApp.isActive` on macOS and `NativeWindowManager.shared.isAppActive`
    /// (`LinuxNativeWindowHost`'s SDL3 focus state) on Linux.
    static var isAppActive: Bool {
        #if os(macOS)
        if HeadlessCaptureConfig.isHeadlessCaptureMode() {
            return true
        }
        return NSApp?.isActive ?? NativeWindowManager.shared.isAppActive
        #elseif os(WASI)
        return WASIAssetRegistry.isBrowserFocused
        #else
        return NativeWindowManager.shared.isAppActive
        #endif
    }

    /// Fire a non-intrusive native OS notification when the app is in the background.
    /// Never steals focus or blocks the UI thread.
    static func postBackgroundNotification(title: String, body: String) {
        guard !HeadlessCaptureConfig.isCaptureOrCheckActive(), !isAppActive else { return }
        #if os(macOS)
        // Gentle Dock attention request (never steals focus; safe even when unbundled).
        NSApp?.requestUserAttention(.informationalRequest)

        // UNUserNotificationCenter requires a real app bundle identifier; calling `.current()`
        // in an unbundled SwiftPM debug executable throws an ObjC exception.
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "aftertalk.servermsg.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
        #elseif os(WASI)
        _ = (title, body)
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["notify-send", "--app-name=AfterTalk", title, body]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        #endif
    }

    // MARK: - System Appearance (Light / Dark Mode)

    /// Syncs native OS chrome (menus, alerts, file pickers) with the chosen appearance mode.
    static func applyNativeAppearance(_ mode: AppearanceMode) {
        #if os(macOS)
        switch mode {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        #endif
    }

    /// Returns true if the host desktop environment currently prefers Dark Mode.
    static func systemPrefersDarkMode() -> Bool {
        #if os(macOS)
        if NSApp.appearance == nil {
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle")?
            .caseInsensitiveCompare("Dark") == .orderedSame
        #elseif os(WASI)
        return WASIAssetRegistry.systemPrefersDark
        #else
        if let gtkTheme = ProcessInfo.processInfo.environment["GTK_THEME"],
           gtkTheme.lowercased().contains("dark") {
            return true
        }
        let scheme = runQuickOutput("/usr/bin/env", arguments: ["gsettings", "get", "org.gnome.desktop.interface", "color-scheme"])
        if scheme.lowercased().contains("prefer-dark") {
            return true
        }
        let theme = runQuickOutput("/usr/bin/env", arguments: ["gsettings", "get", "org.gnome.desktop.interface", "gtk-theme"])
        if theme.lowercased().contains("dark") {
            return true
        }
        return false
        #endif
    }

    /// Returns the host desktop's current accent color as sRGB bytes.
    static func systemAccentRGB() -> (UInt8, UInt8, UInt8) {
        #if os(macOS)
        var rgb: (UInt8, UInt8, UInt8) = (0x00, 0x7A, 0xFF)
        let resolve = {
            if let srgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                let r = UInt8(max(0, min(255, Int((srgb.redComponent * 255.0).rounded()))))
                let g = UInt8(max(0, min(255, Int((srgb.greenComponent * 255.0).rounded()))))
                let b = UInt8(max(0, min(255, Int((srgb.blueComponent * 255.0).rounded()))))
                rgb = (r, g, b)
            }
        }
        if let aqua = NSAppearance(named: .aqua) {
            aqua.performAsCurrentDrawingAppearance(resolve)
        } else {
            resolve()
        }
        return rgb
        #elseif os(WASI)
        return (0x99, 0x99, 0xCC) // Classic Mac OS 9 Lavender accent
        #else
        let raw = runQuickOutput("/usr/bin/env", arguments: ["gsettings", "get", "org.gnome.desktop.interface", "accent-color"])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"")))
            .lowercased()
        switch raw {
        case "teal":   return (0x21, 0x90, 0xA4)
        case "green":  return (0x3A, 0x94, 0x4A)
        case "yellow": return (0xC8, 0x88, 0x00)
        case "orange": return (0xED, 0x5B, 0x00)
        case "red":    return (0xE6, 0x2D, 0x42)
        case "pink":   return (0xD5, 0x61, 0x99)
        case "purple": return (0x91, 0x41, 0xAC)
        case "slate":  return (0x6F, 0x83, 0x96)
        default:       return (0x35, 0x84, 0xE4) // GNOME default blue
        }
        #endif
    }

    /// Begins observing live OS Light/Dark and Accent Color changes. Returns an opaque token that keeps observation active.
    static func observeSystemAppearanceChanges(_ onChange: @escaping @MainActor () -> Void) -> AnyObject? {
        #if os(macOS)
        final class AppearanceObserverToken: NSObject {
            var kvo: NSKeyValueObservation?
            var distributedThemeObserver: (any NSObjectProtocol)?
            var distributedColorObserver: (any NSObjectProtocol)?
            var systemColorsObserver: (any NSObjectProtocol)?
            deinit {
                kvo?.invalidate()
                if let distributedThemeObserver {
                    DistributedNotificationCenter.default().removeObserver(distributedThemeObserver)
                }
                if let distributedColorObserver {
                    DistributedNotificationCenter.default().removeObserver(distributedColorObserver)
                }
                if let systemColorsObserver {
                    NotificationCenter.default.removeObserver(systemColorsObserver)
                }
            }
        }
        let token = AppearanceObserverToken()
        token.kvo = NSApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in
            Task { @MainActor in
                onChange()
            }
        }
        token.distributedThemeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onChange()
            }
        }
        token.distributedColorObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onChange()
            }
        }
        token.systemColorsObserver = NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                onChange()
            }
        }
        return token
        #else
        return nil
        #endif
    }

    #if !os(macOS) && !os(WASI)
    private static func runQuickOutput(_ executable: String, arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "" }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
    #endif
    #if !os(macOS) && !os(WASI)
    private static func runZenityFileDialog(
        title: String,
        isSave: Bool,
        directoryOnly: Bool,
        multiple: Bool,
        defaultName: String?
    ) -> [URL] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var args = ["zenity", "--file-selection", "--title=\(title)"]
        if isSave { args.append("--save"); args.append("--confirm-overwrite") }
        if directoryOnly { args.append("--directory") }
        if multiple { args.append("--multiple"); args.append("--separator=\n") }
        if let defaultName { args.append("--filename=\(defaultName)") }
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return [] }
            return output
                .split(separator: "\n")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { URL(fileURLWithPath: $0) }
        } catch {
            return []
        }
    }
    #endif
}
