// TimbuktuService.swift
// AfterTalkGUI
//
// Coordinates Farallon / Netopia Timbuktu Pro discovery (AppleTalk NBP `"Timbuktu Host"`
// and manual TCP/IP UDP 407 hosts), Guest & Registered User DES authentication, live
// Observe/Control QDP remote screen windows, and FlashNote delivery for Chooser → Remote Control.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AppleTalkCore
import AFPSession
import TimbuktuProtocol
import Utilities

/// Live state for a single discovered or IP-added Timbuktu Pro host.
@MainActor
final class TimbuktuHostEntry: Identifiable {
    let id: String
    var endpoint: TimbuktuEndpoint
    var hostInfo: TimbuktuHostInfo?
    var statusText: String = "Available"

    init(endpoint: TimbuktuEndpoint) {
        self.id = endpoint.id
        self.endpoint = endpoint
    }

    /// Converts this entry into the shared ``RemoteControlTimbuktuEndpoint`` model used by Chooser.
    func asRemoteControlEndpoint() -> RemoteControlTimbuktuEndpoint {
        switch endpoint.address {
        case .appleTalk(let addr):
            return RemoteControlTimbuktuEndpoint(
                id: id,
                name: endpoint.name,
                zone: endpoint.zone,
                network: addr.network,
                node: addr.node,
                socket: addr.socket,
                interface: endpoint.interface,
                addressString: endpoint.address.displayString,
                isIP: false,
                nbpType: endpoint.nbpType,
                statusText: statusText
            )
        case .ip(let host, let port):
            return RemoteControlTimbuktuEndpoint(
                id: id,
                name: endpoint.name,
                zone: "",
                ipAddress: host,
                port: port,
                interface: "tcp",
                addressString: endpoint.address.displayString,
                isIP: true,
                nbpType: "TCP/IP",
                statusText: statusText
            )
        }
    }
}

/// Live Platinum Remote Screen window state for an active Timbuktu Observe or Control session.
@MainActor
final class TimbuktuRemoteScreenWindow: Identifiable {
    let id = UUID()
    let hostID: String
    var computerName: String
    var addressString: String
    /// True when the underlying Timbuktu session was negotiated with Control privileges (Service 0),
    /// allowing instant UI switching between Observe and Control modes without reconnecting.
    let canControl: Bool
    var isControlMode: Bool

    @State var isOpen: Bool = true
    @State var statusText: String = "Connecting..."
    @State var connectionErrorText: String = ""
    @State var frameCount: Int = 0
    @State var pixelDepth: Int = 8
    @State var showFlashNoteModal: Bool = false
    @State var flashNoteDraft: String = ""
    @State var autoSyncClipboard: Bool = false
    @State var clipboardStatusText: String = ""
    @State var isClipboardBusy: Bool = false
    var lastLocalClipboardGen: Int = 0
    var lastAutoSyncCheck: Date = .distantPast
    var supportsClipboard: Bool = true
    let capture = RemoteScreenCaptureState()

    var screenTextureID: ImTextureID = ImTextureID_Invalid
    var screenWidth: Int = 640
    var screenHeight: Int = 480
    var lastPointerX: Int = -1
    var lastPointerY: Int = -1
    var wasLeftMouseDown: Bool = false

    /// Keeps mouse and keyboard events in order on their way to the Mac.
    let input = RemoteInputQueue()
    fileprivate var session: TimbuktuScreenSession?
    fileprivate var pumpTask: Task<Void, Never>?
    /// Types the clipboard, a key at a time.
    fileprivate(set) var typing: Task<Void, Never>?
    /// The connection failed or ended, so this window gets no more pictures.
    fileprivate(set) var hasEnded = false

    init(entry: TimbuktuHostEntry, controlMode: Bool) {
        self.hostID = entry.id
        self.computerName = entry.endpoint.name
        self.addressString = entry.endpoint.address.displayString
        self.canControl = controlMode
        self.isControlMode = controlMode
        self.statusText = controlMode ? "Connecting (Control)..." : "Connecting (Observe)..."
    }

    deinit {
        if screenTextureID != ImTextureID_Invalid {
            let tex = screenTextureID
            Task { @MainActor in
                DeferredActionQueue.shared.enqueue {
                    CImGui_DestroyTexture(tex)
                }
            }
        }
    }

    var windowID: String { "###timbuktu_screen_\(id.uuidString)" }

    var windowTitle: String { computerName }

    /// Switches between Observe and Control, where the host allows it.
    func setControlMode(_ controlMode: Bool) {
        guard canControl || !controlMode, controlMode != isControlMode else { return }
        isControlMode = controlMode
        if !controlMode { typing?.cancel() }
        // Before the first picture the text says that the window connects, and afterwards why it ended.
        if frameCount > 0, !hasEnded {
            statusText = controlMode ? "Controlling" : "Observing"
        }
    }

    func uploadFrame(_ frame: TimbuktuFrame) {
        guard frame.width > 0, frame.height > 0, frame.rgba.count >= frame.width * frame.height * 4 else { return }
        let newTex: ImTextureID = frame.rgba.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return ImTextureID_Invalid }
            return CImGui_CreateTextureRGBA(base, Int32(frame.width), Int32(frame.height))
        }
        guard newTex != ImTextureID_Invalid else { return }
        if screenTextureID != ImTextureID_Invalid {
            let old = screenTextureID
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(old)
            }
        }
        screenTextureID = newTex
        screenWidth = frame.width
        screenHeight = frame.height
        pixelDepth = frame.pixelDepth
        frameCount += 1
        statusText = isControlMode ? "Controlling" : "Observing"
        connectionErrorText = ""
        capture.updateFramebuffer(rgba: frame.rgba, width: frame.width, height: frame.height)
    }
}

/// Manages Timbuktu Pro host discovery, authentication prompts, live remote screen windows,
/// and FlashNotes for AfterTalk.
@MainActor
final class TimbuktuService {
    var hosts: [TimbuktuHostEntry] = []
    var remoteWindows: [TimbuktuRemoteScreenWindow] = []
    var isDiscovering: Bool = false
    var isDemoMode: Bool = false
    /// Shows an alert with this title and message, for a clipboard exchange without an open window.
    var onFailure: ((String, String) -> Void)?

    // Login and FlashNote dialogs. They keep the host itself, because a scan can miss it meanwhile.
    @State var showAuthModal: Bool = false
    @State var authHost: TimbuktuHostEntry?
    @State var authPendingControlMode: Bool = false
    @State var authPendingFlashNote: Bool = false
    @State var authUseGuest: Bool = true
    @State var authUsernameDraft: String = ""
    @State var authPasswordDraft: String = ""
    @State var authErrorText: String = ""

    @State var showFlashNoteModal: Bool = false
    @State var flashNoteHost: TimbuktuHostEntry?
    @State var flashNoteDraft: String = ""
    @State var flashNoteErrorText: String = ""

    /// The host to type the clipboard on once its Control window is connected.
    /// The text is read when the user asks, not once connected: the clipboard may hold something else by then.
    private var pendingTyping: (hostID: String, text: String)?

    /// Asks whether the named host may have the password in a form others on the network can read.
    /// Without an answer (no UI) the password is not sent.
    var confirmReadablePassword: (_ hostName: String) async -> Bool = { _ in false }

    private var savedCredentialsByHostID: [String: TimbuktuCredentials] = [:]
    private var discoveryTask: Task<Void, Never>?
    private var discoveryGeneration: UInt64 = 0

    /// Whether the macOS helper opens this interface.
    var usesHelper: (String) -> Bool = { _ in false }

    // MARK: - Discovery & Manual IP

    func discover(interfaces: [String], zone: String) {
        guard !isDemoMode else { return }
        discoveryTask?.cancel()
        discoveryGeneration &+= 1
        let gen = discoveryGeneration
        guard !interfaces.isEmpty else {
            isDiscovering = false
            return
        }
        isDiscovering = true
        let targetInterfaces = interfaces.map { (interface: $0, useXPC: usesHelper($0)) }
        let targetZone = zone.isEmpty ? "*" : zone

        discoveryTask = Task { [weak self] in
            let found = await PlatformBridge.discoverTimbuktuAppleTalkHosts(
                interfaces: targetInterfaces,
                zone: targetZone
            )
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.discoveryGeneration == gen else { return }
                self.mergeDiscoveredAppleTalk(found)
                self.isDiscovering = false
            }
        }
    }

    func mergeDiscoveredAppleTalk(_ discovered: [TimbuktuEndpoint]) {
        // Keep manually added IP hosts and hosts with an open window, and update/add discovered ones.
        let openWindowHostIDs = Set(remoteWindows.filter(\.isOpen).map(\.hostID))
        var byID: [String: TimbuktuHostEntry] = [:]
        for existing in hosts {
            if case .ip = existing.endpoint.address {
                byID[existing.id] = existing
            } else if openWindowHostIDs.contains(existing.id) {
                byID[existing.id] = existing
            }
        }
        for ep in discovered {
            if let old = hosts.first(where: { $0.id == ep.id }) {
                old.endpoint = ep
                byID[ep.id] = old
            } else {
                byID[ep.id] = TimbuktuHostEntry(endpoint: ep)
            }
        }
        hosts = byID.values.sorted { $0.endpoint.name.localizedCaseInsensitiveCompare($1.endpoint.name) == .orderedAscending }
    }

    /// The entry of this host in the list, where its window looks it up. A scan during the login can
    /// have taken it off, or found it again as a new entry.
    private func listedHost(_ entry: TimbuktuHostEntry) -> TimbuktuHostEntry {
        if let listed = hosts.first(where: { $0.id == entry.id }) { return listed }
        hosts.append(entry)
        hosts.sort { $0.endpoint.name.localizedCaseInsensitiveCompare($1.endpoint.name) == .orderedAscending }
        return entry
    }

    @discardableResult
    func addManualIPHost(host: String, port: UInt16 = TimbuktuConstants.defaultUDPPort) -> TimbuktuHostEntry {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let ep = TimbuktuEndpoint(
            id: "timbuktu://\(trimmed.lowercased()):\(port)",
            name: trimmed,
            nbpType: "TCP/IP",
            zone: "",
            address: .ip(host: trimmed, udpPort: port),
            interface: "tcp"
        )
        if let existing = hosts.first(where: { $0.id == ep.id }) {
            return existing
        }
        let entry = TimbuktuHostEntry(endpoint: ep)
        hosts.append(entry)
        hosts.sort { $0.endpoint.name.localizedCaseInsensitiveCompare($1.endpoint.name) == .orderedAscending }
        return entry
    }

    // MARK: - Remote Screen Sessions (Observe / Control)

    /// - Parameter typingClipboard: Type the clipboard as soon as the host is connected.
    func promptAndOpenRemoteScreen(for entry: TimbuktuHostEntry, controlMode: Bool, typingClipboard: Bool = false) {
        pendingTyping = typingClipboard ? (entry.id, PlatformBridge.readClipboardText() ?? "") : nil
        if isDemoMode {
            openDemoRemoteScreen(for: entry, controlMode: controlMode)
            return
        }
        if let saved = savedCredentialsByHostID[entry.id] {
            openRemoteScreen(for: entry, controlMode: controlMode, credentials: saved)
            return
        }
        authPendingControlMode = controlMode
        promptLogin(to: entry, forFlashNote: false)
    }

    private func promptLogin(to entry: TimbuktuHostEntry, forFlashNote: Bool, error: String = "") {
        authHost = entry
        authPendingFlashNote = forFlashNote
        authErrorText = error
        showAuthModal = true
    }

    /// Opens the FlashNote dialog, after asking how to log in if the host is not known yet.
    func promptFlashNote(to entry: TimbuktuHostEntry) {
        flashNoteHost = entry
        flashNoteDraft = ""
        flashNoteErrorText = ""
        if isDemoMode || savedCredentialsByHostID[entry.id] != nil {
            showFlashNoteModal = true
        } else {
            promptLogin(to: entry, forFlashNote: true)
        }
    }

    func submitAuthModal() {
        guard let entry = authHost else {
            showAuthModal = false
            return
        }
        let creds: TimbuktuCredentials
        if authUseGuest {
            creds = .guest
        } else {
            creds = .registeredUser(
                username: authUsernameDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                password: authPasswordDraft
            )
        }
        savedCredentialsByHostID[entry.id] = creds
        showAuthModal = false
        if authPendingFlashNote {
            flashNoteHost = entry
            showFlashNoteModal = true
        } else {
            openRemoteScreen(for: entry, controlMode: authPendingControlMode, credentials: creds)
        }
    }

    /// Runs `login`, asking first when an old host takes passwords only in a form others can read.
    /// The answer holds until the app quits. Cancelling the alert throws `CancellationError`.
    private func login<Result: Sendable>(
        to entry: TimbuktuHostEntry,
        credentials: TimbuktuCredentials,
        _ login: @Sendable (TimbuktuCredentials) async throws -> Result
    ) async throws -> Result {
        do {
            return try await login(credentials)
        } catch TimbuktuError.reversiblePasswordRequired {
            guard await confirmReadablePassword(entry.endpoint.name) else { throw CancellationError() }
            try Task.checkCancellation()
            let allowed = credentials.allowingReversiblePassword
            if savedCredentialsByHostID[entry.id] == credentials {
                savedCredentialsByHostID[entry.id] = allowed
            }
            return try await login(allowed)
        }
    }

    func openRemoteScreen(for entry: TimbuktuHostEntry, controlMode: Bool, credentials: TimbuktuCredentials) {
        if let existing = remoteWindows.first(where: { $0.hostID == entry.id && $0.isOpen }) {
            // The host fixes at the login whether it takes clicks and keys (Service 0 or 1), so an
            // Observe window cannot become a Control window.
            if !existing.hasEnded, existing.canControl || !controlMode {
                existing.setControlMode(controlMode)
                SetWindowFocus.now(existing.windowID)
                return
            }
            disconnectRemoteWindow(existing)
        }

        let entry = listedHost(entry)
        let win = TimbuktuRemoteScreenWindow(entry: entry, controlMode: controlMode)
        remoteWindows.append(win)
        entry.statusText = controlMode ? "Controlling" : "Observing"
        let textToType = controlMode && pendingTyping?.hostID == entry.id ? pendingTyping?.text : nil
        pendingTyping = nil

        let endpoint = entry.endpoint
        let useHelper = usesHelper(endpoint.interface)
        win.pumpTask = Task { [weak self, weak win] in
            var cleanup: (@Sendable () async -> Void)?
            var session: TimbuktuScreenSession?
            do {
                let (provider, closeTransport) = try await PlatformBridge.makeTimbuktuTransportProvider(for: endpoint, useXPC: useHelper)
                cleanup = closeTransport
                // The window may have been closed while the transport was opening.
                try Task.checkCancellation()
                guard let self else { throw CancellationError() }
                let live = try await self.login(to: entry, credentials: credentials) { creds in
                    try await TimbuktuClient.openScreenSession(
                        provider: provider,
                        mode: controlMode ? .control : .observe,
                        credentials: creds,
                        timeout: .seconds(8)
                    )
                }
                session = live
                try Task.checkCancellation()
                win?.session = live
                win?.statusText = controlMode ? "Controlling" : "Observing"
                if let textToType, let win {
                    self.type(textToType, to: win)
                }

                for await frame in await live.frames() {
                    guard !Task.isCancelled else { break }
                    win?.uploadFrame(frame)
                }
                if let win, win.isOpen {
                    win.statusText = "Disconnected"
                }
            } catch is CancellationError {
                if let win, win.isOpen {
                    win.statusText = "Not connected"
                }
            } catch {
                win?.statusText = "Error: \(error.localizedDescription)"
                win?.connectionErrorText = error.localizedDescription
                if case TimbuktuError.authenticationFailed = error {
                    self?.savedCredentialsByHostID.removeValue(forKey: entry.id)
                }
            }
            win?.session = nil
            win?.hasEnded = true
            // Another window for the same host may have opened since this one was closed.
            if self?.remoteWindows.contains(where: { $0 !== win && $0.hostID == entry.id && $0.isOpen }) != true {
                entry.statusText = "Available"
            }
            // This task owns the connection, so it closes it however the session ended.
            await session?.close()
            await cleanup?()
        }
    }

    func forwardInput(_ event: TimbuktuInputEvent, to window: TimbuktuRemoteScreenWindow) {
        guard window.isControlMode, let session = window.session else { return }
        window.input.add {
            try? await session.sendInput(event)
        }
    }

    /// Sends a curated Classic Mac special key combination (e.g. `Cmd+Shift+3`,
    /// `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `F1`–`F15`, `Help`, `Clear`, `Del`)
    /// with strict modifier down/up ordering over the active Timbuktu Control session.
    func sendSpecialKeyCombo(_ combo: ClassicMacSpecialKeyCombo, to window: TimbuktuRemoteScreenWindow) {
        guard window.isControlMode else {
            window.capture.statusText = "Switch to Control mode to send keys"
            return
        }
        window.capture.statusText = "Sent \(combo.displayName)"
        if isDemoMode { return }
        guard let session = window.session else { return }
        window.input.add {
            try? await session.sendSpecialKeyCombo(combo)
        }
    }

    func disconnectRemoteWindow(_ window: TimbuktuRemoteScreenWindow) {
        window.capture.cancelRecording()
        window.isOpen = false
        handleClosedRemoteWindows([window])
    }

    func handleClosedRemoteWindows(_ closed: [TimbuktuRemoteScreenWindow]) {
        for win in closed {
            win.capture.cancelRecording()
            win.typing?.cancel()
            win.pumpTask?.cancel()
            win.pumpTask = nil
            // Ends the frame stream; `pumpTask` then closes the transport.
            let session = win.session
            win.session = nil
            Task { await session?.close() }
            if let entry = hosts.first(where: { $0.id == win.hostID }) {
                entry.statusText = "Available"
            }
        }
    }

    // MARK: - FlashNotes

    /// Sends a note. If that fails, the dialog comes back with the text and the reason, in `window` if
    /// the note was written there.
    func sendFlashNote(to entry: TimbuktuHostEntry, message: String, window: TimbuktuRemoteScreenWindow? = nil) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            entry.statusText = "FlashNote Sent"
            return
        }
        let creds = savedCredentialsByHostID[entry.id] ?? .guest
        let endpoint = entry.endpoint
        let useHelper = usesHelper(endpoint.interface)
        Task { [weak self] in
            do {
                let (provider, cleanup) = try await PlatformBridge.makeTimbuktuTransportProvider(for: endpoint, useXPC: useHelper)
                try await withCleanup({ await cleanup() }) {
                    guard let self else { throw CancellationError() }
                    return try await self.login(to: entry, credentials: creds) {
                        try await TimbuktuClient.sendFlashNote(
                            provider: provider,
                            note: TimbuktuFlashNote(message: trimmed),
                            credentials: $0,
                            timeout: .seconds(10)
                        )
                    }
                }
                entry.statusText = "FlashNote Sent"
            } catch is CancellationError {
                // The user chose not to send the password.
            } catch {
                self?.flashNoteFailed(error, to: entry, message: message, window: window)
            }
        }
    }

    private func flashNoteFailed(
        _ error: any Error, to entry: TimbuktuHostEntry, message: String, window: TimbuktuRemoteScreenWindow?
    ) {
        let reason = "The FlashNote was not sent. \(error.localizedDescription)"
        if let window, window.isOpen {
            window.connectionErrorText = reason
            if window.flashNoteDraft.isEmpty {
                window.flashNoteDraft = message
                window.showFlashNoteModal = true
            }
            return
        }
        flashNoteHost = entry
        flashNoteDraft = message
        if case TimbuktuError.authenticationFailed = error {
            savedCredentialsByHostID.removeValue(forKey: entry.id)
            flashNoteErrorText = ""
            promptLogin(to: entry, forFlashNote: true, error: reason)
        } else {
            flashNoteErrorText = reason
            showFlashNoteModal = true
        }
    }

    // MARK: - Clipboard Exchange (Service 4 & Keystroke Fallback)

    /// Pulls the remote Classic Mac's clipboard over Timbuktu Pro Service 4 (`clipboard`) and writes
    /// the converted UTF-8 text and/or PNG image to the host clipboard via ``PlatformBridge``.
    func pullClipboard(
        from entry: TimbuktuHostEntry,
        window: TimbuktuRemoteScreenWindow? = nil,
        credentials: TimbuktuCredentials? = nil
    ) {
        if isDemoMode {
            let demoText = "Greetings from \(entry.endpoint.name) (System 7.5.5)"
            PlatformBridge.copyToClipboard(demoText)
            window?.clipboardStatusText = "Pulled text (\(demoText.count) chars)"
            window?.lastLocalClipboardGen = PlatformBridge.clipboardChangeGeneration()
            entry.statusText = "Clipboard Pulled"
            return
        }
        guard !(window?.isClipboardBusy ?? false) else { return }
        window?.isClipboardBusy = true
        window?.clipboardStatusText = "Pulling clipboard..."
        let creds = credentials ?? savedCredentialsByHostID[entry.id] ?? .guest
        let endpoint = entry.endpoint
        let useHelper = usesHelper(endpoint.interface)
        Task { [weak self] in
            do {
                let (provider, cleanup) = try await PlatformBridge.makeTimbuktuTransportProvider(for: endpoint, useXPC: useHelper)
                let content = try await withCleanup({ await cleanup() }) {
                    guard let self else { throw CancellationError() }
                    return try await self.login(to: entry, credentials: creds) {
                        try await TimbuktuClient.pullClipboard(
                            provider: provider,
                            credentials: $0,
                            timeout: .seconds(15)
                        )
                    }
                }
                let status = content.isEmpty ? "" : await PlatformBridge.writeClipboardContent(content)
                await MainActor.run {
                    window?.isClipboardBusy = false
                    if content.isEmpty {
                        window?.clipboardStatusText = "Remote clipboard is empty"
                    } else {
                        window?.lastLocalClipboardGen = PlatformBridge.clipboardChangeGeneration()
                        window?.clipboardStatusText = status
                        entry.statusText = "Clipboard Pulled"
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    window?.isClipboardBusy = false
                    window?.clipboardStatusText = "Pull failed: \(error.localizedDescription)"
                    if window == nil, !(error is CancellationError) {
                        self?.onFailure?("Could not pull the clipboard.", "\(entry.endpoint.name): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Pushes host clipboard content (or explicit `overrideContent`) to the remote Classic Mac over
    /// Timbuktu Pro Service 4 (`clipboard`, converting UTF-8→MacRoman/CR and PNG→PICT v2).
    func pushClipboard(
        to entry: TimbuktuHostEntry,
        window: TimbuktuRemoteScreenWindow? = nil,
        credentials: TimbuktuCredentials? = nil,
        overrideContent: MacClipboardContent? = nil
    ) {
        // Read before the content, so that Auto-Sync also sends what is copied during the push.
        let clipboardGen = PlatformBridge.clipboardChangeGeneration()
        guard let content = overrideContent ?? PlatformBridge.readClipboardContent(), !content.isEmpty else {
            window?.clipboardStatusText = "Host clipboard is empty"
            return
        }
        if isDemoMode {
            window?.clipboardStatusText = "Pushed \(content.summaryDescription)"
            window?.lastLocalClipboardGen = clipboardGen
            entry.statusText = "Clipboard Pushed"
            return
        }
        guard !(window?.isClipboardBusy ?? false) else { return }
        window?.isClipboardBusy = true
        window?.clipboardStatusText = "Pushing clipboard..."
        let creds = credentials ?? savedCredentialsByHostID[entry.id] ?? .guest
        let endpoint = entry.endpoint
        let useHelper = usesHelper(endpoint.interface)
        Task { [weak self] in
            do {
                let (provider, cleanup) = try await PlatformBridge.makeTimbuktuTransportProvider(for: endpoint, useXPC: useHelper)
                try await withCleanup({ await cleanup() }) {
                    guard let self else { throw CancellationError() }
                    return try await self.login(to: entry, credentials: creds) {
                        try await TimbuktuClient.pushClipboard(
                            content,
                            provider: provider,
                            credentials: $0,
                            timeout: .seconds(15)
                        )
                    }
                }
                await MainActor.run {
                    window?.isClipboardBusy = false
                    window?.lastLocalClipboardGen = clipboardGen
                    window?.clipboardStatusText = "Pushed \(content.summaryDescription)"
                    entry.statusText = "Clipboard Pushed"
                }
            } catch {
                await MainActor.run { [weak self] in
                    window?.isClipboardBusy = false
                    window?.clipboardStatusText = "Push failed: \(error.localizedDescription)"
                    if window == nil, !(error is CancellationError) {
                        self?.onFailure?("Could not push the clipboard.", "\(entry.endpoint.name): \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Fallback for System 6 or older Timbuktu hosts without Service 4: types the host text
    /// clipboard directly into the active Control session as Classic Mac ADB keystrokes.
    func typeClipboard(to window: TimbuktuRemoteScreenWindow) {
        type(PlatformBridge.readClipboardText() ?? "", to: window)
    }

    private func type(_ text: String, to window: TimbuktuRemoteScreenWindow) {
        guard window.isControlMode else {
            window.clipboardStatusText = "Switch to Control mode to type clipboard"
            return
        }
        guard !text.isEmpty else {
            window.clipboardStatusText = "Host clipboard has no text"
            return
        }
        if isDemoMode {
            window.clipboardStatusText = "Typed \(text.count) chars"
            return
        }
        guard let session = window.session else {
            window.clipboardStatusText = "Not connected"
            return
        }
        guard !window.isClipboardBusy else { return }
        window.isClipboardBusy = true
        window.clipboardStatusText = "Typing \(text.count) chars..."
        window.typing = Task {
            do {
                let sent = try await session.typeClipboardText(text, interKeyDelay: .milliseconds(20))
                await MainActor.run {
                    window.isClipboardBusy = false
                    window.clipboardStatusText = "Typed \(sent) keystrokes"
                }
            } catch {
                await MainActor.run {
                    window.isClipboardBusy = false
                    window.clipboardStatusText = error is CancellationError ? "Typing stopped" : "Type failed: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Lightweight per-frame Auto-Sync poller called while a Timbuktu Remote Screen window is open.
    /// Pushes host clipboard changes automatically at most once every 0.75 seconds.
    func pollAutoSyncClipboard(for window: TimbuktuRemoteScreenWindow) {
        guard window.autoSyncClipboard, !window.isClipboardBusy else { return }
        let now = Date()
        guard now.timeIntervalSince(window.lastAutoSyncCheck) >= 0.75 else { return }
        window.lastAutoSyncCheck = now
        let gen = PlatformBridge.clipboardChangeGeneration()
        guard gen != window.lastLocalClipboardGen else { return }
        window.lastLocalClipboardGen = gen
        guard let entry = hosts.first(where: { $0.id == window.hostID }) else { return }
        pushClipboard(to: entry, window: window)
    }

    /// Closes every window. The result waits until the Macs have been told.
    @discardableResult
    func stopAll() -> Task<Void, Never> {
        discoveryTask?.cancel()
        discoveryTask = nil
        let open = remoteWindows
        let connections = open.compactMap(\.pumpTask)
        remoteWindows.removeAll()
        handleClosedRemoteWindows(open)
        isDiscovering = false
        return Task { for connection in connections { await connection.value } }
    }

    // MARK: - Demo Seeding for Screenshot QA

    func seedDemoHosts() {
        isDemoMode = true
        let q700 = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(
            id: "vmenet0|100.68.251|Quadra 700",
            name: "Quadra 700",
            nbpType: TimbuktuConstants.nbpTypeHost,
            zone: "Computer Lab",
            address: .appleTalk(AppleTalkAddress(network: 100, node: 68, socket: 251)),
            interface: "vmenet0"
        ))
        let se30 = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(
            id: "en0|100.72.251|Macintosh SE/30",
            name: "Macintosh SE/30",
            nbpType: TimbuktuConstants.nbpTypeHost,
            zone: "Computer Lab",
            address: .appleTalk(AppleTalkAddress(network: 100, node: 72, socket: 251)),
            interface: "en0"
        ))
        hosts = [se30, q700]
    }

    func openDemoRemoteScreen(
        for entry: TimbuktuHostEntry,
        controlMode: Bool,
        capturePNGPath: String? = nil
    ) {
        let win = TimbuktuRemoteScreenWindow(entry: entry, controlMode: controlMode)
        win.statusText = controlMode ? "Controlling" : "Observing"
        // Always load a genuine Classic Mac OS capture PNG (never synthesize a placeholder framebuffer).
        if let decoded = Self.loadRealCapturePNG(
            explicitPath: capturePNGPath,
            envKey: "AFTERTALK_TIMBUKTU_CAPTURE_PNG",
            fallbackRelativePath: "docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys755.png"
        ) {
            win.uploadFrame(TimbuktuFrame(
                width: decoded.width,
                height: decoded.height,
                pixelDepth: 32,
                rgba: Data(decoded.rgba),
                sequenceNumber: 1
            ))
        }
        remoteWindows.append(win)
        SetWindowFocus.now(win.windowID)
        entry.statusText = controlMode ? "Controlling" : "Observing"
    }

    /// Loads a genuine Classic Mac OS screenshot PNG from disk (explicit path, env override, or
    /// committed `docs/test-matrix/artifacts/` capture) so QA windows never paint synthetic mock pixels.
    static func loadRealCapturePNG(
        explicitPath: String? = nil,
        envKey: String,
        fallbackRelativePath: String,
        sourceFile: String = #filePath
    ) -> (rgba: [UInt8], width: Int, height: Int)? {
        var candidates: [URL] = []
        if let explicitPath, !explicitPath.isEmpty {
            candidates.append(URL(fileURLWithPath: explicitPath))
        }
        if let envPath = ProcessInfo.processInfo.environment[envKey], !envPath.isEmpty {
            candidates.append(URL(fileURLWithPath: envPath))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(fallbackRelativePath))
        var dir = URL(fileURLWithPath: sourceFile).deletingLastPathComponent()
        for _ in 0..<8 {
            candidates.append(dir.appendingPathComponent(fallbackRelativePath))
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = PlatformBridge.decodePNG(data),
               decoded.width > 0, decoded.height > 0 {
                return decoded
            }
        }
        return nil
    }
}
