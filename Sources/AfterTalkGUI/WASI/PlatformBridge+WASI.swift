// PlatformBridge+WASI.swift
// AfterTalkGUI
//
// WebAssembly / browser host implementation of `PlatformBridge`.

#if os(WASI)

import Foundation
import AFPProtocol
import AppleTalkCore
import CImGui
import SwiftImGui

extension PlatformBridge {
    // MARK: - Capabilities

    nonisolated static var isBrowserHosted: Bool { true }
    nonisolated static var supportsLocalNetworkDiscovery: Bool { true }
    nonisolated static var supportsMCP: Bool { false }
    nonisolated static var skipsSetupWizardByDefault: Bool { true }
    nonisolated static var supportsDesktopServices: Bool { false }
    nonisolated static var supportsSNTP: Bool { true }
    nonisolated static var supportsPrivilegedHelper: Bool { false }
    nonisolated static let supportsSoftwareUpdates: Bool = false

    // MARK: - Single-Canvas Desktop Window Placement & Bundled Browser Assets

    static func initialWindowPosition(for role: DesktopWindowRole, viewportWidth: Float) -> ImVec2? {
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
    ) -> any AFPTransport {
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

    static func chooseSaveURL(title: String, defaultName: String) -> URL? {
        _ = (title, defaultName)
        return nil
    }

    nonisolated static func decodePNG(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        _ = data
        return nil
    }

    nonisolated static func decodeImage(_ data: Data) -> (rgba: [UInt8], width: Int, height: Int)? {
        decodePNG(data)
    }

    @discardableResult
    nonisolated static func writePNG(rgba: [UInt8], width: Int, height: Int, to url: URL) -> Bool {
        _ = (rgba, width, height, url)
        return false
    }

    nonisolated static func readXattr(_ path: String, name: String) -> Data? {
        _ = (path, name)
        return nil
    }

    nonisolated static func writeXattr(_ path: String, name: String, data: Data) {
        _ = (path, name, data)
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
