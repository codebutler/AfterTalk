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
import AppleTalkP2P
import ClassicMacArchives
import Utilities
@_spi(ExperimentalCustomExecutors) import _Concurrency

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

/// Transmits one raw IEEE 802.3 / Ethernet II frame (without FCS, 14–1514 bytes)
/// from AfterTalk's virtual EtherTalk Phase 2 NIC onto the browser's JS L2 learning
/// Ethernet switch (*Inside AppleTalk, 2nd Ed.* Ch. 3, pp. 3-3–3-12).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_eth_tx")
func aftertalk_eth_tx(
    _ framePtr: UnsafeRawPointer?,
    _ frameLen: Int32
)

/// Returns `1` if the host browser exposes the File System Access API (`window.showDirectoryPicker`),
/// or `0` otherwise (e.g. Firefox/Safari where in-memory drag-and-drop sharing is used).
@_extern(wasm, module: "aftertalk_gui", name: "wasi_fs_is_supported")
func wasi_fs_is_supported() -> Int32

/// Dispatches an asynchronous File System Access directory/file operation to
/// `scripts/wasm/demo/fs-access-bridge.mjs`; JS completes the request asynchronously via
/// `wasi_fs_complete`.
@_extern(wasm, module: "aftertalk_gui", name: "wasi_fs_request")
func wasi_fs_request(
    _ reqId: UInt32,
    _ opPtr: UnsafeRawPointer?,
    _ opLen: Int32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32,
    _ payloadPtr: UnsafeRawPointer?,
    _ payloadLen: Int32
)

/// Delivers a completed AppleTalk PAP print job's metadata JSON and raw spool bytes
/// (PostScript or pre-rendered PDF) to the browser host for Ghostscript WASM PDF
/// conversion, Blob caching, and automatic `.pdf` download.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_print_job_received")
func aftertalk_print_job_received(
    _ metaPtr: UnsafeRawPointer?,
    _ metaLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

/// Requests that the browser host open (`download == 0`) or re-download (`download != 0`)
/// the converted PDF cached for `jobID`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_print_job_open")
func aftertalk_print_job_open(
    _ jobIDPtr: UnsafeRawPointer?,
    _ jobIDLen: Int32,
    _ download: Int32
)

/// Requests that the browser host mount an AFP volume into YoreFS (`/Volumes/<VolumeName>`).
/// JS completes asynchronously via `aftertalk_yorefs_mount_complete` and pushes the updated
/// mount table via `aftertalk_yorefs_sync_mounts`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_mount")
func aftertalk_yorefs_mount(
    _ reqId: UInt32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32
)

/// Requests that the browser host unmount a YoreFS mount point (e.g. `/Volumes/AfterTalk Shared`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_unmount")
func aftertalk_yorefs_unmount(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32
)

/// Requests that the browser host reveal a mounted YoreFS volume by focusing AfterTalk
/// and opening/focusing its Platinum Finder window for the volume at `path`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_reveal")
func aftertalk_yorefs_reveal(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32
)
// MARK: - Browser Asset & Runtime Registry

/// Holds browser-loaded font TTF bytes, pre-decoded 32x32/16x16 Classic Mac RGBA icons,
/// and live host appearance/focus flags registered by JS before `wasi_gui_init`.
enum WASIAssetRegistry {
    nonisolated(unsafe) static var assets: [String: Data] = [:]
    nonisolated(unsafe) static var iconsRGBA: [String: (rgba: [UInt8], width: Int, height: Int)] = [:]
    nonisolated(unsafe) static var systemPrefersDark: Bool = false
    nonisolated(unsafe) static var isBrowserFocused: Bool = true
    nonisolated(unsafe) static var pendingDroppedFiles: [(name: String, data: Data)] = []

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
        let dir = URL(fileURLWithPath: "/tmp/picked/\(UUID().uuidString)", isDirectory: true)
        pending[reqID] = PendingRequest(directoryURL: dir, urls: [], completion: completion)
        wasi_gui_pick_files(reqID, allowsMultipleSelection ? 1 : 0)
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
        // Render authentic Classic Mac OS 9 Platinum top menu bar in standalone browser mode;
        // in desktop virtual LAN overlay mode the browser desktop taskbar & system tray own
        // the shell chrome so every AfterTalk window floats directly on the desktop.
        if !WASIVirtualEnvironment.isVirtualLANMode {
            renderPlatinumMenuBar()
        }

        // Drain any files dragged & dropped onto the browser canvas
        if !WASIAssetRegistry.pendingDroppedFiles.isEmpty {
            let drops = WASIAssetRegistry.pendingDroppedFiles
            WASIAssetRegistry.pendingDroppedFiles.removeAll()
            for drop in drops {
                WASIVirtualEnvironment.shared.handleDroppedFile(
                    name: drop.name,
                    data: drop.data,
                    appState: appState
                )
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
                let currentMode = appState.appearanceMode
                if ImGui.MenuItem("Match Browser", nil, currentMode == AppearanceMode.system.rawValue, true) {
                    appState.selectAppearanceMode(.system)
                }
                if ImGui.MenuItem("Light Platinum", nil, currentMode == AppearanceMode.light.rawValue, true) {
                    appState.selectAppearanceMode(.light)
                }
                if ImGui.MenuItem("Dark Platinum", nil, currentMode == AppearanceMode.dark.rawValue, true) {
                    appState.selectAppearanceMode(.dark)
                }
                ImGui.EndMenu()
            }
            if ImGui.BeginMenu("Color Scheme", true) {
                for (index, scheme) in platinumSchemes.enumerated() {
                    let selected = !appState.useSystemAccentScheme && appState.currentSchemeIndex == index
                    if ImGui.MenuItem(scheme.name, nil, selected, true) {
                        appState.selectScheme(index)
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
            if ImGui.MenuItem("Chooser...", "Cmd+K", false, true) {
                appState.openChooserWindow()
            }
            if ImGui.MenuItem("Server Address...", nil, false, true) {
                appState.openServerAddressModal()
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
            if ImGui.MenuItem("Get Info", "Cmd+I", false, hasBrowser) {
                if let session = focusedSession {
                    if session.selectedItems.isEmpty {
                        appState.openConnectionInfo(for: session)
                    } else {
                        for item in session.selectedItems {
                            appState.openGetInfo(item: item, session: session)
                        }
                    }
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
                    let first = session.selectedItems[0]
                    appState.fileClipboard = FileClipboard(
                        client: session.client,
                        volumeID: session.volumeID,
                        sourceDirectoryID: session.directoryID(for: first),
                        items: session.selectedItems
                    )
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
            if ImGui.MenuItem("AfterTalk Chooser", nil, appState.showMainWindow, true) {
                appState.openChooserWindow()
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

nonisolated(unsafe) private var g_runtimeReady = false
nonisolated(unsafe) private var g_appState: AppState?
nonisolated(unsafe) private var g_application: Application?
nonisolated(unsafe) private var g_statusBar: StatusBarController?

private func utf8String(_ ptr: UnsafeRawPointer?, _ len: Int32) -> String {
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
    let path = utf8String(pathPtr, pathLen)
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
    let name = utf8String(namePtr, nameLen)
    guard !name.isEmpty, width > 0, height > 0, let rgbaPtr, rgbaLen == width * height * 4 else { return }
    let bytes = Array(UnsafeRawBufferPointer(start: rgbaPtr, count: Int(rgbaLen)))
    WASIAssetRegistry.iconsRGBA[name] = (rgba: bytes, width: Int(width), height: Int(height))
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
    if !g_runtimeReady {
        _createExecutors(factory: WASIReactorExecutorFactory.self)
        LoggingSystem.bootstrap { label in WASIBrowserLogHandler(logLevel: .warning, label: label) }
        g_runtimeReady = true
    }

    WASIAssetRegistry.systemPrefersDark = (isDark != 0)

    MainActor.assumeIsolated {
        // Hydrate UserDefaults from IndexedDB-backed WASI VFS BEFORE AppState() reads
        // preferences, P2P identity, FileSharing config, and SavedServerStore.
        WASIUserDefaultsPersistence.restoreIfPresent()

        let appState = AppState()
        appState.hasCompletedSetupWizard = true
        appState.showSetupWizard = false
        appState.showMainWindow = true
        appState.isMainWindowCompact = false
        if !WASIVirtualEnvironment.isVirtualLANMode {
            if let savedMode = WASIAssetRegistry.readStorage("aftertalk.appearance"),
               let rawInt = Int32(savedMode),
               let mode = AppearanceMode(rawValue: rawInt) {
                appState.appearanceMode = mode.rawValue
            } else {
                appState.appearanceMode = AppearanceMode.system.rawValue
            }
        }
        g_appState = appState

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
                appState.applyCurrentScheme()
                appState.applyCurrentAppearance()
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
                appState.showPrinters = false
                appState.showRouterActivity = false
                appState.showRetroProxyLog = false
                appState.showNetBootActivity = false
                appState.showARAPActivity = false
                appState.showMCPActivity = false
                appState.showServerAddressModal = false
                for session in appState.browserSessions {
                    session.isOpen = false
                }
                for disk in appState.diskImageSessions {
                    disk.isOpen = false
                }
            }
        )

        // Boot the live in-process Classic Mac AppleTalk + AFP 2.2 virtual network and open Macintosh HD!
        WASIVirtualEnvironment.shared.boot(appState: appState)

        // Attach the live pure-Swift WebMCP bridge to AppState so navigator.modelContext calls
        // dispatch straight against our live EtherTalk Phase 2 node and log to MCP Activity.
        WASIMCPBridge.shared.attach(appState: appState)

        // Start the cross-platform `StatusBarController` backed by WASI `SystemTray`
        // so the browser taskbar tray icon renders the exact live AfterTalk menu.
        let statusBar = StatusBarController(appState: appState)
        statusBar.start()
        g_statusBar = statusBar
    }

    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return 0
}

/// Drains pending Swift async tasks and timers cooperatively.
@_expose(wasm, "wasi_gui_poll")
@_cdecl("wasi_gui_poll")
func wasi_gui_poll() -> Int32 {
    guard g_runtimeReady else { return -1 }
    return WASIReactorExecutor.shared.poll(budget: 4_000)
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
    guard g_runtimeReady else { return 0 }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    WASIUserDefaultsPersistence.tick(dt: dt)
    return MainActor.assumeIsolated {
        guard let ptr = g_application?.stepFrame(dt: dt, width: width, height: height, dpiScale: dpiScale) else {
            return 0
        }
        return UInt32(truncatingIfNeeded: UInt(bitPattern: ptr))
    }
}

/// Synchronously flushes `UserDefaults.standard` to the WASI VFS so the browser host
/// can commit dirty VFS files to IndexedDB on `visibilitychange`, `pagehide`, or handoff.
@_expose(wasm, "aftertalk_flush_persistence")
@_cdecl("aftertalk_flush_persistence")
func aftertalk_flush_persistence() {
    guard g_runtimeReady else { return }
    _ = WASIReactorExecutor.shared.poll(budget: 2_000)
    WASIUserDefaultsPersistence.flushIfNeeded(force: true)
}

/// Gracefully shuts down active browser network services (sending P2P `bye` without
/// clearing the user's persisted enabled flag) and flushes persistence before tab handoff.
@_expose(wasm, "aftertalk_demo_shutdown")
@_cdecl("aftertalk_demo_shutdown")
func aftertalk_demo_shutdown() {
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.shutdownForHandoff(appState: g_appState)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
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
        g_appState?.applyCurrentAppearance()
    }
}

/// Explicit Light / Dark / System mode setter callable from browser toolbar or E2E tests.
/// 0 = system, 1 = light, 2 = dark
@_expose(wasm, "wasi_gui_set_appearance_mode")
@_cdecl("wasi_gui_set_appearance_mode")
func wasi_gui_set_appearance_mode(_ mode: Int32) {
    MainActor.assumeIsolated {
        guard let appState = g_appState else { return }
        switch mode {
        case 1:
            appState.selectAppearanceMode(.light)
            WASIAssetRegistry.writeStorage("aftertalk.appearance", value: "\(AppearanceMode.light.rawValue)")
        case 2:
            appState.selectAppearanceMode(.dark)
            WASIAssetRegistry.writeStorage("aftertalk.appearance", value: "\(AppearanceMode.dark.rawValue)")
        default:
            appState.selectAppearanceMode(.system)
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

/// Accepts a file dropped onto the browser canvas (`.dsk`, `.img`, `.sit`, `.hqx`, `.bin`, or any file).
@_expose(wasm, "wasi_gui_drop_file")
@_cdecl("wasi_gui_drop_file")
func wasi_gui_drop_file(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    let name = utf8String(namePtr, nameLen)
    guard !name.isEmpty, let dataPtr, dataLen >= 0 else { return }
    let data = dataLen > 0 ? Data(bytes: dataPtr, count: Int(dataLen)) : Data()
    WASIAssetRegistry.pendingDroppedFiles.append((name: name, data: data))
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
    guard g_runtimeReady else { return }
    let name = utf8String(namePtr, nameLen)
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
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        WASIBrowserFilePicker.shared.complete(reqID: reqId)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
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
    guard g_runtimeReady else { return }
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
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
}

// MARK: - Virtual EtherTalk Phase 2 L2 Bridge Exports

/// Selects whether AfterTalk boots in standalone demo mode (`0`, auto-opening `Macintosh HD`
/// alongside Chooser) or shared browser virtual LAN mode (`1`, hosting the `"AfterTalk"` AFP
/// server over EtherTalk Phase 2 and keeping the Chooser front-and-center for live Classic Macs).
/// Call before `wasi_gui_init`.
@_expose(wasm, "wasi_gui_set_lan_mode")
@_cdecl("wasi_gui_set_lan_mode")
func wasi_gui_set_lan_mode(_ enabled: Int32) {
    WASIVirtualEnvironment.isVirtualLANMode = (enabled != 0)
}

/// Selects whether browser P2P peering (`P2PService` / `BrowserP2PBridge`) automatically starts
/// on boot in virtual LAN demo mode (`1`, default) or stays off until manually started (`0`, e.g.
/// when `?nop2p=1` is passed in the URL). Call before `wasi_gui_init`.
@_expose(wasm, "wasi_gui_set_p2p_autostart")
@_cdecl("wasi_gui_set_p2p_autostart")
func wasi_gui_set_p2p_autostart(_ enabled: Int32) {
    WASIVirtualEnvironment.autoStartP2P = (enabled != 0)
}

/// Copies AfterTalk's 6-byte synthetic locally administered Ethernet MAC (`02:af:7a:00:00:01`)
/// into `outPtr` and returns `6`.
@_expose(wasm, "aftertalk_eth_mac")
@_cdecl("aftertalk_eth_mac")
func aftertalk_eth_mac(_ outPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let outPtr else { return 0 }
    let mac = WASIVirtualEnvironment.virtualMAC
    mac.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: mac.count)
    }
    return Int32(mac.count)
}

/// Delivers one raw IEEE 802.3 / Ethernet II frame (without FCS, 14–1514 bytes) from the
/// browser's JS L2 learning switch into AfterTalk's `QueuedFrameDevice` (`RawFrameDevice`)
/// and pumps pending Swift concurrency tasks so AARP, NBP, AEP, and ASP/AFP replies leave promptly.
@_expose(wasm, "aftertalk_eth_rx")
@_cdecl("aftertalk_eth_rx")
func aftertalk_eth_rx(_ framePtr: UnsafeRawPointer?, _ frameLen: Int32) {
    guard g_runtimeReady, let framePtr, frameLen >= 14, frameLen <= 1518 else { return }
    let frame = Data(bytes: framePtr, count: Int(frameLen))
    WASIVirtualEnvironment.receiveEthernetFrame(frame)
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Requests an immediate NBP `=:=@*` discovery pass across the virtual EtherTalk Phase 2 LAN.
@_expose(wasm, "aftertalk_trigger_nbp_refresh")
@_cdecl("aftertalk_trigger_nbp_refresh")
func aftertalk_trigger_nbp_refresh() {
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.triggerNBPRefresh()
        if let appState = g_appState,
           appState.selectedChooserService == .remoteControl,
           !appState.isDiscoveringRemoteControl {
            appState.refreshRemoteControlHosts()
        }
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Writes a UTF-8 JSON diagnostic snapshot of AfterTalk's live virtual EtherTalk Phase 2 node,
/// frame counters, hosted AFP server, and NBP-discovered devices into `outPtr`.
/// Returns the byte count written, or `-1` if uninitialized or `outCap` is insufficient.
@_expose(wasm, "aftertalk_demo_status_json")
@_cdecl("aftertalk_demo_status_json")
func aftertalk_demo_status_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard g_runtimeReady, let outPtr, outCap > 0 else { return -1 }
    let json: String = MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.statusJSON(appState: g_appState)
    }
    let bytes = Array(json.utf8)
    guard bytes.count <= Int(outCap) else { return -1 }
    bytes.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: bytes.count)
    }
    return Int32(bytes.count)
}

/// Fast pointer hit-test against visible AfterTalk floating windows, popups, and active drags.
/// Returns `1` if `(x, y)` (logical viewport coordinates) hits an AfterTalk window/widget,
/// or `0` if it falls on transparent desktop space so the host can pass pointer events through.
@_expose(wasm, "aftertalk_hit_test")
@_cdecl("aftertalk_hit_test")
func aftertalk_hit_test(_ x: Float, _ y: Float) -> Int32 {
    guard g_runtimeReady else { return 0 }
    return CImGui_WASI_HitTest(x, y) ? 1 : 0
}

/// Re-opens and focuses AfterTalk's Chooser window (called when double-clicking the AfterTalk
/// desktop icon in transparent desktop overlay mode).
@_expose(wasm, "aftertalk_open_chooser")
@_cdecl("aftertalk_open_chooser")
func aftertalk_open_chooser() {
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        g_appState?.openChooserWindow()
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Opens and focuses AfterTalk's Printing Activity window (used by browser print notifications
/// and automated demo verification).
@_expose(wasm, "aftertalk_open_printers")
@_cdecl("aftertalk_open_printers")
func aftertalk_open_printers() {
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        g_appState?.openPrintersWindow()
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Updates the status of an in-flight browser print job after Ghostscript WASM conversion.
///
/// - `status`: `0` = converting, `1` = PDF ready, `< 0` = conversion error.
/// - `pdfByteCount`: size of the resulting `%PDF-` document when `status == 1` (`<= 0` leaves existing byte count).
@_expose(wasm, "aftertalk_print_job_status")
@_cdecl("aftertalk_print_job_status")
func aftertalk_print_job_status(
    _ jobIDPtr: UnsafeRawPointer?,
    _ jobIDLen: Int32,
    _ status: Int32,
    _ pdfByteCount: Int32,
    _ detailPtr: UnsafeRawPointer?,
    _ detailLen: Int32,
    _ filenamePtr: UnsafeRawPointer?,
    _ filenameLen: Int32
) {
    guard g_runtimeReady else { return }
    let idStr = utf8String(jobIDPtr, jobIDLen)
    guard let uuid = UUID(uuidString: idStr) else { return }
    let detail = utf8String(detailPtr, detailLen)
    let filename = utf8String(filenamePtr, filenameLen)

    MainActor.assumeIsolated {
        guard let printing = g_appState?.printSharingService else { return }
        if status == 1 {
            let safeName = filename.isEmpty ? "\(uuid.uuidString).pdf" : filename
            let virtualPath = "\(PlatformBridge.printJobVirtualPrefix)\(uuid.uuidString)/\(safeName)"
            printing.updateReceivedJob(
                id: uuid,
                format: "PDF",
                detail: detail.isEmpty ? "Converted to PDF (\(safeName))" : detail,
                outputPath: .some(virtualPath),
                byteCount: pdfByteCount > 0 ? Int(pdfByteCount) : nil
            )
        } else if status == 0 {
            printing.updateReceivedJob(
                id: uuid,
                format: "Converting...",
                detail: detail.isEmpty ? "Converting PostScript to PDF..." : detail
            )
        } else {
            printing.updateReceivedJob(
                id: uuid,
                format: "Error",
                detail: detail.isEmpty ? "PostScript to PDF conversion failed." : detail,
                outputPath: .some(nil)
            )
        }
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Writes visible top-level AfterTalk window bounding boxes as a JSON array of
/// `[x, y, width, height]` objects into `outPtr` for diagnostics and E2E verification.
@_expose(wasm, "aftertalk_window_rects_json")
@_cdecl("aftertalk_window_rects_json")
func aftertalk_window_rects_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard g_runtimeReady, let outPtr, outCap > 0 else { return -1 }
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
    guard g_runtimeReady, let outPtr, outCap > 0 else { return -1 }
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
    guard g_runtimeReady else { return 0 }
    let invoked = MainActor.assumeIsolated {
        SystemTray.invokeAction(id: id)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
    return invoked ? 1 : 0
}

// MARK: - WASI File System Access Async Completion Export

/// Delivers the asynchronous result of a `wasi_fs_request` call from
/// `scripts/wasm/demo/fs-access-bridge.mjs`, resumes the awaiting Swift continuation,
/// and pumps `WASIReactorExecutor` so AFP replies leave without waiting for the next rAF.
@_expose(wasm, "wasi_fs_complete")
@_cdecl("wasi_fs_complete")
func wasi_fs_complete(
    _ reqId: UInt32,
    _ statusCode: Int32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32,
    _ payloadPtr: UnsafeRawPointer?,
    _ payloadLen: Int32
) {
    guard g_runtimeReady else { return }
    let jsonData: Data = (jsonPtr != nil && jsonLen > 0)
        ? Data(bytes: jsonPtr!, count: Int(jsonLen))
        : Data()
    let payloadData: Data = (payloadPtr != nil && payloadLen > 0)
        ? Data(bytes: payloadPtr!, count: Int(payloadLen))
        : Data()
    WASIFSAccessBridge.shared.completeRequest(
        reqID: reqId,
        statusCode: statusCode,
        json: jsonData,
        payload: payloadData
    )
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
}

/// Starts or stops a named virtual TCP/IP or P2P service (`"retro-proxy"`, `"macip"`, `"p2p"`, `"time"`)
/// and optionally opens its Settings or Activity window (`openWindow != 0`). Used by the browser
/// demo E2E harness and developer API.
@_expose(wasm, "aftertalk_demo_service_action")
@_cdecl("aftertalk_demo_service_action")
func aftertalk_demo_service_action(
    _ servicePtr: UnsafeRawPointer?,
    _ serviceLen: Int32,
    _ startFlag: Int32,
    _ openWindow: Int32
) -> Int32 {
    guard g_runtimeReady else { return 0 }
    let name = utf8String(servicePtr, serviceLen)
    let ok: Bool = MainActor.assumeIsolated {
        guard let appState = g_appState else { return false }
        switch name {
        case "retro-proxy":
            if startFlag != 0 {
                appState.retroProxyService.startHTTPProxy()
            } else {
                appState.retroProxyService.stopHTTPProxy()
            }
            if openWindow == 1 {
                appState.openRetroProxySettingsWindow()
            } else if openWindow == 2 {
                appState.openRetroProxyLogWindow()
            }
            return true
        case "macip":
            if startFlag != 0 {
                appState.macIPGatewayService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.macIPGatewayService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 4)
            } else if openWindow == 2 {
                appState.openMacIPLeasesWindow()
            }
            return true
        case "p2p":
            if startFlag != 0 {
                if !appState.p2pService.snapshot.isRunning && !appState.p2pService.isStarting {
                    appState.p2pService.start()
                }
            } else {
                appState.p2pService.stop()
            }
            if openWindow == 1 {
                appState.openP2PSettingsWindow(tab: 0)
            } else if openWindow == 2 {
                appState.openP2PActivityWindow()
            } else if openWindow == 3 {
                appState.openP2PSettingsWindow(tab: 2)
            }
            return true
        case "time":
            if startFlag != 0 {
                appState.timeServerService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.timeServerService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 5)
            }
            return true
        case "time-sntp":
            appState.timeServerService.enableSNTP = true
            if startFlag != 0 {
                appState.timeServerService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.timeServerService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 5)
            }
            return true
        case "printing-lpr":
            appState.printSharingService.enableLPR = true
            if startFlag != 0 {
                appState.printSharingService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.printSharingService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 3)
            } else if openWindow == 2 {
                appState.openPrintersWindow()
            }
            return true
        case "arap-tcp":
            appState.arapService.enableSerial = false
            appState.arapService.enableTCP = true
            if startFlag != 0 {
                appState.arapService.start(attachedRouter: appState.routerService.activeRouter)
            } else {
                appState.arapService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 8)
            } else if openWindow == 2 {
                appState.openARAPActivityWindow()
            }
            return true
        default:
            return false
        }
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return ok ? 1 : 0
}

@_expose(wasm, "aftertalk_p2p_request_directory_peer")
@_cdecl("aftertalk_p2p_request_directory_peer")
func aftertalk_p2p_request_directory_peer(
    _ peerIDPtr: UnsafeRawPointer?,
    _ peerIDLen: Int32,
    _ notePtr: UnsafeRawPointer?,
    _ noteLen: Int32
) -> Int32 {
    guard g_runtimeReady else { return 0 }
    let peerID = utf8String(peerIDPtr, peerIDLen).lowercased()
    let note = utf8String(notePtr, noteLen)
    let ok: Bool = MainActor.assumeIsolated {
        guard let appState = g_appState,
              let card = appState.p2pService.snapshot.directoryPeers.first(where: { $0.peerID.lowercased() == peerID }) else {
            return false
        }
        appState.p2pService.requestDirectoryPeer(card, customNote: note)
        return true
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return ok ? 1 : 0
}

// MARK: - WebMCP (`navigator.modelContext`) C-ABI Exports

/// Writes the UTF-8 JSON array of registered AfterTalk MCP tools (name, description,
/// JSON Schema `inputSchema`, annotations) into `outPtr`.
///
/// Sizing convention:
/// - Pass `outPtr == nil` or `outCap == 0` to query the exact required byte length.
/// - Pass a buffer with `outCap >= requiredLen` to copy the JSON and receive the byte count.
/// - Returns `-1` if uninitialized or if a non-zero `outCap` is smaller than required.
@_expose(wasm, "aftertalk_mcp_tools_json")
@_cdecl("aftertalk_mcp_tools_json")
func aftertalk_mcp_tools_json(_ outPtr: UnsafeMutableRawPointer?, _ outCap: Int32) -> Int32 {
    guard g_runtimeReady else { return -1 }
    let data = MainActor.assumeIsolated {
        WASIMCPBridge.shared.toolsJSONData()
    }
    if outPtr == nil || outCap <= 0 {
        return Int32(data.count)
    }
    guard data.count <= Int(outCap), let outPtr else { return -1 }
    data.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: data.count)
    }
    return Int32(data.count)
}

/// Starts an asynchronous AfterTalk MCP tool call against the live WASI virtual AppleTalk
/// services and returns a positive `callId` handle for polling via `aftertalk_mcp_call_poll`.
/// Returns `-1` if the runtime is uninitialized or `nameLen <= 0`.
@_expose(wasm, "aftertalk_mcp_call_start")
@_cdecl("aftertalk_mcp_call_start")
func aftertalk_mcp_call_start(
    _ namePtr: UnsafeRawPointer?,
    _ nameLen: Int32,
    _ argsPtr: UnsafeRawPointer?,
    _ argsLen: Int32,
    _ clientPtr: UnsafeRawPointer?,
    _ clientLen: Int32
) -> Int32 {
    guard g_runtimeReady, nameLen > 0 else { return -1 }
    let name = utf8String(namePtr, nameLen)
    let argsJSON = utf8String(argsPtr, argsLen)
    let clientName = utf8String(clientPtr, clientLen)
    guard !name.isEmpty else { return -1 }
    let callID = MainActor.assumeIsolated {
        WASIMCPBridge.shared.startCall(toolName: name, argsJSON: argsJSON, clientName: clientName)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return callID
}

/// Polls an in-flight WebMCP tool call started with `aftertalk_mcp_call_start`.
///
/// Return value semantics:
/// - `0`: call is still running asynchronously
/// - `> 0`: call finished; when `outPtr == nil` or `outCap == 0`, returns the exact required
///   UTF-8 JSON byte length (without consuming the result); when `outCap >= byteLen`, copies
///   the JSON result into `outPtr`, releases the completed buffer, and returns `byteLen`
/// - `-1`: unknown `callId` or uninitialized runtime
/// - `-2`: non-zero `outCap` was smaller than the completed result length (result retained)
@_expose(wasm, "aftertalk_mcp_call_poll")
@_cdecl("aftertalk_mcp_call_poll")
func aftertalk_mcp_call_poll(
    _ callID: Int32,
    _ outPtr: UnsafeMutableRawPointer?,
    _ outCap: Int32
) -> Int32 {
    guard g_runtimeReady else { return -1 }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    let wantsCopy = (outPtr != nil && outCap > 0)
    let cap = Int(outCap)
    let outcome: (code: Int32, data: Data?) = MainActor.assumeIsolated {
        guard let state = WASIMCPBridge.shared.peekCall(id: callID) else {
            return (-1, nil)
        }
        guard let data = state else {
            return (0, nil)
        }
        if !wantsCopy {
            return (Int32(data.count), nil)
        }
        guard data.count <= cap else {
            return (-2, nil)
        }
        guard let consumed = WASIMCPBridge.shared.consumeCall(id: callID) else {
            return (-1, nil)
        }
        return (Int32(consumed.count), consumed)
    }
    if let payload = outcome.data, let outPtr {
        payload.withUnsafeBytes { src in
            guard let base = src.baseAddress else { return }
            outPtr.copyMemory(from: base, byteCount: payload.count)
        }
    }
    return outcome.code
}

/// Notifies WASI whether the host browser exposed `navigator.modelContext` (WebMCP) and
/// how many tools were registered, updating AfterTalk's **MCP Activity** window status live.
@_expose(wasm, "aftertalk_mcp_set_browser_status")
@_cdecl("aftertalk_mcp_set_browser_status")
func aftertalk_mcp_set_browser_status(
    _ available: Int32,
    _ registeredCount: Int32,
    _ apiVariantPtr: UnsafeRawPointer?,
    _ apiVariantLen: Int32
) {
    guard g_runtimeReady else { return }
    let variant = utf8String(apiVariantPtr, apiVariantLen)
    MainActor.assumeIsolated {
        g_appState?.mcpService.updateBrowserWebMCPStatus(
            supported: available != 0,
            registeredCount: Int(registeredCount),
            apiVariant: variant
        )
    }
}

/// Opens and focuses AfterTalk's **MCP Activity** window on `@MainActor`.
@_expose(wasm, "aftertalk_open_mcp_activity")
@_cdecl("aftertalk_open_mcp_activity")
func aftertalk_open_mcp_activity() {
    guard g_runtimeReady else { return }
    MainActor.assumeIsolated {
        g_appState?.openMCPActivityWindow()
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

// MARK: - YoreFS Mount Table C-ABI Exports

/// Syncs the live YoreFS mount table JSON array from JS into `AppState.fskitService.mountedVolumes`
/// so AfterTalk's **Mounted Volumes** window and system tray reflect mounts created from either
/// the Ghostty Terminal (`aft afp mount`) or AfterTalk's Volume Select dialog.
@_expose(wasm, "aftertalk_yorefs_sync_mounts")
@_cdecl("aftertalk_yorefs_sync_mounts")
func aftertalk_yorefs_sync_mounts(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) {
    guard g_runtimeReady else { return }
    let data: Data
    if let jsonPtr, jsonLen > 0 {
        data = Data(bytes: jsonPtr, count: Int(jsonLen))
    } else {
        data = Data("[]".utf8)
    }
    MainActor.assumeIsolated {
        g_appState?.fskitService.applySyncedMounts(jsonData: data)
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

/// Completes a GUI-initiated YoreFS mount request (`aftertalk_yorefs_mount`), updating
/// `FSKitMountService.isMounting`, `statusMessage`, and `errorMessage`.
@_expose(wasm, "aftertalk_yorefs_mount_complete")
@_cdecl("aftertalk_yorefs_mount_complete")
func aftertalk_yorefs_mount_complete(
    _ reqId: UInt32,
    _ ok: Int32,
    _ msgPtr: UnsafeRawPointer?,
    _ msgLen: Int32
) {
    guard g_runtimeReady else { return }
    let message = utf8String(msgPtr, msgLen)
    MainActor.assumeIsolated {
        g_appState?.fskitService.handleMountComplete(
            reqID: reqId,
            succeeded: ok != 0,
            message: message
        )
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}
/// Opens or focuses AfterTalk's Classic Mac OS 9 Platinum Finder / File Browser window
/// for a mounted AFP share (invoked when double-clicking a mounted volume desktop icon
/// on `/demo/` or choosing Open from its Platinum context menu).
///
/// If an open `BrowserSession` already matches `(host, volume)`, it is immediately brought
/// to the front; otherwise an asynchronous AFP session is established over the live virtual
/// EtherTalk Phase 2 or TCP/IP DSI transport and opened directly at the volume's root.
///
/// Returns `1` if the request was dispatched, or `0` if the runtime is uninitialized or both
/// `host` and `volume` are empty.
@_expose(wasm, "wasi_gui_open_mounted_volume")
@_cdecl("wasi_gui_open_mounted_volume")
func wasi_gui_open_mounted_volume(
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ volumePtr: UnsafeRawPointer?,
    _ volumeLen: Int32,
    _ userPtr: UnsafeRawPointer?,
    _ userLen: Int32,
    _ passPtr: UnsafeRawPointer?,
    _ passLen: Int32
) -> Int32 {
    guard g_runtimeReady else { return 0 }
    let host = utf8String(hostPtr, hostLen)
    let volume = utf8String(volumePtr, volumeLen)
    let user = utf8String(userPtr, userLen)
    let pass = utf8String(passPtr, passLen)
    guard !host.isEmpty || !volume.isEmpty else { return 0 }
    let dispatched: Bool = MainActor.assumeIsolated {
        guard let appState = g_appState else { return false }
        WASIVirtualEnvironment.shared.openMountedVolume(
            host: host,
            volume: volume,
            username: user,
            password: pass,
            appState: appState
        )
        return true
    }
    _ = WASIReactorExecutor.shared.poll(budget: 4_000)
    return dispatched ? 1 : 0
}
#endif
