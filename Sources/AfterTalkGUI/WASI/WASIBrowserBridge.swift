// WASIBrowserBridge.swift
// AfterTalkGUI
//
// WebAssembly reactor exports & browser host imports ("aftertalk_gui") driving the
// real `AfterTalkGUI` Swift + Dear ImGui + Mac OS 9 Platinum app inside a web browser
// via WebGL2, Web Audio API, DOM input/clipboard, localStorage, and drag-and-drop.

#if os(WASI)
import Foundation
import WASILibc
import Logging
import CImGui
import SwiftImGui
import AFPProtocol
import AfterTalkClient
import AfterTalkDaemon
import AppleTalkP2P
import ClassicMacArchives
import Utilities
@_spi(ExperimentalCustomExecutors) import _Concurrency
import HostPolledExecutor

// MARK: - Browser Host Imports ("aftertalk_gui")

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_play_pcm_audio")
func wasi_gui_play_pcm_audio(
    _ samplesPtr: UnsafeRawPointer?,
    _ byteLen: Int32,
    _ sampleRate: Float,
    _ channels: Int32,
    _ bitsPerSample: Int32
)

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_stop_audio")
func wasi_gui_stop_audio()

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_download_file")
func wasi_gui_download_file(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

/// Opens a browser `<input type="file">` picker (with `multiple` when `multiple != 0`).
/// JS delivers selected file payloads asynchronously via `wasi_gui_file_picker_add_file`
/// and finalizes (or cancels) the request via `wasi_gui_file_picker_complete`.
@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_pick_files")
func wasi_gui_pick_files(_ reqId: UInt32, _ multiple: Int32)

/// Requests asynchronous browser-native image decoding (JPEG, GIF, WebP, BMP, etc.)
/// via `createImageBitmap(new Blob([bytes]))` + 2D canvas `getImageData()`.
/// JS completes the request asynchronously via `wasi_gui_complete_image_decode`.
@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_decode_image")
func wasi_gui_decode_image(
    _ reqId: UInt32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_open_url")
func wasi_gui_open_url(_ ptr: UnsafeRawPointer?, _ len: Int32)

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_log")
func wasi_gui_log(_ level: Int32, _ ptr: UnsafeRawPointer?, _ len: Int32)

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_storage_get")
func wasi_gui_storage_get(
    _ keyPtr: UnsafeRawPointer?,
    _ keyLen: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32

@_extern(wasm, module: "aftertalk_gui", name: "wasi_gui_storage_set")
func wasi_gui_storage_set(
    _ keyPtr: UnsafeRawPointer?,
    _ keyLen: Int32,
    _ valPtr: UnsafeRawPointer?,
    _ valLen: Int32
)

@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_admin_connect_lan")
func aftertalk_admin_connect_lan(
    _ urlPtr: UnsafeRawPointer?,
    _ urlLen: Int32,
    _ fpPtr: UnsafeRawPointer?,
    _ fpLen: Int32,
    _ keyPtr: UnsafeRawPointer?,
    _ keyLen: Int32
) -> Int32

@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_admin_connect_p2p")
func aftertalk_admin_connect_p2p(
    _ keyPtr: UnsafeRawPointer?,
    _ keyLen: Int32,
    _ peerPtr: UnsafeRawPointer?,
    _ peerLen: Int32
) -> Int32

@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_admin_browse_path")
func aftertalk_admin_browse_path(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32
) -> Int32

@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_admin_disconnect")
func aftertalk_admin_disconnect()

// Feature-specific host imports (`aftertalk_eth_tx`, `wasi_fs_*`, `aftertalk_print_job_*`,
// `aftertalk_yorefs_*`) are co-located in their owning `WASI*.swift` files.
// MARK: - Browser Asset & Runtime Registry

/// Optional desktop working area rect supplied by a multi-window host via `wasi_gui_set_work_area`.
struct WASIHostWorkArea {
    var x: Float
    var y: Float
    var width: Float
    var height: Float
}

/// Holds browser-loaded font TTF bytes, pre-decoded 32x32/16x16 Classic Mac RGBA icons,
/// and live host appearance/focus flags registered by JS before `wasi_gui_init`.
enum WASIAssetRegistry {
    nonisolated(unsafe) static var assets: [String: Data] = [:]
    nonisolated(unsafe) static var iconsRGBA: [String: (rgba: [UInt8], width: Int, height: Int)] = [:]
    nonisolated(unsafe) static var systemPrefersDark: Bool = false
    nonisolated(unsafe) static var isBrowserFocused: Bool = true
    nonisolated(unsafe) static var pendingDroppedFiles: [(name: String, data: Data, dropPos: ImVec2?)] = []
    nonisolated(unsafe) static var hostWorkArea: WASIHostWorkArea? = nil
    nonisolated(unsafe) static var isRemoteAdminMode: Bool = false
    nonisolated(unsafe) static var pendingAdminPrefillKey: String? = nil

    static func log(_ level: Int32, _ message: String) {
        let bytes = Array(message.utf8)
        bytes.withUnsafeBytes { buf in
            wasi_gui_log(level, buf.baseAddress, Int32(buf.count))
        }
    }

    static func openURL(_ urlString: String) {
        let bytes = Array(urlString.utf8)
        bytes.withUnsafeBytes { buf in
            wasi_gui_open_url(buf.baseAddress, Int32(buf.count))
        }
    }

    static func downloadFile(name: String, data: Data) {
        let nameBytes = Array(name.utf8)
        nameBytes.withUnsafeBytes { nBuf in
            data.withUnsafeBytes { dBuf in
                wasi_gui_download_file(
                    nBuf.baseAddress,
                    Int32(nBuf.count),
                    dBuf.baseAddress,
                    Int32(dBuf.count)
                )
            }
        }
    }

    static func playSound(_ sound: DecodedMacSound) {
        // Send signed 16-bit interleaved PCM or 8-bit unsigned PCM straight to Web Audio API.
        let wav = sound.wavData()
        guard wav.count > 44 else { return }
        // WAV header is 44 bytes; extract exact PCM parameters from the decoded sound.
        let pcm = wav.subdata(in: 44..<wav.count)
        let channels: Int32 = Int32(max(1, sound.channels))
        let bits: Int32 = Int32(max(8, sound.bitsPerSample))
        let rate = Float(sound.sampleRate > 0 ? sound.sampleRate : 22_050)
        pcm.withUnsafeBytes { buf in
            wasi_gui_play_pcm_audio(buf.baseAddress, Int32(buf.count), rate, channels, bits)
        }
    }

    static func stopSound() {
        wasi_gui_stop_audio()
    }

    static func readStorage(_ key: String) -> String? {
        let keyBytes = Array(key.utf8)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let written: Int32 = keyBytes.withUnsafeBytes { kBuf in
            buffer.withUnsafeMutableBytes { outBuf in
                wasi_gui_storage_get(kBuf.baseAddress, Int32(kBuf.count), outBuf.baseAddress, Int32(outBuf.count))
            }
        }
        guard written >= 0 else { return nil }
        return String(decoding: buffer.prefix(Int(written)), as: UTF8.self)
    }

    static func writeStorage(_ key: String, value: String) {
        let keyBytes = Array(key.utf8)
        let valBytes = Array(value.utf8)
        keyBytes.withUnsafeBytes { kBuf in
            valBytes.withUnsafeBytes { vBuf in
                wasi_gui_storage_set(kBuf.baseAddress, Int32(kBuf.count), vBuf.baseAddress, Int32(vBuf.count))
            }
        }
    }

    static func notifyPrintJobReceived(metaJSON: String, data: Data) {
        let metaBytes = Array(metaJSON.utf8)
        metaBytes.withUnsafeBytes { mBuf in
            data.withUnsafeBytes { dBuf in
                aftertalk_print_job_received(
                    mBuf.baseAddress,
                    Int32(mBuf.count),
                    dBuf.baseAddress,
                    Int32(dBuf.count)
                )
            }
        }
    }

    static func openPrintJobPDF(jobID: String, download: Bool) {
        let idBytes = Array(jobID.utf8)
        idBytes.withUnsafeBytes { buf in
            aftertalk_print_job_open(buf.baseAddress, Int32(buf.count), download ? 1 : 0)
        }
    }

    static func requestYoreFSMount(reqID: UInt32, payloadData: Data) {
        payloadData.withUnsafeBytes { buf in
            aftertalk_yorefs_mount(reqID, buf.baseAddress, Int32(buf.count))
        }
    }

    static func requestYoreFSUnmount(mountPath: String) {
        let bytes = Array(mountPath.utf8)
        bytes.withUnsafeBytes { buf in
            aftertalk_yorefs_unmount(buf.baseAddress, Int32(buf.count))
        }
    }

    static func requestYoreFSReveal(mountPath: String) {
        let bytes = Array(mountPath.utf8)
        bytes.withUnsafeBytes { buf in
            aftertalk_yorefs_reveal(buf.baseAddress, Int32(buf.count))
        }
    }

    static func requestAdminConnectLAN(url: String, tlsFingerprint: String, adminKey: String) -> Bool {
        let urlBytes = Array(url.utf8)
        let fpBytes = Array(tlsFingerprint.utf8)
        let keyBytes = Array(adminKey.utf8)
        let handled = urlBytes.withUnsafeBytes { uBuf in
            fpBytes.withUnsafeBytes { fBuf in
                keyBytes.withUnsafeBytes { kBuf in
                    aftertalk_admin_connect_lan(
                        uBuf.baseAddress, Int32(uBuf.count),
                        fBuf.baseAddress, Int32(fBuf.count),
                        kBuf.baseAddress, Int32(kBuf.count)
                    )
                }
            }
        }
        return handled != 0
    }

    static func requestAdminConnectP2P(adminKey: String, daemonPeerID: String) -> Bool {
        let keyBytes = Array(adminKey.utf8)
        let peerBytes = Array(daemonPeerID.utf8)
        let handled = keyBytes.withUnsafeBytes { kBuf in
            peerBytes.withUnsafeBytes { pBuf in
                aftertalk_admin_connect_p2p(
                    kBuf.baseAddress, Int32(kBuf.count),
                    pBuf.baseAddress, Int32(pBuf.count)
                )
            }
        }
        return handled != 0
    }

    static func requestAdminBrowsePath(path: String?) -> Bool {
        let pathBytes = Array((path ?? "").utf8)
        let handled = pathBytes.withUnsafeBytes { buf in
            aftertalk_admin_browse_path(buf.baseAddress, Int32(buf.count))
        }
        return handled != 0
    }

    static func notifyAdminDisconnect() {
        aftertalk_admin_disconnect()
    }
}

// MARK: - Async Browser `<input type="file">` Picker Bridge

/// Coordinates asynchronous browser `<input type="file">` selections from `PlatformBridge.chooseOpenURLsAsync`,
/// staging picked `File` bytes into WASI's in-memory filesystem under `/tmp/picked/<uuid>/<filename>`
/// so every shared screen, service, and codec reads standard `URL`s without `#if os(WASI)` guards.
@MainActor
final class WASIBrowserFilePicker {
    static let shared = WASIBrowserFilePicker()

    private struct PendingRequest {
        let directoryURL: URL
        var urls: [URL]
        let completion: @MainActor ([URL]) -> Void
    }

    private var nextReqID: UInt32 = 1
    private var pending: [UInt32: PendingRequest] = [:]

    private init() {}

    func pickFiles(
        allowsMultipleSelection: Bool,
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        let reqID = nextReqID
        nextReqID &+= 1
        if nextReqID == 0 { nextReqID = 1 }
        removeOldPicks()
        let dir = URL(fileURLWithPath: "/tmp/picked/\(UUID().uuidString)", isDirectory: true)
        pending[reqID] = PendingRequest(directoryURL: dir, urls: [], completion: completion)
        wasi_gui_pick_files(reqID, allowsMultipleSelection ? 1 : 0)
    }

    /// Folders of finished picks, oldest first. These files live in the page's memory.
    private var finished: [URL] = []

    /// Deletes all but the last few picks. An upload, a print job or an open disk image may still
    /// read from those.
    private func removeOldPicks() {
        while finished.count > 4 { try? FileManager.default.removeItem(at: finished.removeFirst()) }
    }

    /// Keeps `folder` until four newer ones exist.
    func retire(_ folder: URL) {
        finished.append(folder)
        removeOldPicks()
    }

    func addFile(reqID: UInt32, name: String, data: Data) {
        guard var req = pending[reqID] else { return }
        let sanitized = Self.sanitizePickedFilename(name)
        do {
            try FileManager.default.createDirectory(at: req.directoryURL, withIntermediateDirectories: true)
            var dest = req.directoryURL.appendingPathComponent(sanitized, isDirectory: false)
            if FileManager.default.fileExists(atPath: dest.path) {
                let ext = dest.pathExtension
                let stem = dest.deletingPathExtension().lastPathComponent
                var suffix = 2
                while FileManager.default.fileExists(atPath: dest.path) {
                    let candidate = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                    dest = req.directoryURL.appendingPathComponent(candidate, isDirectory: false)
                    suffix += 1
                }
            }
            try data.write(to: dest)
            req.urls.append(dest)
            pending[reqID] = req
        } catch {
            WASIAssetRegistry.log(3, "Failed to stage picked file '\(sanitized)': \(error)")
        }
    }

    func complete(reqID: UInt32) {
        guard let req = pending.removeValue(forKey: reqID) else { return }
        if !req.urls.isEmpty { finished.append(req.directoryURL) }
        req.completion(req.urls)
    }

    private static func sanitizePickedFilename(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "file.bin"
        }
        return cleaned
    }
}

// MARK: - Async Browser Image Decoder (`createImageBitmap` + 2D Canvas)

/// Bridges non-PNG raster image decoding (JPEG, GIF, WebP, BMP, QuickTime-embedded JPEG
/// inside PICT, etc.) to the browser's native `createImageBitmap` + `getImageData()` pipeline.
final class WASIBrowserImageDecoder: @unchecked Sendable {
    static let shared = WASIBrowserImageDecoder()

    private var nextReqID: UInt32 = 1
    private var pending: [UInt32: CheckedContinuation<(rgba: [UInt8], width: Int, height: Int)?, Never>] = [:]

    private init() {}

    func decode(_ data: Data) async -> (rgba: [UInt8], width: Int, height: Int)? {
        guard !data.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            let reqID = nextReqID
            nextReqID &+= 1
            if nextReqID == 0 { nextReqID = 1 }
            pending[reqID] = continuation
            data.withUnsafeBytes { buf in
                wasi_gui_decode_image(reqID, buf.baseAddress, Int32(buf.count))
            }
        }
    }

    func complete(reqID: UInt32, result: (rgba: [UInt8], width: Int, height: Int)?) {
        guard let continuation = pending.removeValue(forKey: reqID) else { return }
        continuation.resume(returning: result)
    }
}

private struct WASIBrowserLogHandler: LogHandler {
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .warning
    let label: String

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        let code: Int32 = switch level {
        case .trace: 0
        case .debug: 1
        case .info, .notice: 2
        case .warning: 3
        case .error, .critical: 4
        }
        WASIAssetRegistry.log(code, "[\(label)] \(message)")
    }
}

// MARK: - Browser Scene Wrapper (Classic Mac OS 9 Top Menu Bar + Real AfterTalkScene)

@MainActor
private struct BrowserDesktopScene: Scene {
    let inner: AfterTalkScene
    let appState: AppState

    func render() {
        // Render authentic Classic Mac OS 9 Platinum top menu bar in standalone browser demo mode;
        // omit the fake menu bar in Browser Admin (`/admin/`), desktop virtual LAN overlay mode,
        // or when a multi-window host supplies an explicit desktop working area.
        if !WASIVirtualEnvironment.isVirtualLANMode
            && !WASIAssetRegistry.isRemoteAdminMode
            && WASIAssetRegistry.hostWorkArea == nil {
            renderPlatinumMenuBar()
        }

        // Apply optional host-specified working area to Dear ImGui's main viewport so popup
        // clamping, modal centering, and initial window placement honor the host desktop bounds.
        if let workArea = WASIAssetRegistry.hostWorkArea, let vp = ImGui.GetMainViewport() {
            vp.pointee.WorkPos = ImVec2(workArea.x, workArea.y)
            vp.pointee.WorkSize = ImVec2(workArea.width, workArea.height)
        }

        // Drain any files dragged & dropped onto the browser canvas
        if !WASIAssetRegistry.pendingDroppedFiles.isEmpty {
            let drops = WASIAssetRegistry.pendingDroppedFiles
            WASIAssetRegistry.pendingDroppedFiles.removeAll()
            Application.externalFileDragState = .inactive
            // If dropped with coordinates over a Network Map node, stage files to /tmp and route via Network Map drop!
            if let firstPos = drops.first?.dropPos {
                var stagedURLs: [URL] = []
                let dropBatchDir = "/tmp/aftdrop-\(UUID().uuidString)"
                try? FileManager.default.createDirectory(atPath: dropBatchDir, withIntermediateDirectories: true)
                for drop in drops {
                    let safeName = drop.name.isEmpty ? "DroppedFile" : drop.name
                    let url = URL(fileURLWithPath: "\(dropBatchDir)/\(safeName)")
                    if (try? drop.data.write(to: url)) != nil {
                        stagedURLs.append(url)
                    }
                }
                // The map does not know what covers it, so a node behind another window is ruled out here.
                if !stagedURLs.isEmpty, UI.isPointerOverWindow(key: AfterTalkWindowID.main),
                   appState.handleExternalFileDropOnNetworkMap(urls: stagedURLs, windowKey: nil, position: firstPos) {
                    // Handled by the Network Map node under the pointer.
                    WASIBrowserFilePicker.shared.retire(URL(fileURLWithPath: dropBatchDir, isDirectory: true))
                } else {
                    try? FileManager.default.removeItem(atPath: dropBatchDir)
                    // The window under the pointer, which need not be the front one.
                    let target = appState.browserSessions.first {
                        $0.isOpen && UI.isPointerOverWindow(key: "###browser_\($0.id)")
                    }
                    for drop in drops {
                        WASIVirtualEnvironment.shared.handleDroppedFile(
                            name: drop.name,
                            data: drop.data,
                            onto: target,
                            appState: appState
                        )
                    }
                }
            } else {
                for drop in drops {
                    WASIVirtualEnvironment.shared.handleDroppedFile(
                        name: drop.name,
                        data: drop.data,
                        appState: appState
                    )
                }
            }
        }

        // Render the entire real AfterTalkGUI scene!
        inner.render()
    }

    private func renderPlatinumMenuBar() {
        guard ImGui.BeginMainMenuBar() else { return }

        if ImGui.BeginMenu("AfterTalk", true) {
            if ImGui.MenuItem("About AfterTalk...", nil, false, true) {
                appState.openAboutDialog()
            }
            _ = ImGui.MenuItem("Check for Updates...", nil, false, PlatformBridge.supportsSoftwareUpdates)
            ImGui.Separator()
            if ImGui.MenuItem("Settings...", "Cmd+,", false, true) {
                appState.openSettingsWindow()
            }
            ImGui.Separator()
            if ImGui.BeginMenu("Appearance", true) {
                let currentMode = appState.appearance.mode
                if ImGui.MenuItem("Match Browser", nil, currentMode == AppearanceMode.system.rawValue, true) {
                    appState.appearance.selectMode(.system)
                }
                if ImGui.MenuItem("Light Platinum", nil, currentMode == AppearanceMode.light.rawValue, true) {
                    appState.appearance.selectMode(.light)
                }
                if ImGui.MenuItem("Dark Platinum", nil, currentMode == AppearanceMode.dark.rawValue, true) {
                    appState.appearance.selectMode(.dark)
                }
                ImGui.EndMenu()
            }
            if ImGui.BeginMenu("Color Scheme", true) {
                for (index, scheme) in platinumSchemes.enumerated() {
                    let selected = !appState.appearance.usesSystemAccent && appState.appearance.schemeIndex == index
                    if ImGui.MenuItem(scheme.name, nil, selected, true) {
                        appState.appearance.selectScheme(index)
                    }
                }
                ImGui.EndMenu()
            }
            ImGui.EndMenu()
        }

        let focusedSession = appState.focusedSession
        let hasBrowser = focusedSession != nil
        let hasSelection = !(focusedSession?.selectedItems.isEmpty ?? true)
        let singleFile: AFPFileInfo? = {
            guard let items = focusedSession?.selectedItems,
                  items.count == 1, let first = items.first, !first.isDirectory else { return nil }
            return first
        }()
        let hasResourceFork = (singleFile?.resourceForkLength ?? 0) > 0

        if ImGui.BeginMenu("File", true) {
            if ImGui.MenuItem("Connect to Server...", "Cmd+K", false, true) {
                appState.openServerAddressModal()
            }
            if ImGui.MenuItem("Chooser...", "Cmd+2", false, true) {
                appState.openChooserWindow()
            }
            ImGui.Separator()
            if ImGui.MenuItem("New Folder...", "Cmd+N", false, hasBrowser) {
                focusedSession?.showNewFolderDialog = true
            }
            if ImGui.MenuItem("Open", "Cmd+O", false, hasSelection) {
                if let session = focusedSession {
                    for item in session.selectedItems {
                        if item.isDirectory {
                            session.openFolderInNewWindow(item, appState: appState)
                        } else {
                            session.openContentViewer(for: item)
                        }
                    }
                }
            }
            let hasMapSel = appState.showMainWindow
                && !appState.isMainWindowCompact
                && appState.mainWindowViewMode == .map
                && appState.networkMapState.selectedNodeID != nil
            let hasChooserSel = appState.hasSelectedChooserItemForGetInfo()
            if ImGui.MenuItem("Get Info", "Cmd+I", false, hasBrowser || hasMapSel || hasChooserSel) {
                if hasMapSel, let selID = appState.networkMapState.selectedNodeID {
                    let snap = appState.buildNetworkMapSnapshot()
                    if let node = snap.node(withID: selID) {
                        appState.openNetworkMapInspector(for: node)
                    }
                } else if hasChooserSel && !hasBrowser {
                    appState.openGetInfoForSelectedChooserItem()
                } else if let session = focusedSession {
                    if session.selectedItems.isEmpty {
                        appState.openConnectionInfo(for: session)
                    } else {
                        for item in session.selectedItems {
                            appState.openGetInfo(item: item, session: session)
                        }
                    }
                }
            }
            let isQuickLookFocused: Bool = {
                switch appState._focusedWindow {
                case .textViewer(let s): return s.quickLook.isOpen
                case .diskImageContentViewer(let d): return d.quickLook.isOpen
                default: return false
                }
            }()
            if ImGui.MenuItem("Quick Look", "Space", false, isQuickLookFocused || hasSelection || !(appState.focusedDiskImageSession?.selectedItems.isEmpty ?? true)) {
                if case .textViewer(let session) = appState._focusedWindow {
                    session.closeContentViewer()
                } else if case .diskImageContentViewer(let diskSession) = appState._focusedWindow {
                    diskSession.closeContentViewer()
                } else if let session = focusedSession {
                    session.toggleQuickLook()
                } else if let diskSession = appState.focusedDiskImageSession {
                    diskSession.toggleQuickLook()
                }
            }
            if ImGui.MenuItem("View Contents", nil, false, singleFile != nil) {
                if let session = focusedSession, let item = singleFile {
                    session.openContentViewer(for: item)
                }
            }
            if ImGui.MenuItem("View Resources", nil, false, hasResourceFork) {
                if let session = focusedSession, let item = singleFile {
                    session.openResourceViewer(for: item)
                }
            }
            if ImGui.MenuItem("Duplicate", "Cmd+D", false, hasSelection) {
                if let session = focusedSession {
                    session.duplicateItems(session.selectedItems)
                }
            }
            if ImGui.MenuItem("Download File", nil, false, singleFile != nil) {
                if let session = focusedSession, let item = singleFile {
                    WASIVirtualEnvironment.shared.downloadItem(item, from: session)
                }
            }
            ImGui.Separator()
            if ImGui.MenuItem("Close Window", "Cmd+W", false, true) {
                appState.closeCurrentWindow()
            }
            ImGui.EndMenu()
        }

        if ImGui.BeginMenu("Edit", true) {
            if ImGui.MenuItem("Cut", "Cmd+X", false, UI.isWantTextInput) {
                UI.sendTextEditShortcut(ImGuiKey_X)
            }
            if ImGui.MenuItem("Copy", "Cmd+C", false, UI.isWantTextInput || hasSelection) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_C)
                } else if let session = focusedSession, !session.selectedItems.isEmpty {
                    appState.fileClipboard = session.makeClipboard(for: session.selectedItems)
                }
            }
            if ImGui.MenuItem("Paste", "Cmd+V", false, UI.isWantTextInput || (hasBrowser && appState.fileClipboard != nil)) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_V)
                } else if let session = focusedSession, let clip = appState.fileClipboard {
                    session.pasteItems(from: clip)
                }
            }
            if ImGui.MenuItem("Select All", "Cmd+A", false, UI.isWantTextInput || hasBrowser) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_A)
                } else {
                    focusedSession?.selectAll()
                }
            }
            ImGui.Separator()
            if ImGui.MenuItem("Rename...", nil, false, focusedSession?.selectedItems.count == 1 && !UI.isWantTextInput) {
                focusedSession?.showRenameDialog = true
            }
            if ImGui.MenuItem("Delete...", nil, false, hasSelection && !UI.isWantTextInput) {
                focusedSession?.showDeleteDialog = true
            }
            let clipCap = appState.focusedClipboardCapability()
            ImGui.Separator()
            if ImGui.MenuItem("Pull Clipboard from Mac", nil, false, clipCap.canPull) {
                appState.pullFocusedClipboard()
            }
            if ImGui.MenuItem("Push Clipboard to Mac", nil, false, clipCap.canPush) {
                appState.pushFocusedClipboard()
            }
            if ImGui.MenuItem("Type Clipboard as Keystrokes", nil, false, clipCap.canType) {
                appState.typeFocusedClipboard()
            }
            ImGui.EndMenu()
        }

        let hasAnyFinder = hasBrowser || appState.focusedDiskImageSession != nil
        if ImGui.BeginMenu("View", true) {
            let isIcon = focusedSession?.viewMode == .icon || appState.focusedDiskImageSession?.viewMode == .icon
            let isList = focusedSession?.viewMode == .list || appState.focusedDiskImageSession?.viewMode == .list
            if ImGui.MenuItem("as Icons", nil, isIcon, hasAnyFinder) {
                focusedSession?.viewMode = .icon
                appState.focusedDiskImageSession?.viewMode = .icon
            }
            if ImGui.MenuItem("as List", nil, isList, hasAnyFinder) {
                focusedSession?.viewMode = .list
                appState.focusedDiskImageSession?.viewMode = .list
            }
            ImGui.Separator()
            if ImGui.MenuItem("by Name", nil, focusedSession?.sortColumn == .name, hasAnyFinder) {
                focusedSession?.sortColumn = .name
                focusedSession?.sortAscending = true
                focusedSession?.resort()
            }
            if ImGui.MenuItem("by Size", nil, focusedSession?.sortColumn == .size, hasAnyFinder) {
                focusedSession?.sortColumn = .size
                focusedSession?.sortAscending = false
                focusedSession?.resort()
            }
            if ImGui.MenuItem("by Kind", nil, focusedSession?.sortColumn == .kind, hasAnyFinder) {
                focusedSession?.sortColumn = .kind
                focusedSession?.sortAscending = true
                focusedSession?.resort()
            }
            if ImGui.MenuItem("by Date Modified", nil, focusedSession?.sortColumn == .date, hasAnyFinder) {
                focusedSession?.sortColumn = .date
                focusedSession?.sortAscending = false
                focusedSession?.resort()
            }
            ImGui.EndMenu()
        }

        if ImGui.BeginMenu("Special", true) {
            if ImGui.MenuItem("AppleTalk Tools", nil, appState.showAppleTalkTools, true) {
                appState.openAppleTalkToolsWindow()
            }
            if ImGui.MenuItem("Script Editor", nil, appState.showScriptEditor, true) {
                appState.openScriptEditorWindow()
            }
            if ImGui.MenuItem("LaserWriter Utility", nil, appState.showLaserWriterUtility, true) {
                appState.openLaserWriterUtilityWindow()
            }
            if ImGui.MenuItem("MCP Activity", nil, appState.showMCPActivity, true) {
                appState.openMCPActivityWindow()
            }
            if ImGui.MenuItem("Peers Activity", nil, appState.showP2PActivity, true) {
                appState.openP2PActivityWindow()
            }
            if ImGui.MenuItem("Mounted Volumes", nil, appState.showMountedVolumes, true) {
                appState.openMountedVolumesWindow()
            }
            if ImGui.MenuItem("Setup Assistant...", nil, appState.showSetupWizard, true) {
                appState.openSetupWizard()
            }
            ImGui.Separator()
            if ImGui.MenuItem("Platinum Widget Gallery", nil, appState.showWidgetGallery, true) {
                appState.showWidgetGallery.toggle()
            }
            ImGui.EndMenu()
        }

        if ImGui.BeginMenu("Window", true) {
            if ImGui.MenuItem("AfterTalk", nil, appState.showMainWindow, true) {
                appState.openMainWindow()
            }
            if ImGui.MenuItem("Settings", nil, appState.showSettings, true) {
                appState.openSettingsWindow()
            }
            if !appState.browserSessions.isEmpty {
                ImGui.Separator()
                for session in appState.browserSessions where session.isOpen {
                    let isFocused = (appState._focusedSession === session)
                    if ImGui.MenuItem("\(session.volumeName) (\(session.serverName))", nil, isFocused, true) {
                        SetWindowFocus.now("###browser_\(session.id)")
                    }
                }
            }
            if !appState.diskImageSessions.isEmpty {
                ImGui.Separator()
                for disk in appState.diskImageSessions where disk.isOpen {
                    if ImGui.MenuItem(disk.windowTitle, nil, false, true) {
                        SetWindowFocus.now("###diskimage_\(disk.id)")
                    }
                }
            }
            ImGui.EndMenu()
        }

        ImGui.EndMainMenuBar()
    }
}

// MARK: - WASI UserDefaults VFS Mirror (`~/.config/aftertalk/user_defaults_wasi.plist`)

/// Mirrors `UserDefaults.standard` losslessly to a binary property list inside the
/// IndexedDB-backed WASI VFS so every app preference (`AppState`, `P2PService`,
/// `FileSharingService`, `NodeIdentity`, etc.) survives full browser page reloads
/// regardless of `swift-corelibs-foundation`'s `CFPreferences` flush cadence on WASI.
private enum WASIUserDefaultsPersistence {
    nonisolated(unsafe) static var lastWrittenData: Data?
    nonisolated(unsafe) static var elapsedSinceCheck: Float = 0

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
            .appendingPathComponent("user_defaults_wasi.plist")
    }

    static func restoreIfPresent() {
        guard let data = try? Data(contentsOf: plistURL),
              let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = raw as? [String: Any] else {
            return
        }
        let defaults = UserDefaults.standard
        for (key, value) in dict {
            defaults.set(value, forKey: key)
        }
        lastWrittenData = encodeCurrentDefaults()
        elapsedSinceCheck = 0
    }

    static func tick(dt: Float) {
        elapsedSinceCheck += dt
        guard elapsedSinceCheck >= 0.75 else { return }
        elapsedSinceCheck = 0
        flushIfNeeded(force: false)
    }

    private static func encodeCurrentDefaults() -> Data? {
        let all = UserDefaults.standard.dictionaryRepresentation()
        var filtered: [String: Any] = [:]
        filtered.reserveCapacity(all.count)
        for (key, value) in all {
            if key.hasPrefix("NS") || key.hasPrefix("Apple") || key.hasPrefix("com.apple.") {
                continue
            }
            if PropertyListSerialization.propertyList(value, isValidFor: .xml) {
                filtered[key] = value
            }
        }
        return try? PropertyListSerialization.data(
            fromPropertyList: filtered,
            format: .xml,
            options: 0
        )
    }

    static func flushIfNeeded(force: Bool = false) {
        let defaults = UserDefaults.standard
        if force {
            defaults.synchronize()
        }
        guard let encoded = encodeCurrentDefaults() else { return }
        if !force && encoded == lastWrittenData {
            return
        }
        lastWrittenData = encoded
        let url = plistURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? encoded.write(to: url)
    }
}

// MARK: - Reactor Global State & C ABI Exports

nonisolated(unsafe) var wasiRuntimeReady = false
nonisolated(unsafe) var wasiAppState: AppState?
nonisolated(unsafe) private var g_application: Application?
nonisolated(unsafe) private var g_statusBar: StatusBarController?

func wasiUTF8String(_ ptr: UnsafeRawPointer?, _ len: Int32) -> String {
    guard let ptr, len > 0 else { return "" }
    let buf = UnsafeRawBufferPointer(start: ptr, count: Int(len))
    return String(decoding: buf, as: UTF8.self)
}

@_expose(wasm, "wasi_gui_alloc")
@_cdecl("wasi_gui_alloc")
func wasi_gui_alloc(_ size: Int32) -> UnsafeMutableRawPointer? {
    malloc(Int(max(1, size)))
}

@_expose(wasm, "wasi_gui_free")
@_cdecl("wasi_gui_free")
func wasi_gui_free(_ ptr: UnsafeMutableRawPointer?) {
    free(ptr)
}

/// Registers a raw binary asset (e.g. `"Fonts/Charcoal.ttf"`) fetched by the browser host.
@_expose(wasm, "wasi_gui_register_asset")
@_cdecl("wasi_gui_register_asset")
func wasi_gui_register_asset(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    let path = wasiUTF8String(pathPtr, pathLen)
    guard !path.isEmpty, let dataPtr, dataLen > 0 else { return }
    let data = Data(bytes: dataPtr, count: Int(dataLen))
    WASIAssetRegistry.assets[path] = data
}

/// Registers pre-decoded RGBA8888 pixel data for a named Classic Mac icon (e.g. `"folder_32"`).
@_expose(wasm, "wasi_gui_register_icon_rgba")
@_cdecl("wasi_gui_register_icon_rgba")
func wasi_gui_register_icon_rgba(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ width: Int32,
    _ height: Int32,
    _ rgbaPtr: UnsafeRawPointer?,
    _ rgbaLen: Int32
) {
    let name = wasiUTF8String(namePtr, nameLen)
    guard !name.isEmpty, width > 0, height > 0, let rgbaPtr, rgbaLen == width * height * 4 else { return }
    let bytes = Array(UnsafeRawBufferPointer(start: rgbaPtr, count: Int(rgbaLen)))
    WASIAssetRegistry.iconsRGBA[name] = (rgba: bytes, width: Int(width), height: Int(height))
}

/// Enables standalone Browser Admin mode (`/admin/`), skipping local virtual Mac
/// emulation and launching straight into the real Platinum `Connect to Remote Host`
/// 3-line key pairing dialog on the WebGL2 canvas. Call before `wasi_gui_init`.
@_expose(wasm, "wasi_gui_set_admin_mode")
@_cdecl("wasi_gui_set_admin_mode")
func wasi_gui_set_admin_mode(_ enabled: Int32) {
    WASIAssetRegistry.isRemoteAdminMode = (enabled != 0)
}

/// Pre-fills the 3-line `Admin Key or Link:` box (from `#key=...` or `#aftertalk://admin/...`
/// hash fragments) either before `wasi_gui_init` or live on `hashchange`.
@_expose(wasm, "wasi_gui_set_admin_prefill_key")
@_cdecl("wasi_gui_set_admin_prefill_key")
func wasi_gui_set_admin_prefill_key(_ ptr: UnsafeRawPointer?, _ len: Int32) {
    let key = wasiUTF8String(ptr, len)
    WASIAssetRegistry.pendingAdminPrefillKey = key
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.remoteHost.keyDraft = key
        state.remoteHost.errorMessage = ""
        if !state.remoteHost.sessionMode.isRemote {
            state.remoteHost.showSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        }
    }
}

/// Triggers remote admin pairing/connection with the supplied `aftadmin1...` or
/// `aftertalk://admin/...` key inside the live `AppState`. Returns `1` on success.
@_expose(wasm, "wasi_gui_admin_connect_key")
@_cdecl("wasi_gui_admin_connect_key")
func wasi_gui_admin_connect_key(_ ptr: UnsafeRawPointer?, _ len: Int32) -> Int32 {
    let key = wasiUTF8String(ptr, len)
    return MainActor.assumeIsolated {
        guard let state = wasiAppState else { return 0 }
        return state.remoteHost.connectWithAdminKey(key) ? 1 : 0
    }
}

/// Returns `1` when attached to a remote AfterTalk daemon, `0` otherwise.
@_expose(wasm, "wasi_gui_admin_is_connected")
@_cdecl("wasi_gui_admin_is_connected")
func wasi_gui_admin_is_connected() -> Int32 {
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return 0 }
        return state.remoteHost.sessionMode.isRemote ? 1 : 0
    }
}

/// Expands or collapses the `Direct LAN Connection (Advanced)` disclosure in
/// `HostSwitcherDialog` / `RemoteAdminKeyInputPanel`.
@_expose(wasm, "wasi_gui_admin_set_advanced_lan")
@_cdecl("wasi_gui_admin_set_advanced_lan")
func wasi_gui_admin_set_advanced_lan(_ open: Int32) {
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.remoteHost.showAdvancedLAN = (open != 0)
    }
}

/// Populates the Direct LAN WebSocket URL draft (used by headless E2E harnesses).
@_expose(wasm, "wasi_gui_admin_set_lan_draft")
@_cdecl("wasi_gui_admin_set_lan_draft")
func wasi_gui_admin_set_lan_draft(
    _ urlPtr: UnsafeRawPointer?,
    _ urlLen: Int32,
    _ fpPtr: UnsafeRawPointer?,
    _ fpLen: Int32
) {
    let urlStr = wasiUTF8String(urlPtr, urlLen)
    _ = (fpPtr, fpLen)
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.remoteHost.lanURLDraft = urlStr
    }
}

/// Triggers `connectViaDirectLAN` using the current LAN URL and optional Admin Key
/// drafts inside `AppState`. Returns `1` on acceptance/dispatch.
@_expose(wasm, "wasi_gui_admin_connect_lan")
@_cdecl("wasi_gui_admin_connect_lan")
func wasi_gui_admin_connect_lan() -> Int32 {
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return 0 }
        return state.remoteHost.connectViaDirectLAN(
            urlString: state.remoteHost.lanURLDraft,
            adminKey: state.remoteHost.keyDraft
        ) ? 1 : 0
    }
}

private struct WASILiveAdminServicePayload: Decodable {
    var id: String
    var kind: String
    var state: String
    var serverName: String?
}

private struct WASILiveAdminSessionPayload: Decodable {
    var hostName: String
    var hostID: String
    var daemonPeerID: String
    var role: String
    var transport: String?
    var lanAddress: String?
    var platform: String?
    var afterTalkVersion: String?
    var supportsEtherTalk: Bool?
    var supportsNetBoot: Bool?
    var supportsAirPrint: Bool?
    var supportsFUSE: Bool?
    var supportsFSKit: Bool?
    var supportsMCPTunnel: Bool?
    var supportsP2P: Bool?
    var supportsLANFallback: Bool?
    var services: [WASILiveAdminServicePayload]?
}

/// Applies a live authenticated remote daemon session (returned over real WebSocket /
/// WebRTC CBOR handshake + `getStatus`) directly into `AppState` and transitions the
/// Platinum UI into `AfterTalk — <Host>`.
@_expose(wasm, "wasi_gui_admin_apply_live_session")
@_cdecl("wasi_gui_admin_apply_live_session")
func wasi_gui_admin_apply_live_session(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) -> Int32 {
    guard let jsonPtr, jsonLen > 0 else { return 0 }
    let data = Data(bytes: jsonPtr, count: Int(jsonLen))
    guard let payload = try? JSONDecoder().decode(WASILiveAdminSessionPayload.self, from: data) else {
        return 0
    }
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        let role: AdminRole = (payload.role == "read_only") ? .readOnly : .admin
        let transport: RemoteHostTransportKind = (payload.transport == "lan_https") ? .lanHTTPS : .p2pDirect
        let saved = SavedRemoteHost(
            hostName: payload.hostName,
            hostID: payload.hostID,
            daemonPeerID: payload.daemonPeerID,
            daemonFingerprint: String(payload.daemonPeerID.prefix(8)).uppercased(),
            role: role,
            preferredTransport: transport,
            lanAddress: payload.lanAddress
        )
        state.remoteHost.upsertSavedHost(saved)
        let caps = DaemonHostCapabilities(
            platform: payload.platform ?? "Linux",
            hostName: payload.hostName,
            hostID: payload.hostID,
            afterTalkVersion: payload.afterTalkVersion ?? "1.0.0",
            supportsEtherTalk: payload.supportsEtherTalk ?? true,
            supportsNetBoot: payload.supportsNetBoot ?? true,
            supportsAirPrint: payload.supportsAirPrint ?? true,
            supportsFUSE: payload.supportsFUSE ?? true,
            supportsFSKit: payload.supportsFSKit ?? false,
            supportsMCPTunnel: payload.supportsMCPTunnel ?? true,
            supportsP2P: payload.supportsP2P ?? true,
            supportsLANFallback: payload.supportsLANFallback ?? true
        )
        let summaries: [DaemonServiceSummary] = (payload.services ?? []).compactMap { svc in
            guard let kind = DaemonServiceKind(rawValue: svc.kind) else { return nil }
            let st = DaemonServiceState(rawValue: svc.state) ?? .running
            return DaemonServiceSummary(id: svc.id, kind: kind, state: st)
        }
        state.remoteHost.attachSession(
            savedHost: saved,
            connectionState: .connected,
            capabilities: caps,
            remoteServices: summaries
        )
        // Hydrate live remote daemon service indicators into Settings tabs
        let afpRunning = summaries.contains { $0.kind == .afpServer && $0.state == .running }
        state.fileSharingService.isRunning = afpRunning
        if let afpName = (payload.services ?? []).first(where: { $0.kind == "afp_server" })?.serverName, !afpName.isEmpty {
            state.fileSharingService.serverName = afpName
        } else {
            state.fileSharingService.serverName = payload.hostName
        }
        state.remoteManagementService.isRunning = true
        state.remoteManagementService.allowP2P = caps.supportsP2P
        state.remoteManagementService.allowMCPTunneling = caps.supportsMCPTunnel
        state.remoteManagementService.lanFallbackEnabled = caps.supportsLANFallback

        state.remoteHost.keyDraft = ""
        state.remoteHost.lanURLDraft = ""
        state.remoteHost.errorMessage = ""
        state.remoteHost.showSwitcher = false
        state.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
    }
    return 1
}

private struct WASIRemoteDirEntryPayload: Decodable {
    var name: String
    var fullPath: String
    var isDirectory: Bool
    var sizeBytes: UInt64?
    var isReadable: Bool?
    var isWritable: Bool?
}

private struct WASIRemoteDirListingPayload: Decodable {
    var path: String
    var parentPath: String?
    var allowedRoots: [String]?
    var entries: [WASIRemoteDirEntryPayload]
    var omittedEntries: Int?
    var error: String?
}

/// Applies a live `browseHostPath` directory listing received over WebRTC `"admin"`
/// CBOR RPC directly into `appState.remoteHost.folderBrowser`.
@_expose(wasm, "wasi_gui_admin_apply_directory_listing")
@_cdecl("wasi_gui_admin_apply_directory_listing")
func wasi_gui_admin_apply_directory_listing(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) -> Int32 {
    guard let jsonPtr, jsonLen > 0 else { return 0 }
    let data = Data(bytes: jsonPtr, count: Int(jsonLen))
    guard let payload = try? JSONDecoder().decode(WASIRemoteDirListingPayload.self, from: data) else {
        return 0
    }
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        if let err = payload.error, !err.isEmpty {
            state.remoteHost.folderBrowser.errorMessage = err
            state.remoteHost.folderBrowser.isLoading = false
            return
        }
        state.remoteHost.folderBrowser.currentPath = payload.path
        state.remoteHost.folderBrowser.parentPath = payload.parentPath
        state.remoteHost.folderBrowser.allowedRoots = payload.allowedRoots ?? []
        state.remoteHost.folderBrowser.entries = payload.entries.map { e in
            RemoteHostDirectoryEntry(
                name: e.name,
                fullPath: e.fullPath,
                isDirectory: e.isDirectory,
                sizeBytes: e.sizeBytes ?? 0,
                isReadable: e.isReadable ?? true,
                isWritable: e.isWritable ?? true
            )
        }
        state.remoteHost.folderBrowser.omittedEntries = payload.omittedEntries ?? 0
        state.remoteHost.folderBrowser.selectedIndex = -1
        state.remoteHost.folderBrowser.errorMessage = ""
        state.remoteHost.folderBrowser.isLoading = false
    }
    return 1
}

/// Opens Settings on the specified pane index (`0` = AppleShare / File Sharing,
/// `14` = Remote Management) in Browser Admin mode.
@_expose(wasm, "wasi_gui_admin_open_settings")
@_cdecl("wasi_gui_admin_open_settings")
func wasi_gui_admin_open_settings(_ paneIndex: Int32) {
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.selectedSettingsTab = paneIndex
        state.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
    }
}

/// Opens the Classic Platinum `Choose Folder on <Host>` modal and triggers a live
/// CBOR `browseHostPath` RPC over WebRTC.
@_expose(wasm, "wasi_gui_admin_open_folder_browser")
@_cdecl("wasi_gui_admin_open_folder_browser")
func wasi_gui_admin_open_folder_browser() {
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.remoteHost.openFolderBrowser(initialPath: nil) { _ in }
    }
}

/// Displays a live daemon/transport error inside the Platinum `Connect to Remote Host` dialog.
@_expose(wasm, "wasi_gui_admin_set_error")
@_cdecl("wasi_gui_admin_set_error")
func wasi_gui_admin_set_error(_ ptr: UnsafeRawPointer?, _ len: Int32) {
    let msg = wasiUTF8String(ptr, len)
    MainActor.assumeIsolated {
        guard let state = wasiAppState else { return }
        state.remoteHost.errorMessage = msg
        state.remoteHost.showSwitcher = true
        SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
    }
}

/// Disconnects the current remote host session cleanly (returning `/admin/` to pairing).
@_expose(wasm, "wasi_gui_admin_disconnect")
@_cdecl("wasi_gui_admin_disconnect")
func wasi_gui_admin_disconnect() {
    MainActor.assumeIsolated {
        wasiAppState?.remoteHost.disconnect()
    }
}

/// Initializes the Swift concurrency reactor, `AppState`, live in-browser AppleTalk/AFP 2.2
/// virtual environment, and Dear ImGui + Platinum WebGL2 context.
@_expose(wasm, "wasi_gui_init")
@_cdecl("wasi_gui_init")
func wasi_gui_init(
    _ width: Float,
    _ height: Float,
    _ dpiScale: Float,
    _ isDark: Int32,
    _ isMacOS: Int32
) -> Int32 {
    if !wasiRuntimeReady {
        _createExecutors(factory: ReactorExecutorFactory.self)
        LoggingSystem.bootstrap { label in WASIBrowserLogHandler(logLevel: .warning, label: label) }
        wasiRuntimeReady = true
    }

    WASIAssetRegistry.systemPrefersDark = (isDark != 0)

    MainActor.assumeIsolated {
        // Hydrate UserDefaults from IndexedDB-backed WASI VFS BEFORE AppState() reads
        // preferences, P2P identity, FileSharing config, and SavedServerStore.
        WASIUserDefaultsPersistence.restoreIfPresent()

        let appState = AppState()
        appState.hasCompletedSetupWizard = true
        appState.showSetupWizard = false
        if WASIAssetRegistry.isRemoteAdminMode {
            // Standalone Browser Admin (`/admin/`): start cleanly on the real Swift/ImGui
            // 3-line Platinum `Connect to Remote Host` dialog with zero local virtual Macs.
            appState.showMainWindow = false
            appState.remoteHost.showSwitcher = true
            if let prefill = WASIAssetRegistry.pendingAdminPrefillKey, !prefill.isEmpty {
                appState.remoteHost.keyDraft = prefill
            }
        } else {
            appState.showMainWindow = true
        }
        appState.isMainWindowCompact = false
        if !WASIVirtualEnvironment.isVirtualLANMode {
            if let savedMode = WASIAssetRegistry.readStorage("aftertalk.appearance"),
               let rawInt = Int32(savedMode),
               let mode = AppearanceMode(rawValue: rawInt) {
                appState.appearance.mode = mode.rawValue
            } else {
                appState.appearance.mode = AppearanceMode.system.rawValue
            }
        }
        wasiAppState = appState

        let innerScene = AfterTalkScene(state: appState)
        let desktopScene = BrowserDesktopScene(inner: innerScene, appState: appState)
        let app = Application.shared
        app.appName = "AfterTalk"
        app.showsMainWindow = true
        g_application = app

        app.startWASI(
            desktopScene,
            width: width,
            height: height,
            dpiScale: dpiScale,
            macOSBehaviors: isMacOS != 0,
            onConfigure: { scale in
                AppFonts.load(dpiScale: scale)
                appState.appearance.applyScheme()
                appState.appearance.applyMode()
            },
            onWillTerminate: {
                // In the browser, "Quit AfterTalk" cleanly hides AfterTalk's floating
                // windows rather than aborting the WASM runtime so the tray icon stays live.
                appState.showMainWindow = false
                appState.showSettings = false
                appState.showCustomizeToolbar = false
                appState.showSetupWizard = false
                appState.showAbout = false
                appState.showWidgetGallery = false
                appState.showMountedVolumes = false
                appState.showAppleTalkTools = false
                appState.showProgramLinking = false
                appState.showScriptEditor = false
                appState.showHelperMonitor = false
                appState.showP2PActivity = false
                appState.showAppleShareActivity = false
                appState.showBackupActivity = false
                appState.showPrinters = false
                appState.showRouterActivity = false
                appState.showRetroProxyLog = false
                appState.showTimeActivity = false
                appState.showNetBootActivity = false
                appState.showARAPActivity = false
                appState.showMCPActivity = false
                appState.addressDraft.isOpen = false
                for session in appState.browserSessions {
                    session.isOpen = false
                }
                for disk in appState.diskImageSessions {
                    disk.isOpen = false
                }
            }
        )

        // In standalone Browser Admin mode (`/admin/`), skip local virtual Mac emulation.
        if !WASIAssetRegistry.isRemoteAdminMode {
            // Boot the live in-process Classic Mac AppleTalk + AFP 2.2 virtual network and open Macintosh HD!
            WASIVirtualEnvironment.shared.boot(appState: appState)
        }

        // Attach the live pure-Swift WebMCP bridge to AppState so navigator.modelContext calls
        // dispatch straight against our live EtherTalk Phase 2 node and log to MCP Activity.
        WASIMCPBridge.shared.attach(appState: appState)

        // Start the cross-platform `StatusBarController` backed by WASI `SystemTray`
        // so the browser taskbar tray icon renders the exact live AfterTalk menu.
        let statusBar = StatusBarController(appState: appState)
        statusBar.start()
        g_statusBar = statusBar
    }

    _ = ReactorExecutor.shared.poll(budget: 4_000)
    return 0
}

/// Drains pending Swift async tasks and timers cooperatively.
@_expose(wasm, "wasi_gui_poll")
@_cdecl("wasi_gui_poll")
func wasi_gui_poll() -> Int32 {
    guard wasiRuntimeReady else { return -1 }
    return ReactorExecutor.shared.poll(budget: 4_000)
}

/// Renders one frame of `AfterTalkGUI` and returns the byte offset of `CImGui_WasiFrameHeader`
/// inside WASM linear memory for zero-copy WebGL2 submission (0 if uninitialized).
@_expose(wasm, "wasi_gui_frame")
@_cdecl("wasi_gui_frame")
func wasi_gui_frame(
    _ dt: Float,
    _ width: Float,
    _ height: Float,
    _ dpiScale: Float
) -> UInt32 {
    guard wasiRuntimeReady else { return 0 }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    WASIUserDefaultsPersistence.tick(dt: dt)
    return MainActor.assumeIsolated {
        guard let ptr = g_application?.stepFrame(dt: dt, width: width, height: height, dpiScale: dpiScale) else {
            return 0
        }
        return UInt32(truncatingIfNeeded: UInt(bitPattern: ptr))
    }
}

/// Returns `1` while the GUI has active animations (Network Map packet pulses,
/// transceiver LEDs, or smooth camera panning) or new EtherTalk network traffic
/// pending a redraw, and `0` when completely idle (enabling 0% idle CPU rendering).
@_expose(wasm, "wasi_gui_needs_animation_frame")
@_cdecl("wasi_gui_needs_animation_frame")
func wasi_gui_needs_animation_frame() -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    if Application.hasPendingRedraw {
        return 1
    }
    return MainActor.assumeIsolated {
        if Application.needsAnimationFrame {
            return 1
        }
        if let appState = wasiAppState,
           appState.isNetworkMapVisible,
           appState.networkMapState.needsAnimationFrame {
            return 1
        }
        return 0
    }
}

/// Synchronously flushes `UserDefaults.standard` to the WASI VFS so the browser host
/// can commit dirty VFS files to IndexedDB on `visibilitychange`, `pagehide`, or handoff.
@_expose(wasm, "aftertalk_flush_persistence")
@_cdecl("aftertalk_flush_persistence")
func aftertalk_flush_persistence() {
    guard wasiRuntimeReady else { return }
    _ = ReactorExecutor.shared.poll(budget: 2_000)
    WASIUserDefaultsPersistence.flushIfNeeded(force: true)
}

/// Gracefully shuts down active browser network services (sending P2P `bye` without
/// clearing the user's persisted enabled flag) and flushes persistence before tab handoff.
@_expose(wasm, "aftertalk_demo_shutdown")
@_cdecl("aftertalk_demo_shutdown")
func aftertalk_demo_shutdown() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.shutdownForHandoff(appState: wasiAppState)
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    WASIUserDefaultsPersistence.flushIfNeeded(force: true)
}

@_expose(wasm, "wasi_gui_mouse_pos")
@_cdecl("wasi_gui_mouse_pos")
func wasi_gui_mouse_pos(_ x: Float, _ y: Float) {
    CImGui_WASI_AddMousePos(x, y)
}

@_expose(wasm, "wasi_gui_mouse_button")
@_cdecl("wasi_gui_mouse_button")
func wasi_gui_mouse_button(_ button: Int32, _ down: Int32) {
    CImGui_WASI_AddMouseButton(button, down != 0)
}

@_expose(wasm, "wasi_gui_mouse_wheel")
@_cdecl("wasi_gui_mouse_wheel")
func wasi_gui_mouse_wheel(_ dx: Float, _ dy: Float) {
    CImGui_WASI_AddMouseWheel(dx, dy)
}

@_expose(wasm, "wasi_gui_key")
@_cdecl("wasi_gui_key")
func wasi_gui_key(_ imguiKey: Int32, _ down: Int32) {
    CImGui_WASI_AddKey(imguiKey, down != 0)
}

@_expose(wasm, "wasi_gui_mod")
@_cdecl("wasi_gui_mod")
func wasi_gui_mod(_ ctrl: Int32, _ shift: Int32, _ alt: Int32, _ superMod: Int32) {
    CImGui_WASI_AddModifiers(ctrl != 0, shift != 0, alt != 0, superMod != 0)
}

@_expose(wasm, "wasi_gui_text")
@_cdecl("wasi_gui_text")
func wasi_gui_text(_ utf8Ptr: UnsafePointer<CChar>?, _ len: Int32) {
    CImGui_WASI_AddTextUTF8(utf8Ptr, len)
}

@_expose(wasm, "wasi_gui_set_clipboard_cache")
@_cdecl("wasi_gui_set_clipboard_cache")
func wasi_gui_set_clipboard_cache(_ utf8Ptr: UnsafePointer<CChar>?, _ len: Int32) {
    CImGui_WASI_SetClipboardCache(utf8Ptr, len)
}

@_expose(wasm, "wasi_gui_set_dark_mode")
@_cdecl("wasi_gui_set_dark_mode")
func wasi_gui_set_dark_mode(_ isDark: Int32) {
    WASIAssetRegistry.systemPrefersDark = (isDark != 0)
    MainActor.assumeIsolated {
        wasiAppState?.appearance.applyMode()
    }
}

/// Explicit Light / Dark / System mode setter callable from browser toolbar or E2E tests.
/// 0 = system, 1 = light, 2 = dark
@_expose(wasm, "wasi_gui_set_appearance_mode")
@_cdecl("wasi_gui_set_appearance_mode")
func wasi_gui_set_appearance_mode(_ mode: Int32) {
    MainActor.assumeIsolated {
        guard let appState = wasiAppState else { return }
        switch mode {
        case 1:
            appState.appearance.selectMode(.light)
            WASIAssetRegistry.writeStorage("aftertalk.appearance", value: "\(AppearanceMode.light.rawValue)")
        case 2:
            appState.appearance.selectMode(.dark)
            WASIAssetRegistry.writeStorage("aftertalk.appearance", value: "\(AppearanceMode.dark.rawValue)")
        default:
            appState.appearance.selectMode(.system)
            WASIAssetRegistry.writeStorage("aftertalk.appearance", value: "\(AppearanceMode.system.rawValue)")
        }
    }
}

@_expose(wasm, "wasi_gui_set_focused")
@_cdecl("wasi_gui_set_focused")
func wasi_gui_set_focused(_ focused: Int32) {
    WASIAssetRegistry.isBrowserFocused = (focused != 0)
    CImGui_WASI_SetFocused(focused != 0)
}

/// Updates live browser HTML5 drag-hover coordinates (`dragenter`/`dragover`/`dragleave`)
/// so Network Map nodes highlight smoothly during OS file drags in `/demo/`.
@_expose(wasm, "wasi_gui_drag_hover")
@_cdecl("wasi_gui_drag_hover")
func wasi_gui_drag_hover(_ active: Int32, _ x: Float, _ y: Float) {
    MainActor.assumeIsolated {
        if active != 0 {
            Application.externalFileDragState = ExternalFileDragState(
                isActive: true,
                windowKey: nil,
                position: ImVec2(x, y)
            )
        } else {
            Application.externalFileDragState = .inactive
        }
    }
}

/// Accepts a file dropped onto the browser canvas (`.dsk`, `.img`, `.sit`, `.hqx`, `.bin`, or any file).
@_expose(wasm, "wasi_gui_drop_file")
@_cdecl("wasi_gui_drop_file")
func wasi_gui_drop_file(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    let name = wasiUTF8String(namePtr, nameLen)
    guard !name.isEmpty, let dataPtr, dataLen >= 0 else { return }
    let data = dataLen > 0 ? Data(bytes: dataPtr, count: Int(dataLen)) : Data()
    WASIAssetRegistry.pendingDroppedFiles.append((name: name, data: data, dropPos: nil))
}

/// Accepts a file dropped onto the browser canvas at explicit logical canvas coordinates `(x, y)`.
@_expose(wasm, "wasi_gui_drop_file_at")
@_cdecl("wasi_gui_drop_file_at")
func wasi_gui_drop_file_at(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32,
    _ x: Float,
    _ y: Float
) {
    let name = wasiUTF8String(namePtr, nameLen)
    guard !name.isEmpty, let dataPtr, dataLen >= 0 else { return }
    let data = dataLen > 0 ? Data(bytes: dataPtr, count: Int(dataLen)) : Data()
    // A page gets no pointer events during a drag, so the window under the pointer is not known yet.
    CImGui_WASI_AddMousePos(x, y)
    WASIAssetRegistry.pendingDroppedFiles.append((name: name, data: data, dropPos: ImVec2(x, y)))
}

/// Stages one file selected via the browser `<input type="file">` picker for `reqId`
/// into WASI's in-memory filesystem under `/tmp/picked/<uuid>/<filename>`.
@_expose(wasm, "wasi_gui_file_picker_add_file")
@_cdecl("wasi_gui_file_picker_add_file")
func wasi_gui_file_picker_add_file(
    _ reqId: UInt32,
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let name = wasiUTF8String(namePtr, nameLen)
    let data: Data = (dataPtr != nil && dataLen > 0)
        ? Data(bytes: dataPtr!, count: Int(dataLen))
        : Data()
    MainActor.assumeIsolated {
        WASIBrowserFilePicker.shared.addFile(reqID: reqId, name: name, data: data)
    }
}

/// Finalizes an in-flight browser `<input type="file">` picker request (with 0 or more staged files)
/// and pumps the Swift cooperative reactor so uploads, print jobs, and disk image opens start immediately.
@_expose(wasm, "wasi_gui_file_picker_complete")
@_cdecl("wasi_gui_file_picker_complete")
func wasi_gui_file_picker_complete(_ reqId: UInt32) {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        WASIBrowserFilePicker.shared.complete(reqID: reqId)
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
}

/// Completes an asynchronous browser image decode started by `wasi_gui_decode_image`,
/// resuming the awaiting Swift continuation with `(rgba, width, height)` (or `nil` on decode
/// failure / non-image bytes) and pumping the Swift cooperative reactor.
@_expose(wasm, "wasi_gui_complete_image_decode")
@_cdecl("wasi_gui_complete_image_decode")
func wasi_gui_complete_image_decode(
    _ reqId: UInt32,
    _ width: Int32,
    _ height: Int32,
    _ rgbaPtr: UnsafeRawPointer?,
    _ rgbaLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let w = Int(width)
    let h = Int(height)
    let expectedBytes = (w > 0 && h > 0 && w <= 4096 && h <= 4096) ? (w * h * 4) : 0
    let decoded: (rgba: [UInt8], width: Int, height: Int)?
    if expectedBytes > 0, let rgbaPtr, Int(rgbaLen) == expectedBytes {
        let bytes = Array(UnsafeRawBufferPointer(start: rgbaPtr, count: expectedBytes))
        decoded = (rgba: bytes, width: w, height: h)
    } else {
        decoded = nil
    }
    WASIBrowserImageDecoder.shared.complete(reqID: reqId, result: decoded)
    _ = ReactorExecutor.shared.poll(budget: 4_000)
}

// MARK: - Multi-Window Host C-ABI Exports (Per-Window Draw Lists & Window Control)

/// Returns the WASM linear-memory byte offset of `CImGui_WasiWindowsHeader` populated by the
/// most recent `wasi_gui_frame()` call, enabling external multi-window hosts to render each
/// active visible AfterTalk root window in its own real desktop window (`0` if uninitialized).
@_expose(wasm, "wasi_gui_get_windows_packet")
@_cdecl("wasi_gui_get_windows_packet")
func wasi_gui_get_windows_packet() -> UInt32 {
    guard wasiRuntimeReady, let ptr = CImGui_WASI_GetWindowsPacket() else { return 0 }
    return UInt32(truncatingIfNeeded: UInt(bitPattern: ptr))
}

/// Focuses and raises the Dear ImGui root window identified by `id` (`CImGui_WasiWindowDesc.id`).
@_expose(wasm, "wasi_gui_focus_window")
@_cdecl("wasi_gui_focus_window")
func wasi_gui_focus_window(_ id: UInt32) {
    guard wasiRuntimeReady else { return }
    CImGui_WASI_FocusWindowByID(id)
}

/// Updates the desktop logical position `(x, y)` of the Dear ImGui window identified by `id`.
@_expose(wasm, "wasi_gui_set_window_pos")
@_cdecl("wasi_gui_set_window_pos")
func wasi_gui_set_window_pos(_ id: UInt32, _ x: Float, _ y: Float) {
    guard wasiRuntimeReady else { return }
    CImGui_WASI_SetWindowPosByID(id, x, y)
}

/// Maps a raw Dear ImGui window name (preserving its `###...` stable ID suffix) to the owning
/// `AppState` window or session close handler. Returns `true` if a matching window was closed.
@MainActor
private func closeAfterTalkWindowByRawName(_ rawName: String, appState: AppState) -> Bool {
    if rawName == "Platinum Widget Gallery" {
        appState.showWidgetGallery = false
        return true
    }

    guard let hashRange = rawName.range(of: "###") else { return false }
    let idSuffix = String(rawName[hashRange.lowerBound...])

    switch idSuffix {
    case AfterTalkWindowID.main:
        appState.hideMainWindow()
        return true
    case AfterTalkWindowID.customizeToolbar:
        appState.showCustomizeToolbar = false
        return true
    case AfterTalkWindowID.serverAddress:
        appState.addressDraft.isOpen = false
        appState.addressDraft.error = ""
        return true
    case AfterTalkWindowID.login:
        appState.login.cancel()
        return true
    case AfterTalkWindowID.changePassword:
        appState.login.cancelChangePassword()
        return true
    case AfterTalkWindowID.volumeSelect:
        appState.dismissVolumeSelect()
        return true
    case AfterTalkWindowID.settings:
        appState.showSettings = false
        return true
    case AfterTalkWindowID.appleShareActivity:
        appState.showAppleShareActivity = false
        return true
    case AfterTalkWindowID.backupActivity:
        appState.showBackupActivity = false
        return true
    case AfterTalkWindowID.printers:
        appState.showPrinters = false
        return true
    case AfterTalkWindowID.mountedVolumes:
        appState.showMountedVolumes = false
        return true
    case AfterTalkWindowID.appleTalkTools:
        appState.showAppleTalkTools = false
        appState.pingService.stop()
        appState.networkInspector.stopAll()
        appState.packetMonitor.stop()
        return true
    case AfterTalkWindowID.routerActivity:
        appState.showRouterActivity = false
        return true
    case AfterTalkWindowID.programLinking:
        appState.showProgramLinking = false
        appState.ppcService.stop()
        return true
    case AfterTalkWindowID.scriptEditor:
        appState.showScriptEditor = false
        appState.scriptEditorService.stop()
        return true
    case AfterTalkWindowID.helperMonitor:
        appState.showHelperMonitor = false
        appState.helperMonitor.disconnect()
        return true
    case AfterTalkWindowID.p2pActivity:
        appState.showP2PActivity = false
        return true
    case AfterTalkWindowID.retroProxyLog:
        appState.showRetroProxyLog = false
        return true
    case AfterTalkWindowID.timeActivity:
        appState.showTimeActivity = false
        return true
    case AfterTalkWindowID.netBootActivity:
        appState.showNetBootActivity = false
        return true
    case AfterTalkWindowID.arapActivity:
        appState.showARAPActivity = false
        return true
    case AfterTalkWindowID.mcpActivity:
        appState.showMCPActivity = false
        return true
    case AfterTalkWindowID.mcpAgentInstructions:
        appState.closeMCPAgentInstructions()
        return true
    case AfterTalkWindowID.setupWizard:
        appState.setupWizard.skip(appState: appState)
        return true
    case AfterTalkWindowID.about:
        appState.showAbout = false
        return true
    case AfterTalkWindowID.updateDialog:
        appState.showUpdateDialog = false
        return true
    case "###error_alert":
        appState.dismissErrorAlert()
        return true
    case ANAAudioDialog.windowID:
        appState.anaService.audioController.isOpen = false
        appState.anaService.audioController.stop()
        return true
    default:
        break
    }

    if idSuffix.hasPrefix("###browser_") {
        let key = String(idSuffix.dropFirst("###browser_".count))
        if let session = appState.browserSessions.first(where: { "\($0.id)" == key }) {
            appState.requestClose([session])
            return true
        }
    } else if idSuffix.hasPrefix("###textviewer_") {
        let key = String(idSuffix.dropFirst("###textviewer_".count))
        if let session = appState.browserSessions.first(where: { "\($0.id)" == key }) {
            session.closeContentViewer()
            return true
        }
    } else if idSuffix.hasPrefix("###rsrcviewer_") {
        let key = String(idSuffix.dropFirst("###rsrcviewer_".count))
        if let session = appState.browserSessions.first(where: { "\($0.id)" == key }) {
            session.closeResourceViewer()
            return true
        }
    } else if idSuffix.hasPrefix("###diskimage_") {
        let key = String(idSuffix.dropFirst("###diskimage_".count))
        if let disk = appState.diskImageSessions.first(where: { "\($0.id)" == key }) {
            disk.isOpen = false
            return true
        }
    } else if idSuffix.hasPrefix("###dimg_text_") {
        let key = String(idSuffix.dropFirst("###dimg_text_".count))
        if let disk = appState.diskImageSessions.first(where: { "\($0.id)" == key }) {
            disk.closeContentViewer()
            return true
        }
    } else if idSuffix.hasPrefix("###dimg_rsrc_") {
        let key = String(idSuffix.dropFirst("###dimg_rsrc_".count))
        if let disk = appState.diskImageSessions.first(where: { "\($0.id)" == key }) {
            disk.closeResourceViewer()
            return true
        }
    } else if idSuffix.hasPrefix("###getinfo_") {
        let key = String(idSuffix.dropFirst("###getinfo_".count))
        if let entry = appState.getInfoWindows.first(where: { "\($0.windowID)" == key }) {
            entry.isOpen = false
            return true
        }
    } else if idSuffix.hasPrefix("###conninfo_") {
        let key = String(idSuffix.dropFirst("###conninfo_".count))
        if let entry = appState.connectionInfoWindows.first(where: { "\($0.windowID)" == key }) {
            entry.isOpen = false
            return true
        }
    } else if idSuffix.hasPrefix("###ana_screen_") {
        if let win = appState.anaService.remoteWindows.first(where: { $0.windowID == idSuffix }) {
            appState.anaService.disconnectRemoteWindow(win)
            return true
        }
    } else if idSuffix.hasPrefix("###ana_chat_") {
        if let win = appState.anaService.chatWindows.first(where: { $0.windowID == idSuffix }) {
            appState.anaService.closeChatWindow(win)
            return true
        }
    } else if idSuffix.hasPrefix("###timbuktu_screen_") {
        if let win = appState.timbuktuService.remoteWindows.first(where: { $0.windowID == idSuffix }) {
            appState.timbuktuService.disconnectRemoteWindow(win)
            return true
        }
    }

    return false
}

/// Closes the AfterTalk window or session identified by `id` (`CImGui_WasiWindowDesc.id`).
/// Returns `1` if matched and closed, or `0` otherwise.
@_expose(wasm, "wasi_gui_close_window")
@_cdecl("wasi_gui_close_window")
func wasi_gui_close_window(_ id: UInt32) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    var nameBuf = [CChar](repeating: 0, count: 512)
    let len = nameBuf.withUnsafeMutableBufferPointer { ptr in
        CImGui_WASI_GetWindowNameByID(id, ptr.baseAddress, Int32(ptr.count))
    }
    guard len > 0 else { return 0 }
    let rawName = nameBuf.withUnsafeBytes { raw in
        String(decoding: raw.prefix(Int(len)), as: UTF8.self)
    }
    let closed = MainActor.assumeIsolated {
        guard let appState = wasiAppState else { return false }
        return closeAfterTalkWindowByRawName(rawName, appState: appState)
    }
    if closed {
        _ = ReactorExecutor.shared.poll(budget: 1_000)
    }
    return closed ? 1 : 0
}

/// Configures an optional desktop working area rect `(x, y, w, h)` for multi-window hosts.
/// When `w > 0 && h > 0`, `BrowserDesktopScene` and initial window placement use this rect
/// directly instead of `/demo/`'s menu bar / taskbar assumptions; pass `w <= 0 || h <= 0` to reset.
@_expose(wasm, "wasi_gui_set_work_area")
@_cdecl("wasi_gui_set_work_area")
func wasi_gui_set_work_area(_ x: Float, _ y: Float, _ w: Float, _ h: Float) {
    if w > 0 && h > 0 {
        WASIAssetRegistry.hostWorkArea = WASIHostWorkArea(x: x, y: y, width: w, height: h)
    } else {
        WASIAssetRegistry.hostWorkArea = nil
    }
}

// MARK: - Core Windowing & Overlay C-ABI Exports

/// Fast pointer hit-test against visible AfterTalk floating windows, popups, and active drags.
/// Returns `1` if `(x, y)` (logical viewport coordinates) hits an AfterTalk window/widget,
/// or `0` if it falls on transparent desktop space so the host can pass pointer events through.
@_expose(wasm, "aftertalk_hit_test")
@_cdecl("aftertalk_hit_test")
func aftertalk_hit_test(_ x: Float, _ y: Float) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    return CImGui_WASI_HitTest(x, y) ? 1 : 0
}

/// Re-opens and focuses AfterTalk's Chooser window (called when double-clicking the AfterTalk
/// desktop icon in transparent desktop overlay mode).
@_expose(wasm, "aftertalk_open_chooser")
@_cdecl("aftertalk_open_chooser")
func aftertalk_open_chooser() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        wasiAppState?.openMainWindow(compact: false)
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Writes visible top-level AfterTalk window bounding boxes as a JSON array of
/// `[x, y, width, height]` objects into `outPtr` for diagnostics and E2E verification.
@_expose(wasm, "aftertalk_window_rects_json")
@_cdecl("aftertalk_window_rects_json")
func aftertalk_window_rects_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard wasiRuntimeReady, let outPtr, outCap > 0 else { return -1 }
    let maxRects = 32
    var buf = [Float](repeating: 0, count: maxRects * 4)
    let count = buf.withUnsafeMutableBufferPointer { ptr in
        Int(CImGui_WASI_GetWindowRects(ptr.baseAddress, Int32(maxRects)))
    }
    var parts: [String] = []
    parts.reserveCapacity(count)
    for i in 0..<count {
        let x = Int(buf[i * 4 + 0].rounded())
        let y = Int(buf[i * 4 + 1].rounded())
        let w = Int(buf[i * 4 + 2].rounded())
        let h = Int(buf[i * 4 + 3].rounded())
        parts.append("{\"x\":\(x),\"y\":\(y),\"w\":\(w),\"h\":\(h)}")
    }
    let json = "[" + parts.joined(separator: ",") + "]"
    let bytes = Array(json.utf8)
    guard bytes.count <= Int(outCap) else { return -1 }
    bytes.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: bytes.count)
    }
    return Int32(bytes.count)
}

// MARK: - WASI SystemTray Bridge (`StatusBarController` <-> Browser Taskbar Tray)

/// Evaluates the active `SystemTray` (`StatusBarController`) menu builder on `@MainActor`,
/// records clickable item closures under sequential integer IDs, and writes the JSON menu
/// snapshot (`{ tooltip, items }`) into `outPtr`. Returns bytes written, or `-1` on error.
@_expose(wasm, "wasi_tray_get_menu_json")
@_cdecl("wasi_tray_get_menu_json")
func wasi_tray_get_menu_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard wasiRuntimeReady, let outPtr, outCap > 0 else { return -1 }
    let json = MainActor.assumeIsolated {
        SystemTray.snapshotActiveMenuJSON()
    }
    let bytes = Array(json.utf8)
    guard bytes.count <= Int(outCap) else { return -1 }
    bytes.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: bytes.count)
    }
    return Int32(bytes.count)
}

/// Invokes a clickable menu item from the most recent `wasi_tray_get_menu_json` snapshot
/// on `@MainActor` and pumps the Swift cooperative reactor. Returns `1` if invoked, `0` otherwise.
@_expose(wasm, "wasi_tray_invoke_item")
@_cdecl("wasi_tray_invoke_item")
func wasi_tray_invoke_item(_ id: Int32) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    let invoked = MainActor.assumeIsolated {
        SystemTray.invokeAction(id: id)
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
    return invoked ? 1 : 0
}
#endif
