// PlatformBridge+WASI.swift
// AfterTalkGUI
//
// WebAssembly / browser host implementation of `PlatformBridge`.

#if os(WASI)

import Foundation
import AFPProtocol
import AppleNetworkAssistant
import AppleTalkCore
import CImGui
import ClassicMacArchives
import SwiftImGui
import Utilities

extension PlatformBridge {
    // MARK: - Capabilities

    nonisolated static var isBrowserHosted: Bool { true }
    nonisolated static var supportsLocalNetworkDiscovery: Bool { true }
    nonisolated static var supportsMCP: Bool { false }
    nonisolated static var skipsSetupWizardByDefault: Bool { true }
    nonisolated static var supportsDesktopServices: Bool { false }
    nonisolated static var supportsSNTP: Bool { true }
    nonisolated static var supportsAirPrintBridge: Bool { false }
    nonisolated static var supportsPrivilegedHelper: Bool { false }
    nonisolated static let supportsSoftwareUpdates: Bool = false

    // MARK: - Single-Canvas Desktop Window Placement & Bundled Browser Assets

    static func initialWindowPosition(for role: DesktopWindowRole, viewportWidth: Float) -> ImVec2? {
        if let workArea = WASIAssetRegistry.hostWorkArea {
            let originX = workArea.x
            let originY = workArea.y
            let availW = workArea.width
            let availH = workArea.height
            switch role {
            case .mainChooser:
                return ImVec2(originX + 18, originY + 18)
            case .fileBrowser(let openIndex):
                let cascade = Float(max(0, openIndex)) * 24
                if availW >= 1260 {
                    let x = min(originX + max(18, availW - 640), originX + 640 + cascade)
                    return ImVec2(x, originY + 18 + cascade)
                }
                if availH >= 820 {
                    return ImVec2(originX + 18 + cascade, originY + 496 + cascade)
                }
                return ImVec2(originX + 36 + cascade, originY + 36 + cascade)
            case .textViewer:
                return ImVec2(originX + 64, originY + 48)
            case .resourceViewer:
                return ImVec2(originX + 120, originY + 76)
            }
        }
        if WASIAssetRegistry.isRemoteAdminMode {
            // Standalone Browser Admin (`/admin/`) omits the top menu bar so windows sit
            // directly on the full-viewport lavender desktop canvas from y = 0.
            switch role {
            case .mainChooser:
                let x = max(18, ((viewportWidth - 660) * 0.5).rounded())
                return ImVec2(x, 24)
            case .fileBrowser(let openIndex):
                let cascade = Float(max(0, openIndex)) * 24
                return ImVec2(32 + cascade, 40 + cascade)
            case .textViewer:
                return ImVec2(64, 48)
            case .resourceViewer:
                return ImVec2(120, 72)
            }
        }
        if WASIVirtualEnvironment.isVirtualLANMode {
            // In full-viewport transparent overlay mode, place AfterTalk's floating windows
            // cleanly on the left half of the desktop alongside the Classic Mac window on the right.
            switch role {
            case .mainChooser:
                return ImVec2(18, 18)
            case .fileBrowser(let openIndex):
                let cascade = Float(max(0, openIndex)) * 24
                return ImVec2(18 + cascade, 496 + cascade)
            case .textViewer:
                return ImVec2(64, 68)
            case .resourceViewer:
                return ImVec2(120, 96)
            }
        }
        switch role {
        case .mainChooser:
            return viewportWidth >= 1000 ? ImVec2(28, 44) : ImVec2(14, 30)
        case .fileBrowser(let openIndex):
            let cascade = Float(max(0, openIndex)) * 28
            if viewportWidth >= 1260 {
                let x = min(viewportWidth - 620, 700 + cascade)
                return ImVec2(x, 44 + cascade)
            }
            return ImVec2(36 + cascade, 52 + cascade)
        case .textViewer:
            return ImVec2(64, 68)
        case .resourceViewer:
            return ImVec2(120, 96)
        }
    }

    static func initialBrowserWindowSize(viewportWidth: Float) -> ImVec2 {
        if let workArea = WASIAssetRegistry.hostWorkArea {
            let w = min(660, max(420, workArea.width - 36))
            let h: Float = workArea.height >= 820 ? 350 : min(420, max(280, workArea.height - 72))
            return ImVec2(w, h)
        }
        if WASIVirtualEnvironment.isVirtualLANMode {
            return ImVec2(660, 350)
        }
        return viewportWidth >= 1260 ? ImVec2(680, 456) : ImVec2(580, 380)
    }

    static func loadBundledFont(named name: String, ext: String, pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        guard let data = WASIAssetRegistry.assets["Fonts/\(name).\(ext)"] else { return nil }
        return data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return nil }
            return CImGui_LoadFontFromMemory(base, Int32(buf.count), pixelSize)
        }
    }

    static func loadSystemMonospaceFont(pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        if let mono = loadBundledFont(named: "Monaco", ext: "ttf", pixelSize: pixelSize) {
            return mono
        }
        CImGui_LoadDefaultVectorFont(pixelSize)
        if let atlas = CImGui_GetCurrentFontAtlas(), CImGui_GetFontCount() > 0 {
            return atlas.pointee.Fonts[CImGui_GetFontCount() - 1]
        }
        return nil
    }

    static func loadOptionalFont(fromPaths candidates: [String], pixelSize: Float) -> UnsafeMutablePointer<ImFont>? {
        _ = (candidates, pixelSize)
        return nil
    }

    static func loadBundledIconRGBA(named name: String) -> (rgba: [UInt8], width: Int, height: Int)? {
        WASIAssetRegistry.iconsRGBA[name]
    }

    // MARK: - Virtual AppleTalk & AFP Transport Factories

    static func activeEthernetInterfaces() -> [String] {
        ["wasm0"]
    }

    static func availableSerialDevices() -> [SerialPortDevice] {
        WASIWebSerialBridge.availableSerialDevices()
    }

    static func defaultEthernetInterface() -> String? {
        "wasm0"
    }

    static func primaryLocalIPv4Address() -> String {
        "10.0.2.1"
    }

    static func localSystemDisplayName() -> String {
        ""
    }

    static func makeAppleTalkDatagramIO(interface: String, replySocket: UInt8, useXPC: Bool) -> any AppleTalkDatagramIO {
        _ = useXPC
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            return AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
        }
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
    }

    nonisolated static func validateTCPUDPAddress(_ host: String) -> String? {
        WASINetworkAddressGuard.rejectionMessage(for: host)
    }

    nonisolated static func validateServerSelection(_ selection: ServerSelection) -> String? {
        WASINetworkAddressGuard.rejectionMessage(for: selection)
    }

    static func makeAFPTransport(
        for selection: ServerSelection,
        localNode: UInt8,
        useXPC: Bool
    ) throws -> any AFPTransport {
        _ = (localNode, useXPC)
        if let virtualTransport = WASIVirtualEnvironment.shared.makeTransport(for: selection) {
            return virtualTransport
        }
        return AppleTalkTransport(
            interface: "wasm0",
            serverSLS: AppleTalkAddress(network: 65280, node: 42, socket: 250),
            localNode: 0,
            ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                WASIVirtualEnvironment.makeNodeDatagramIO()
            }
        )
    }

    static func drainShutdownCleanup(_ work: @escaping @Sendable () async -> Void) {
        Task { await work() }
    }

    nonisolated static func writeExportFile(data: Data, to url: URL) throws {
        WASIAssetRegistry.downloadFile(name: url.lastPathComponent, data: data)
        if url.isFileURL, url.path.hasPrefix(exportVirtualPrefix) {
            try? FileManager.default.removeItem(at: url)
            removeExportDirIfEmpty(url.deletingLastPathComponent())
        }
    }

    static func makeSoundPlaybackBackend() -> any MacSoundPlaybackBackend {
        WASIMacSoundPlaybackBackend()
    }

    // MARK: - Browser Host Bridges

    static func loginItemState() -> LoginItemState {
        .unavailable("Not supported in the browser.")
    }

    static func setLaunchAtLogin(_ enabled: Bool) throws -> LoginItemState {
        _ = enabled
        return .unavailable("Not supported in the browser.")
    }

    static func copyToClipboard(_ text: String) {
        text.withCString { ptr in
            CImGui_SetClipboardText(ptr)
        }
    }

    static func readClipboardText() -> String? {
        guard let cStr = CImGui_GetClipboardText() else { return nil }
        let str = String(cString: cStr)
        return str.isEmpty ? nil : str
    }

    static func readClipboardImagePNG() -> Data? {
        nil
    }

    static func writeClipboard(text: String?, pngImage: Data?) {
        if let text {
            copyToClipboard(text)
        }
        _ = pngImage
    }

    static func clipboardChangeGeneration() -> Int {
        readClipboardText()?.hashValue ?? 0
    }

    static func postNotification(title: String, body: String) {
        _ = (title, body)
    }

    /// Virtual path prefix assigned to browser-cached PDF print outputs so
    /// `PrintSharingService.openSelectedJob()` and `revealSelectedJob()` dispatch
    /// cleanly to the browser host without introducing `#if os(WASI)` into shared services.
    nonisolated static let printJobVirtualPrefix = "/aftertalk-print-jobs/"

    /// Extracts the `UUID` job identifier from a virtual print job path
    /// (`/aftertalk-print-jobs/<jobID>/<filename>.pdf`).
    private nonisolated static func extractPrintJobID(from url: URL) -> String? {
        guard url.isFileURL, url.path.hasPrefix(printJobVirtualPrefix) else { return nil }
        let remainder = url.path.dropFirst(printJobVirtualPrefix.count)
        let jobID = remainder.split(separator: "/").first.map(String.init)
        guard let jobID, !jobID.isEmpty else { return nil }
        return jobID
    }

    static func openURL(_ url: URL) {
        if let jobID = extractPrintJobID(from: url) {
            WASIAssetRegistry.openPrintJobPDF(jobID: jobID, download: false)
            return
        }
        WASIAssetRegistry.openURL(url.absoluteString)
    }

    static func revealInFileManager(_ url: URL) {
        if let jobID = extractPrintJobID(from: url) {
            WASIAssetRegistry.openPrintJobPDF(jobID: jobID, download: true)
        }
    }

    static var supportsSharedFolderPicker: Bool {
        WASIFSAccessBridge.shared.isSupported
    }

    static var supportsDiskImagePicker: Bool { false }

    static func pickDiskImages(
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        completion([])
    }

    static func pickSharedFolders(
        readOnly: Bool,
        completion: @escaping @MainActor ([(name: String, path: String, readOnly: Bool)]) -> Void
    ) {
        guard WASIFSAccessBridge.shared.isSupported else {
            completion([])
            return
        }
        WASIFSAccessBridge.shared.startPickSharedDirectory(readOnly: readOnly) { result in
            switch result {
            case .success(let picked?):
                completion([(name: picked.name, path: picked.handleID, readOnly: picked.readOnly)])
            case .success(nil):
                // User cancelled showDirectoryPicker()
                completion([])
            case .failure(let error):
                WASIAssetRegistry.log(3, "File System Access folder picker error: \(error)")
                completion([])
            }
        }
    }

    /// Virtual path prefix for temporary WASI export targets that automatically trigger
    /// browser `<a download>` downloads when finalized via `finalizeExportFile(at:)` or
    /// `finalizeExportDirectory(at:)`.
    nonisolated static let exportVirtualPrefix = "/tmp/export/"

    private nonisolated static func sanitizeExportName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "download.bin"
        }
        return cleaned
    }

    private nonisolated static func makeVirtualExportDirectory() -> URL {
        let dir = URL(fileURLWithPath: "\(exportVirtualPrefix)\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private nonisolated static func removeExportDirIfEmpty(_ dir: URL) {
        guard dir.isFileURL, dir.path.hasPrefix(exportVirtualPrefix) else { return }
        if let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path), items.isEmpty {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    static func chooseOpenURLs(
        title: String,
        prompt: String? = nil,
        canChooseFiles: Bool = true,
        canChooseDirectories: Bool = false,
        allowsMultipleSelection: Bool = false
    ) -> [URL] {
        _ = (title, prompt, canChooseFiles, canChooseDirectories, allowsMultipleSelection)
        return []
    }

    static func chooseOpenURLsAsync(
        title: String,
        prompt: String? = nil,
        canChooseFiles: Bool = true,
        canChooseDirectories: Bool = false,
        allowsMultipleSelection: Bool = false,
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        _ = (title, prompt)
        if canChooseFiles {
            WASIBrowserFilePicker.shared.pickFiles(
                allowsMultipleSelection: allowsMultipleSelection,
                completion: completion
            )
            return
        }
        if canChooseDirectories {
            guard WASIFSAccessBridge.shared.isSupported else {
                WASIAssetRegistry.log(3, "Directory picker is not supported in this browser.")
                completion([])
                return
            }
            WASIFSAccessBridge.shared.startPickSharedDirectory(readOnly: false) { result in
                switch result {
                case .success(let picked?):
                    completion([URL(fileURLWithPath: picked.handleID, isDirectory: true)])
                case .success(nil):
                    completion([])
                case .failure(let error):
                    WASIAssetRegistry.log(3, "Directory picker error: \(error)")
                    completion([])
                }
            }
            return
        }
        completion([])
    }

    static func chooseSaveURL(title: String, defaultName: String) -> URL? {
        _ = title
        let dir = makeVirtualExportDirectory()
        return dir.appendingPathComponent(sanitizeExportName(defaultName), isDirectory: false)
    }

    static func chooseSaveURLAsync(
        title: String,
        defaultName: String,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        completion(chooseSaveURL(title: title, defaultName: defaultName))
    }

    static func chooseExportDirectoryAsync(
        title: String,
        prompt: String? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        _ = (title, prompt)
        completion(makeVirtualExportDirectory())
    }

    nonisolated static func finalizeExportFile(at url: URL) {
        guard url.isFileURL, url.path.hasPrefix(exportVirtualPrefix) else { return }
        if let data = try? Data(contentsOf: url) {
            WASIAssetRegistry.downloadFile(name: url.lastPathComponent, data: data)
        }
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: url)
        // Clean up any AppleDouble sidecar written alongside the exported file on non-macOS hosts.
        let sidecar = parent.appendingPathComponent("._\(url.lastPathComponent)", isDirectory: false)
        try? FileManager.default.removeItem(at: sidecar)
        removeExportDirIfEmpty(parent)
    }

    /// Read a browser-picked or virtual-FS file's data fork and optional resource fork on WASI.
    nonisolated static func readLocalFileForksAsync(
        at url: URL,
        maxBytes: Int64
    ) async throws -> (dataFork: Data, resourceFork: Data?) {
        let dataFork = try Data(contentsOf: url)
        guard !dataFork.isEmpty, Int64(dataFork.count) <= maxBytes else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "'\(url.lastPathComponent)' is empty or exceeds the \(maxBytes / (1024 * 1024)) MB local unpack limit"
            )
        }
        let rsrc = PlatformBridge.readXattr(url.path, name: "com.apple.ResourceFork")
        return (dataFork, rsrc?.isEmpty == true ? nil : rsrc)
    }

    nonisolated static func finalizeExportDirectory(at url: URL) {
        guard url.isFileURL, url.path.hasPrefix(exportVirtualPrefix) else { return }
        let fm = FileManager.default
        var files: [URL] = []

        func collectFiles(in dir: URL) {
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    collectFiles(in: child)
                } else if !child.lastPathComponent.hasPrefix("._") {
                    files.append(child)
                }
            }
        }

        collectFiles(in: url)
        for fileURL in files {
            if let data = try? Data(contentsOf: fileURL) {
                WASIAssetRegistry.downloadFile(name: fileURL.lastPathComponent, data: data)
            }
        }
        try? fm.removeItem(at: url)
    }

    nonisolated static func decodePNG(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        guard let image = try? ANAPNGDecoder.decode(data) else { return nil }
        return (rgba: image.rgba, width: image.width, height: image.height)
    }

    nonisolated static func decodeImage(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        decodePNG(data)
    }

    nonisolated static func decodeImageAsync(_ data: Data) async -> (rgba: [UInt8], width: Int, height: Int)? {
        guard data.count >= 4 else { return nil }
        // Fast path: PNG signature -> instant pure-Swift decodePNG with zero JS round-trip.
        if data.count >= 8,
           data[data.startIndex] == 0x89,
           data[data.startIndex + 1] == 0x50,
           data[data.startIndex + 2] == 0x4E,
           data[data.startIndex + 3] == 0x47,
           data[data.startIndex + 4] == 0x0D,
           data[data.startIndex + 5] == 0x0A,
           data[data.startIndex + 6] == 0x1A,
           data[data.startIndex + 7] == 0x0A {
            return decodePNG(data)
        }
        // Delegate JPEG, GIF, WebP, BMP, QuickTime-embedded JPEG inside PICT, etc. to the browser's
        // native `createImageBitmap` + 2D canvas `getImageData()` decoder.
        return await WASIBrowserImageDecoder.shared.decode(data)
    }

    @discardableResult
    nonisolated static func writePNG(rgba: [UInt8], width: Int, height: Int, to url: URL) -> Bool {
        guard width > 0, height > 0, rgba.count >= width * height * 4,
              let pngData = MacIconParser.encodePNG(
                  rgba: Data(rgba.prefix(width * height * 4)),
                  width: width,
                  height: height
              ) else {
            return false
        }
        do {
            let parent = url.deletingLastPathComponent()
            if !parent.path.isEmpty {
                try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try pngData.write(to: url)
            if url.isFileURL, url.path.hasPrefix(exportVirtualPrefix) {
                finalizeExportFile(at: url)
            }
            return true
        } catch {
            return false
        }
    }

    nonisolated static func readXattr(_ path: String, name: String) -> Data? {
        _ = (path, name)
        return nil
    }

    @discardableResult
    nonisolated static func writeXattr(_ path: String, name: String, data: Data) -> Bool {
        _ = (path, name, data)
        return false
    }

    nonisolated static func exitProcess(_ code: Int32) -> Never {
        fatalError("exitProcess(\(code))")
    }

    static var isAppActive: Bool {
        WASIAssetRegistry.isBrowserFocused
    }

    static func postBackgroundNotification(title: String, body: String) {
        _ = (title, body)
    }

    static func applyNativeAppearance(_ mode: AppearanceMode) {
        _ = mode
    }

    static func systemPrefersDarkMode() -> Bool {
        WASIAssetRegistry.systemPrefersDark
    }

    static func systemAccentRGB() -> (UInt8, UInt8, UInt8) {
        (0x99, 0x99, 0xCC) // Classic Mac OS 9 Lavender accent
    }

    static func observeSystemAppearanceChanges(_ onChange: @escaping @MainActor () -> Void) -> AnyObject? {
        _ = onChange
        return nil
    }
}

#endif
