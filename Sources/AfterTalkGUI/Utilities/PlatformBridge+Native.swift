// PlatformBridge+Native.swift
// AfterTalkGUI
//
// Native macOS (AppKit/CoreGraphics/Darwin) and Linux (SDL3/libpng/xdg-open/Glibc)
// implementations of `PlatformBridge`.

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AFPSession
import AfterTalkClient
import AppleTalkCore
import CImGui
import ClassicMacArchives
import Shared
import SwiftImGui
import Utilities
#if os(macOS)
import AppKit
import Darwin
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications
#elseif os(Linux)
import Glibc
#endif

extension PlatformBridge {
    // MARK: - Capabilities

    nonisolated static var isBrowserHosted: Bool { false }
    nonisolated static var supportsLocalNetworkDiscovery: Bool { true }
    nonisolated static var supportsMCP: Bool { true }
    nonisolated static var skipsSetupWizardByDefault: Bool { false }
    nonisolated static var supportsDesktopServices: Bool { true }
    nonisolated static var supportsSNTP: Bool { true }
    nonisolated static var supportsAirPrintBridge: Bool { true }
    #if os(macOS)
    nonisolated static var supportsPrivilegedHelper: Bool { true }
    #else
    nonisolated static var supportsPrivilegedHelper: Bool { false }
    #endif
    nonisolated static let supportsSoftwareUpdates: Bool = true

    // MARK: - Window Placement & Resources

    static func initialWindowPosition(for role: DesktopWindowRole, viewportWidth: Float) -> ImVec2? {
        _ = (role, viewportWidth)
        return nil
    }

    static func initialBrowserWindowSize(viewportWidth: Float) -> ImVec2 {
        _ = viewportWidth
        return ImVec2(580, 360)
    }

    static func loadBundledFont(named name: String, ext: String, pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        guard let url = AppResources.bundle.url(forResource: name, withExtension: ext, subdirectory: "Fonts") else {
            return nil
        }
        return CImGui_LoadFontFromFile(url.path, pixelSize)
    }

    nonisolated static func loadBundledData(named name: String, in folder: String) -> Data? {
        AppResources.bundle.url(forResource: name, withExtension: nil, subdirectory: folder)
            .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
    }

    static func loadSystemMonospaceFont(pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        let monoCandidates = [
            "/System/Library/Fonts/Monaco.ttf",
            "/System/Library/Fonts/Menlo.ttc",
            "/System/Library/Fonts/SFNSMono.ttf",
            "/System/Library/Fonts/Courier.ttc",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
        ]
        for path in monoCandidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, pixelSize) {
                if path == "/System/Library/Fonts/Monaco.ttf"
                    && FileManager.default.fileExists(atPath: "/System/Library/Fonts/Menlo.ttc") {
                    _ = CImGui_MergeFontFromFile("/System/Library/Fonts/Menlo.ttc", pixelSize)
                }
                return loaded
            }
        }
        return nil
    }

    static func loadOptionalFont(fromPaths candidates: [String], pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, pixelSize) {
                return loaded
            }
        }
        return nil
    }

    static func loadBundledIconRGBA(named name: String) -> (rgba: [UInt8], width: Int, height: Int)? {
        guard let url = AppResources.bundle.url(forResource: name, withExtension: "png", subdirectory: "Icons"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return decodePNG(data)
    }

    // MARK: - Networking & Transport Factories

    static func activeEthernetInterfaces() -> [String] {
        PlatformFactory.activeEthernetInterfaces()
    }

    static func availableSerialDevices() -> [SerialPortDevice] {
        SerialPortDiscovery.availableDevices()
    }

    static func defaultEthernetInterface() -> String? {
        PlatformFactory.defaultEthernetInterface()
    }

    static func primaryLocalIPv4Address() -> String {
        DSINetworkAddressHelper.localIPv4Addresses().first ?? ""
    }

    static func makeAppleTalkDatagramIO(interface: String, replySocket: UInt8, useXPC: Bool) -> any AppleTalkDatagramIO {
        (try? makeAppleTalkIO(interface: interface, useXPC: useXPC, replySocket: replySocket).io) ?? LocalAppleTalkService()
    }

    nonisolated static func validateTCPUDPAddress(_ host: String) -> String? {
        _ = host
        return nil
    }

    nonisolated static func validateServerSelection(_ selection: ServerSelection) -> String? {
        _ = selection
        return nil
    }

    static func makeAFPTransport(
        for selection: ServerSelection,
        localNode: UInt8,
        useXPC: Bool
    ) throws -> any AFPTransport {
        let network = selection.transport.network
        // Only EtherTalk takes the node number from Settings. The other networks find a free one.
        let node: UInt8? = if case .etherTalk = network { localNode } else { nil }
        return try makeServiceFactory(mode: RuntimeMode(useXPC: useXPC)).createTransport(
            transport: network,
            serverAddress: selection.transport.address,
            localNode: node
        )
    }

    /// Runs `work` while the main thread waits, so `work` must not need the main actor.
    static func drainShutdownCleanup(
        waitingUpTo limit: Duration, _ work: @escaping @Sendable () async -> Void
    ) {
        let group = DispatchGroup()
        group.enter()
        Task.detached(priority: .userInitiated) {
            await work()
            group.leave()
        }
        _ = group.wait(timeout: .now() + limit / .seconds(1))
    }

    nonisolated static func writeExportFile(data: Data, to url: URL) throws {
        try data.writeAtomicallyIfSupported(to: url)
    }

    static func makeSoundPlaybackBackend() -> any MacSoundPlaybackBackend {
        NativeMacSoundPlaybackBackend()
    }

    // MARK: - Login Item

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
            let execPath = autostartProgram(
                startedAs: ProcessInfo.processInfo.arguments.first ?? "",
                executable: (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")) ?? "",
                environment: ProcessInfo.processInfo.environment
            )
            let desktopContent = """
            [Desktop Entry]
            Type=Application
            Name=AfterTalk
            Comment=Classic Mac AppleTalk & AFP Suite
            Exec=\(desktopEntryArgument(execPath))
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

    /// The program that starts the app again at the next login.
    ///
    /// For an AppImage that is its own file (see `CLIPathResolver.runningAppImage`). A name
    /// without a path was found in `PATH` and stays as it is: a package manager may replace the file.
    /// A relative path would be looked up in the wrong folder, so `executable` is used instead.
    nonisolated static func autostartProgram(
        startedAs argument: String, executable: String, environment: [String: String]
    ) -> String {
        if let image = CLIPathResolver.runningAppImage(executablePath: executable, environment: environment) {
            return image.path
        }
        if !argument.isEmpty, !argument.contains("/") || argument.hasPrefix("/") { return argument }
        return executable.isEmpty ? "AfterTalkGUI" : executable
    }

    #if os(Linux)
    /// `path` as one argument of an `Exec` line: quoted, with a backslash before the characters that keep
    /// their meaning inside quotes, `%%` for a percent sign, and every backslash doubled, because the line is
    /// also a string value (Desktop Entry Specification 1.5, "The Exec key" and "Possible value types").
    nonisolated static func desktopEntryArgument(_ path: String) -> String {
        var quoted = ""
        for character in path {
            switch character {
            case "\\": quoted += #"\\\\"#
            case "\"", "`", "$": quoted += #"\\"# + String(character)
            case "%": quoted += "%%"
            default: quoted.append(character)
            }
        }
        return "\"" + quoted + "\""
    }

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

    // MARK: - Clipboard, Notifications & URLs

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

    /// Read plain UTF-8 text from the host system clipboard, if present.
    static func readClipboardText() -> String? {
        #if os(macOS)
        return NSPasteboard.general.string(forType: .string)
        #else
        guard let cStr = CImGui_GetClipboardText() else { return nil }
        let str = String(cString: cStr)
        return str.isEmpty ? nil : str
        #endif
    }

    /// Read PNG image data from the host system clipboard, converting TIFF images to PNG on macOS.
    static func readClipboardImagePNG() -> Data? {
        #if os(macOS)
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Write text and/or PNG image data atomically to the host system clipboard.
    static func writeClipboard(text: String?, pngImage: Data?) {
        #if os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        var types: [NSPasteboard.PasteboardType] = []
        if text != nil { types.append(.string) }
        if pngImage != nil { types.append(.png) }
        guard !types.isEmpty else { return }
        pb.declareTypes(types, owner: nil)
        if let text {
            pb.setString(text, forType: .string)
        }
        if let pngImage {
            pb.setData(pngImage, forType: .png)
        }
        #else
        if let text {
            copyToClipboard(text)
        }
        _ = pngImage
        #endif
    }

    /// Monotonic change generation for lightweight clipboard auto-sync polling.
    static func clipboardChangeGeneration() -> Int {
        #if os(macOS)
        return NSPasteboard.general.changeCount
        #else
        return readClipboardText()?.hashValue ?? 0
        #endif
    }

    /// Post a native desktop notification (macOS / Linux notify-send) when a P2P request or approval arrives.
    static func postNotification(title: String, body: String) {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = AppleScriptCommand.notification(title: title, body: body)
        try? process.run()
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // Most Linux notification servers render the body as Pango markup, so a peer-supplied name
        // reaching it must have markup metacharacters escaped (as GLib's g_markup_escape_text does),
        // or `<`/`&` in an untrusted name would corrupt the notification or inject markup. `--` only
        // stops notify-send option parsing; the summary (title) is plain text, not markup.
        process.arguments = ["notify-send", "--app-name=AfterTalk", "--", title, Self.markupEscaped(body)]
        try? process.run()
        #endif
    }

    #if !os(macOS)
    /// Escape the predefined XML/Pango entities so untrusted text shown in a Linux notification
    /// body (Pango markup) renders literally and cannot inject markup. Mirrors `g_markup_escape_text`
    /// (quotes as numeric references, matching GLib). Not a grammar parse — a fixed per-character map.
    static func markupEscaped(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&#34;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }
    #endif

    /// Open a file URL or web URL using the host desktop handler.
    static func openURL(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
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
        #else
        openURL(url.deletingLastPathComponent())
        #endif
    }

    // MARK: - File Panels

    static var supportsSharedFolderPicker: Bool { true }

    static func pickSharedFolders(
        readOnly: Bool,
        completion: @escaping @MainActor ([(name: String, path: String, readOnly: Bool)]) -> Void
    ) {
        chooseOpenURLsAsync(
            title: "Share Folder",
            prompt: "Share Folder",
            canChooseFiles: false,
            canChooseDirectories: true,
            allowsMultipleSelection: true
        ) { urls in
            completion(urls.map { url in
                let name = url.lastPathComponent.isEmpty ? "Shared" : url.lastPathComponent
                return (name: name, path: url.path, readOnly: readOnly)
            })
        }
    }

    static var supportsDiskImagePicker: Bool { true }

    static func pickDiskImages(
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Share Classic Disk Image"
        panel.prompt = "Share Image"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let exts = ["dsk", "img", "iso", "toast", "hda", "smi", "hfv", "bin"]
        let types = exts.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        let urls = panel.runModal() == .OK ? panel.urls : []
        completion(urls)
        #else
        runZenityFileDialog(title: "Share Classic Disk Image", multiple: true, completion: completion)
        #endif
    }

    static func chooseOpenURLsAsync(
        title: String,
        prompt: String? = nil,
        canChooseFiles: Bool = true,
        canChooseDirectories: Bool = false,
        allowsMultipleSelection: Bool = false,
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = title
        if let prompt { panel.prompt = prompt }
        panel.canChooseFiles = canChooseFiles
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = allowsMultipleSelection
        completion(panel.runModal() == .OK ? panel.urls : [])
        #else
        runZenityFileDialog(
            title: title,
            directoryOnly: canChooseDirectories && !canChooseFiles,
            multiple: allowsMultipleSelection,
            completion: completion
        )
        #endif
    }

    static func chooseSaveURLAsync(
        title: String,
        defaultName: String,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        #if os(macOS)
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultName
        completion(panel.runModal() == .OK ? panel.url : nil)
        #else
        runZenityFileDialog(
            title: title,
            isSave: true,
            defaultName: DiskImageSession.safeLocalName(defaultName)
        ) { completion($0.first) }
        #endif
    }

    static func chooseExportDirectoryAsync(
        title: String,
        prompt: String? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        chooseOpenURLsAsync(
            title: title,
            prompt: prompt,
            canChooseFiles: false,
            canChooseDirectories: true
        ) { completion($0.first) }
    }

    nonisolated static func finalizeExportFile(at url: URL) {
        _ = url
    }

    nonisolated static func finalizeExportDirectory(at url: URL) {
        _ = url
    }

    /// Read a local file's data fork and optional companion resource fork off the Swift
    /// cooperative thread pool (checking `maxBytes` before reading into memory).
    nonisolated static func readLocalFileForksAsync(
        at url: URL,
        maxBytes: Int64
    ) async throws -> (dataFork: Data, resourceFork: Data?) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fm = FileManager.default
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                        throw ClassicMacArchiveError.invalidFormat("Selected item '\(url.lastPathComponent)' is not a regular file")
                    }
                    let attrs = try fm.attributesOfItem(atPath: url.path)
                    let size: Int64 = {
                        if let n = attrs[.size] as? Int64 { return n }
                        if let n = attrs[.size] as? UInt64 { return Int64(clamping: n) }
                        if let n = attrs[.size] as? Int { return Int64(n) }
                        if let n = attrs[.size] as? NSNumber { return n.int64Value }
                        return 0
                    }()
                    guard size > 0, size <= maxBytes else {
                        throw ClassicMacArchiveError.archiveLimitExceeded(
                            "'\(url.lastPathComponent)' is empty or exceeds the \(maxBytes / (1024 * 1024)) MB local unpack limit"
                        )
                    }
                    let dataFork = try Data(contentsOf: url)
                    var rsrcFork: Data? = MetadataPreserver.readResourceFork(at: url.path)
                    if rsrcFork == nil || rsrcFork?.isEmpty == true {
                        if let xattrRsrc = PlatformBridge.readXattr(url.path, name: "com.apple.ResourceFork"),
                           !xattrRsrc.isEmpty {
                            rsrcFork = xattrRsrc
                        }
                    }
                    cont.resume(returning: (dataFork, rsrcFork))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Image Codecs & Extended Attributes

    nonisolated static func decodePNG(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        #if os(macOS)
        return decodeImage(data)
        #else
        var w: Int32 = 0
        var h: Int32 = 0
        guard let rawPtr = data.withUnsafeBytes({ buf -> UnsafeMutablePointer<UInt8>? in
            guard let base = buf.baseAddress else { return nil }
            return CImGui_DecodePNG(base, buf.count, PreviewImageSize.maxPixels, &w, &h)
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

    nonisolated static func decodeImage(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        #if os(macOS)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let declaredWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let declaredHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              PreviewImageSize.canDecode(width: declaredWidth, height: declaredHeight),
              let cgImage = uprightImage(from: source) else {
            return nil
        }
        let width = cgImage.width
        let height = cgImage.height
        guard PreviewImageSize.canDecode(width: width, height: height) else { return nil }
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

    nonisolated static func decodeImageAsync(_ data: Data) async -> (rgba: [UInt8], width: Int, height: Int)? {
        decodeImage(data)
    }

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
        #else
        return url.path.withCString { pathPtr in
            rgba.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return false }
                return CImGui_WritePNG(pathPtr, base, Int32(width), Int32(height), false)
            }
        }
        #endif
    }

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
        // Linux keeps these two macOS attributes in the file's AppleDouble companion.
        switch name {
        case ClassicMacMetadata.resourceFork: return MetadataPreserver.readResourceFork(at: path)
        case ClassicMacMetadata.finderInfo: return MetadataPreserver.getFinderInfo(at: path)?.data
        default: return nil
        }
        #endif
    }

    /// - Returns: `false` when the attribute was not stored. Off macOS nothing is stored: use
    ///   `DiskImageSession.writeLocalMetadata`, which writes the AppleDouble companion.
    @discardableResult
    nonisolated static func writeXattr(_ path: String, name: String, data: Data) -> Bool {
        #if os(macOS)
        return data.withUnsafeBytes { ptr in
            setxattr(path, name, ptr.baseAddress, ptr.count, 0, 0) == 0
        }
        #else
        return false
        #endif
    }

    nonisolated static func exitProcess(_ code: Int32) -> Never {
        #if os(macOS)
        Darwin._exit(code)
        #else
        Glibc._exit(code)
        #endif
    }

    // MARK: - Foreground State & Background Notifications

    static var isAppActive: Bool {
        #if os(macOS)
        if HeadlessCaptureConfig.isHeadlessCaptureMode() {
            return true
        }
        return NSApp?.isActive ?? NativeWindowManager.shared.isAppActive
        #else
        return NativeWindowManager.shared.isAppActive
        #endif
    }

    /// How long ago the user last touched the mouse or the keyboard, in any program. `nil` where only the input
    /// for this one is known.
    static var secondsSinceInput: TimeInterval? {
        #if os(macOS)
        // `kCGAnyInputEventType`, which Swift has no name for.
        CGEventType(rawValue: .max).map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
        #else
        nil
        #endif
    }

    /// Notifies the user while they use another program.
    ///
    /// - Parameter alsoInFront: Whether to do it in this program too. macOS shows no notification then, so it
    ///   only plays the alert sound.
    static func postBackgroundNotification(title: String, body: String, alsoInFront: Bool = false) {
        guard !HeadlessCaptureConfig.isCaptureOrCheckActive(), alsoInFront || !isAppActive else { return }
        #if os(macOS)
        if isAppActive { return NSSound.beep() }
        NSApp?.requestUserAttention(.informationalRequest)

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
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["notify-send", "--app-name=AfterTalk", "--", title, body]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        #endif
    }

    // MARK: - System Appearance (Light / Dark Mode)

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

    static func systemPrefersDarkMode() -> Bool {
        #if os(macOS)
        if NSApp.appearance == nil {
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle")?
            .caseInsensitiveCompare("Dark") == .orderedSame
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
        default:       return (0x35, 0x84, 0xE4)
        }
        #endif
    }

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
        // Linux desktops have no common signal for this, so look when the user comes back to the app.
        // The desktop's own settings open in another window.
        let watcher = SystemAppearanceWatcher(onChange: onChange)
        watcher.check()
        NativeWindowManager.shared.onAppActivated = { watcher.check() }
        return watcher
        #endif
    }

    #if !os(macOS)
    /// Compares the desktop's colors with those it saw last.
    @MainActor
    private final class SystemAppearanceWatcher {
        private struct Appearance: Equatable, Sendable {
            let theme: OmarchyThemeAccent?
            let settings: String
        }

        private let onChange: @MainActor () -> Void
        private var last: Appearance?

        init(onChange: @escaping @MainActor () -> Void) {
            self.onChange = onChange
        }

        func check() {
            // gsettings is a program, so don't make the app wait for it.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let settings = ["accent-color", "color-scheme", "gtk-theme"].map {
                    PlatformBridge.runQuickOutput(
                        "/usr/bin/env", arguments: ["gsettings", "get", "org.gnome.desktop.interface", $0]
                    )
                }
                let appearance = Appearance(
                    theme: OmarchyThemeParser.loadCurrentLinuxAccent(), settings: settings.joined()
                )
                Task { @MainActor [weak self] in
                    guard let self, self.last != appearance else { return }
                    let isFirst = self.last == nil
                    self.last = appearance
                    if !isFirst { self.onChange() }
                }
            }
        }
    }

    nonisolated private static func runQuickOutput(_ executable: String, arguments: [String]) -> String {
        let result = SubprocessRunner.run(executablePath: executable, arguments: arguments, limits: .init(timeout: 10))
        return result.succeeded ? String(decoding: result.stdout, as: UTF8.self) : ""
    }

    /// Show a zenity file panel without blocking the app, then call `completion` with the chosen
    /// files, or with none when the panel was cancelled or could not be shown.
    private static func runZenityFileDialog(
        title: String,
        isSave: Bool = false,
        directoryOnly: Bool = false,
        multiple: Bool = false,
        defaultName: String? = nil,
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        var args = ["zenity", "--file-selection", "--title=\(title)"]
        if isSave { args.append("--save"); args.append("--confirm-overwrite") }
        if directoryOnly { args.append("--directory") }
        if multiple { args.append("--multiple"); args.append("--separator=\n") }
        if let defaultName { args.append("--filename=\(defaultName)") }
        DispatchQueue.global(qos: .userInitiated).async { [args] in
            // No deadline: the panel stays up until the user answers it.
            let result = SubprocessRunner.run(executablePath: "/usr/bin/env", arguments: args, limits: .init(timeout: nil))
            Task { @MainActor in
                // -1 means env did not start, and 127 is its status for a program that was not found.
                if result.status == -1 || result.status == 127 {
                    reportFileError?("The file panel needs the \"zenity\" program. Install it and try again.")
                }
                let paths = result.succeeded ? String(decoding: result.stdout, as: UTF8.self).split(separator: "\n") : []
                completion(paths.map { URL(fileURLWithPath: String($0)) })
            }
        }
    }
    #endif
}

#endif
