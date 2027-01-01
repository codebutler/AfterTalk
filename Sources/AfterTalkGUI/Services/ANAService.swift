// ANAService.swift
// AfterTalkGUI
//
// MainActor service driving the Classic Mac OS 9 Platinum Network Assistant window
// and live Remote Screen Observe/Control windows over authentic `NetCommander`
// AppleTalk DDP (`socket 0x27`, `type 0xAF`, NBP `"MLS 2.0"`) and IPv4 UDP (`port 3283`),
// with cross-platform GPU texture uploads (Metal on macOS, OpenGL3 on Linux).

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import AFPProtocol
import AppleNetworkAssistant
import Shared
import Utilities

/// A discovered or managed Classic Mac / Mac OS X workstation displayed in the
/// Network Assistant Lab List and Observe Thumbnail Grid.
@MainActor
final class ANALabMachine: Identifiable {
    let id: String
    let endpoint: ANAClientEndpoint
    var inventory: ANAInventoryReport?
    var statusText: String
    var isScreenLocked: Bool
    var curtainMessage: String
    var lastError: String = ""
    var desktopTheme: Int = 0
    var isManuallyAdded: Bool = false
    var syntheticState: ANASyntheticDesktop.State?

    /// Cached RGBA framebuffer + thumbnail GPU texture for the Observe Grid.
    var framebuffer: ANAFramebuffer?
    var thumbnailTextureID: ImTextureID = ImTextureID_Invalid
    var thumbnailWidth: Int = 0
    var thumbnailHeight: Int = 0

    /// Cached credentials for the current GUI session (cleared on disconnect/reset).
    var sessionUsername: String = ""
    var sessionPassword: String = ""
    var activeSession: ANASession?
    var observeTask: Task<Void, Never>?
    /// Waits for a copy, a shared screen or audio to end, to log out after the last window was closed.
    var releaseTask: Task<Void, Never>?

    init(
        endpoint: ANAClientEndpoint,
        inventory: ANAInventoryReport? = nil,
        statusText: String = "Available",
        isScreenLocked: Bool = false,
        curtainMessage: String = "",
        desktopTheme: Int = 0,
        isManuallyAdded: Bool = false
    ) {
        self.id = endpoint.id
        self.endpoint = endpoint
        self.inventory = inventory
        self.statusText = statusText
        self.isScreenLocked = isScreenLocked
        self.curtainMessage = curtainMessage
        self.desktopTheme = desktopTheme
        self.isManuallyAdded = isManuallyAdded
    }

    deinit {
        if thumbnailTextureID != ImTextureID_Invalid {
            let tex = thumbnailTextureID
            Task { @MainActor in
                DeferredActionQueue.shared.enqueue {
                    CImGui_DestroyTexture(tex)
                }
            }
        }
    }

    /// Hardware model, if the workstation reported one. Classic Network Assistant never does.
    var reportedModel: String? {
        guard let model = inventory?.machineModel, !model.isEmpty else { return nil }
        return model
    }

    var osAndModelSummary: String {
        guard let inv = inventory else {
            return endpoint.transportKind == .udpIPv4 ? "NetCommander (UDP 3283)" : "Classic Mac (MLS 2.0)"
        }
        if !inv.osVersion.isEmpty && !inv.machineModel.isEmpty {
            return "\(inv.osVersion), \(inv.machineModel)"
        }
        return inv.osVersion.isEmpty ? inv.machineModel : inv.osVersion
    }

    func updateThumbnail(from fb: ANAFramebuffer) {
        framebuffer = fb
        let thumb = fb.makeThumbnail(maxWidth: 208, maxHeight: 156)
        let newTex = thumb.rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(thumb.width), Int32(thumb.height))
        }
        guard newTex != ImTextureID_Invalid else { return }
        if thumbnailTextureID != ImTextureID_Invalid {
            let old = thumbnailTextureID
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(old)
            }
        }
        thumbnailTextureID = newTex
        thumbnailWidth = thumb.width
        thumbnailHeight = thumb.height
    }
}

/// State for an open Platinum Remote Screen window (Observe & Control mode).
@MainActor
final class ANARemoteScreenWindow: Identifiable {
    let id = UUID()
    let machineID: String
    /// Where the Mac is reached.
    let endpoint: ANAClientEndpoint
    var computerName: String
    var zone: String
    var addressString: String

    @State var isOpen: Bool = true
    @State var isControlMode: Bool = false
    @State var isScreenLocked: Bool = false
    @State var curtainMessage: String = "Screen locked by Administrator."
    @State var statusText: String = "Observing"
    @State var frameCount: Int = 0

    /// Full-resolution RGBA framebuffer texture uploaded to Metal / OpenGL3.
    var framebuffer: ANAFramebuffer?
    var screenTextureID: ImTextureID = ImTextureID_Invalid
    var screenWidth: Int = 640
    var screenHeight: Int = 480
    var lastPointerX: Int = -1
    var lastPointerY: Int = -1
    var wasLeftMouseDown: Bool = false
    /// Keeps mouse and keyboard events in order on their way to the Mac.
    let input = RemoteInputQueue()
    /// Observing has ended, because the window was closed or the connection was lost.
    var isDisconnected: Bool = false
    /// Text to type as soon as the first picture is there.
    var textToTypeWhenReady: String?

    /// The pictures from the Mac. The Mac fixes at their start whether it takes clicks and keys.
    enum PictureStream: Equatable {
        /// The demo's picture, which does not come from a Mac.
        case demo
        case starting(control: Bool)
        case running(control: Bool)
        case ended
    }
    var pictures: PictureStream = .demo

    /// Per-window modal state (Send Message, Lock Curtain, Inventory, Copy Items, Quit Apps).
    @State var showSendMessageModal: Bool = false
    @State var messageBodyDraft: String = ""
    @State var showLockCurtainModal: Bool = false
    @State var curtainMessageDraft: String = "Eyes on the front of the room."
    @State var showInventoryModal: Bool = false
    @State var showCopyItemsModal: Bool = false
    @State var showQuitAppsModal: Bool = false

    /// Per-window clipboard sync state (Type Clipboard fallback + optional companion PPC Auto-Sync).
    @State var autoSyncClipboard: Bool = false
    @State var clipboardStatusText: String = ""
    @State var isClipboardBusy: Bool = false
    var lastLocalClipboardGen: Int = 0
    var lastAutoSyncCheck: Date = .distantPast

    /// Per-window 1× PNG screenshot & live animated GIF89a screen recording state.
    let capture = RemoteScreenCaptureState()

    init(machine: ANALabMachine, controlMode: Bool) {
        self.machineID = machine.id
        self.endpoint = machine.endpoint
        self.computerName = machine.endpoint.name
        self.zone = machine.endpoint.zone
        self.addressString = machine.endpoint.addressString
        self.isControlMode = controlMode
        self.isScreenLocked = machine.isScreenLocked
        if !machine.curtainMessage.isEmpty {
            self.curtainMessage = machine.curtainMessage
            self.curtainMessageDraft = machine.curtainMessage
        }
        self.statusText = controlMode ? "Controlling" : "Observing"
    }

    /// Shows in the status text what the window does now.
    func updateStatusText() {
        if pictures == .ended {
            statusText = "Disconnected"
        } else if isScreenLocked {
            statusText = "Screen Locked"
        } else {
            statusText = isControlMode ? "Controlling" : "Observing"
        }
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

    var windowID: String { "###ana_screen_\(id.uuidString)" }

    var windowTitle: String { computerName }

    func uploadFramebuffer(_ fb: ANAFramebuffer) {
        framebuffer = fb
        screenWidth = fb.width
        screenHeight = fb.height
        isScreenLocked = fb.isScreenLocked

        let newTex = fb.rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(fb.width), Int32(fb.height))
        }
        guard newTex != ImTextureID_Invalid else { return }
        if screenTextureID != ImTextureID_Invalid {
            let old = screenTextureID
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(old)
            }
        }
        screenTextureID = newTex
        capture.updateFramebuffer(rgba: Data(fb.rgba), width: fb.width, height: fb.height)
    }
}

/// State for an open Platinum Text Chat window (`0x0035` / `0x0036`).
@MainActor
final class ANAChatWindow: Identifiable {
    let id = UUID()
    let machineID: String
    var computerName: String
    var zone: String
    var addressString: String
    var adminName: String

    @State var isOpen: Bool = true
    @State var isActive: Bool = true
    @State var statusText: String = "Connected (ANA Text Chat)"
    @State var messages: [ANAChatMessage] = []
    @State var peerLiveText: String = ""
    @State var inputDraft: String = ""
    var scrollToBottom: Bool = false

    var chatSession: ANAChatSession?
    var eventTask: Task<Void, Never>?
    var nextDemoSequence: UInt64 = 1

    init(machine: ANALabMachine, adminName: String = "AfterTalk") {
        self.machineID = machine.id
        self.computerName = machine.endpoint.name
        self.zone = machine.endpoint.zone
        self.addressString = machine.endpoint.addressString
        self.adminName = adminName
    }

    var windowID: String { "###ana_chat_\(id.uuidString)" }
    var windowTitle: String { "Text Chat — \(computerName)" }
}

/// Central controller for authentic `NetCommander` (ANA 3.6–4.0 & ARD 1.0–1.2) discovery,
/// admin commands, and live Observe/Control screen sessions in `AfterTalkGUI`.
@MainActor
final class ANAService {
    @State var machines: [ANALabMachine] = []
    @State var selectedMachineID: String?
    @State var isDiscovering: Bool = false
    @State var statusFeedback: String = ""
    @State var errorMessage: String = ""
    @State var isDemoMode: Bool = false

    /// Active open Remote Screen windows.
    var remoteWindows: [ANARemoteScreenWindow] = []
    /// Active open real-time Text Chat windows (`0x0035` / `0x0036`).
    var chatWindows: [ANAChatWindow] = []

    /// Controller for the Audio Announce / Two-Way Voice Talk window (`0x32` / `0x33`).
    let audioController = ANAAudioController()

    /// Share Screen dialog & live broadcast state (`ANAService+ShareScreen.swift`).
    let shareScreen = ANAShareScreenGUIState()

    // MARK: - Main Window Modal States

    @State var showPasswordModal: Bool = false
    @State var usernameDraft: String = ""
    @State var passwordDraft: String = ""
    @State var passwordPromptError: String = ""
    /// Kept as the object, because a scan can miss the computer while its login dialog is open.
    var pendingAuthMachine: ANALabMachine?
    var pendingAuthAction: PendingAuthAction?
    /// Counts the login dialogs, so that a failed login can tell whether the dialog is still its own.
    private var loginPromptCount = 0

    @State var showConnectIPModal: Bool = false
    @State var connectIPProtocol: Int32 = 0 // 0 = ANA/ARD (UDP 3283), 1 = Program Linking (eppc:// TCP 3031)
    @State var connectIPHostDraft: String = ""
    @State var connectIPPortDraft: String = "3283"

    /// The computer that the open dialog of the main window is about. Neither a new selection nor a
    /// scan that misses it can turn a Restart or a message toward another computer.
    @State var dialogMachine: ANALabMachine?

    @State var showSendMessageModal: Bool = false
    @State var messageBodyDraft: String = ""

    @State var showLockModal: Bool = false
    @State var lockMessageDraft: String = "Please look at the front of the room."

    @State var showInventoryModal: Bool = false
    var inventoryModalReport: ANAInventoryReport?
    var inventoryModalMachineName: String = ""

    @State var showLaunchAppModal: Bool = false
    @State var launchAppDraft: String = "SimpleText"

    @State var showConfirmModal: Bool = false
    var actionToConfirm: ConfirmedAction = .power(.restart)

    // Copy Items & Quit Applications modal state (see ANAService+CopyQuit.swift)
    @State var showCopyItemsModal: Bool = false
    @State var copyItemsSourcePathDraft: String = ""
    /// Temporary copy behind `copyItemsSourcePathDraft`, removed once it is copied or given up.
    private(set) var stagedCopyItem: URL?
    @State var copyItemsDestIndex: Int32 = 0
    @State var copyItemsCustomPathDraft: String = "Macintosh HD:"
    @State var copyItemsConflictMode: Int32 = 0
    @State var copyItemsUnwrapArchives: Bool = true
    /// The Mac to type the clipboard on once the user has logged in, and the text. It is read when the
    /// user asks, because the clipboard may hold something else by then.
    private var pendingTyping: (machineID: String, text: String)?
    /// The Mac of each copy that is running or waiting for its turn.
    @State var copyingMachineIDs: [String] = []
    @State var copyItemsProgressFraction: Float = 0
    @State var copyItemsProgressLabel: String = ""
    @State var copyItemsErrorText: String = ""

    @State var showQuitAppsModal: Bool = false

    enum PendingAuthAction {
        case observe(controlMode: Bool)
        case shareScreen
        case textChat
        case fetchInventory
        case sendMessage(body: String)
        case setScreenLock(locked: Bool, message: String)
        case openApp(String)
        case copyItems(
            localPath: String,
            destination: ANACopyDestination,
            conflictPolicy: ANACopyConflictPolicy,
            copyAndOpen: Bool,
            unwrapArchives: Bool
        )
        case quitApplications
        case emptyTrash
        case logoutUser
        case powerAction(ANAPowerAction)
        case openAudioDialog
    }

    private var discoveryTask: Task<Void, Never>?
    private var activeIOs: [String: any AppleTalkDatagramIO] = [:]

    var selectedMachine: ANALabMachine? {
        guard let id = selectedMachineID else { return nil }
        return machines.first(where: { $0.id == id })
    }

    // MARK: - Discovery (Multi-Interface AppleTalk NBP "MLS 2.0" + UDP 3283 Subnet Probe)

    /// Discover Classic Macs advertising `"MLS 2.0"` across all configured Settings interfaces
    /// (EtherTalk, LToUDP, TashTalk, AURP) plus unauthenticated IPv4 UDP 3283 workstations.
    func discover(
        interfaces: [String],
        zone: String,
        useHelperForInterface: @escaping @MainActor (String) -> Bool
    ) {
        discoveryTask?.cancel()
        isDemoMode = false
        isDiscovering = true
        errorMessage = ""
        statusFeedback = "Searching AppleTalk ('MLS 2.0') and UDP 3283..."

        var normalizedTargets: [(io: any AppleTalkDatagramIO, openSpec: String, displayIface: String)] = []
        var prepError: String? = nil
        var seen = Set<String>()
        for rawIface in interfaces {
            let trimmed = rawIface.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "(none)", seen.insert(trimmed).inserted else { continue }
            do {
                let built = try Self.makeDatagramIO(
                    interface: trimmed,
                    useHelper: useHelperForInterface(trimmed),
                    localSocket: ANAConstants.ddpSocket
                )
                normalizedTargets.append(built)
            } catch {
                if prepError == nil {
                    prepError = PlatinumForm.friendlyError(error)
                }
            }
        }

        let targetZone: String? = (zone.isEmpty || zone == "*") ? nil : zone
        let fetchZones = (targetZone == nil)

        discoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let scanResult: (endpoints: [ANAClientEndpoint], firstError: String?, succeededCount: Int) =
                await withTaskGroup(of: (endpoints: [ANAClientEndpoint], error: String?, isAppleTalk: Bool).self) { group in
                    // 1. Scan every Settings-selected AppleTalk interface concurrently on DDP socket 0x27.
                    for target in normalizedTargets {
                        group.addTask {
                            do {
                                let atFound = try await withAppleTalkClient(
                                    target.io,
                                    interface: target.displayIface,
                                    openSpec: target.openSpec,
                                    replySocket: ANAConstants.ddpSocket,
                                    setup: AppleTalkClientSetup(zones: fetchZones ? .all : .own)
                                ) {
                                    try await ANAClient.discoverClients(
                                        io: $0.io,
                                        localAddress: $0.address,
                                        replySocket: $0.socket,
                                        router: $0.router,
                                        zones: $0.discovery.zones,
                                        targetZone: targetZone,
                                        interface: $0.interface,
                                        timeout: .seconds(2)
                                    )
                                }
                                return (atFound, nil, true)
                            } catch is CancellationError {
                                return ([], nil, true)
                            } catch {
                                return ([], error.localizedDescription, true)
                            }
                        }
                    }

                    // 2. Concurrently run unauthenticated IPv4 UDP port 3283 subnet probe (`0x15` -> `0x06`).
                    group.addTask {
                        if let udpFound = await PlatformBridge.discoverANAUDPClients(timeout: .milliseconds(750)) {
                            return (udpFound, nil, false)
                        }
                        return ([], nil, false)
                    }

                    var collected: [ANAClientEndpoint] = []
                    var firstErr: String? = nil
                    var okCount = 0
                    for await result in group {
                        collected.append(contentsOf: result.endpoints)
                        if result.isAppleTalk {
                            if let err = result.error {
                                if firstErr == nil { firstErr = err }
                            } else {
                                okCount += 1
                            }
                        }
                    }
                    return (collected, firstErr, okCount)
                }

            guard !Task.isCancelled else { return }

            // Deduplicate discovered endpoints by stable ID (which includes transport & interface).
            var seenIDs = Set<String>()
            var deduped: [ANAClientEndpoint] = []
            for ep in scanResult.endpoints where seenIDs.insert(ep.id).inserted {
                deduped.append(ep)
            }

            let existingByID = Dictionary(uniqueKeysWithValues: self.machines.map { ($0.id, $0) })
            var merged: [ANALabMachine] = deduped.enumerated().map { idx, ep in
                if let existing = existingByID[ep.id] {
                    return existing
                }
                return ANALabMachine(
                    endpoint: ep,
                    statusText: "Available",
                    desktopTheme: idx % 4
                )
            }

            // Preserve manually-added UDP hosts and machines with open remote sessions across refreshes.
            let openWindowMachineIDs = Set(self.remoteWindows.filter(\.isOpen).map(\.machineID))
            for existing in self.machines where !seenIDs.contains(existing.id) {
                if existing.isManuallyAdded || existing.activeSession != nil || openWindowMachineIDs.contains(existing.id) {
                    merged.append(existing)
                }
            }

            merged.sort { lhs, rhs in
                let cmp = lhs.endpoint.name.localizedCaseInsensitiveCompare(rhs.endpoint.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }

            self.machines = merged
            if self.selectedMachineID == nil || !self.machines.contains(where: { $0.id == self.selectedMachineID }) {
                self.selectedMachineID = self.machines.first?.id
            }
            self.isDiscovering = false

            if self.machines.isEmpty {
                if scanResult.succeededCount == 0, let rawErr = scanResult.firstError ?? prepError {
                    self.errorMessage = PlatinumForm.friendlyError(rawErr)
                } else {
                    self.errorMessage = ""
                }
                if let z = targetZone {
                    self.statusFeedback = "No Network Assistant computers found in \(z)."
                } else {
                    self.statusFeedback = "No Network Assistant computers found on the network."
                }
            } else {
                self.errorMessage = ""
                self.statusFeedback = "Found \(PlatinumForm.plural(self.machines.count, "computer"))."
            }
        }
    }

    /// Add or probe a direct IPv4 UDP 3283 workstation by IP/hostname (`0x14` -> `0x01`).
    func addUDPWorkstation(host: String, portString: String) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        if let reason = PlatformBridge.validateTCPUDPAddress(trimmedHost) {
            errorMessage = reason
            statusFeedback = "Cannot connect to \(trimmedHost)."
            return
        }
        let port = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ANAConstants.udpPort

        statusFeedback = "Probing \(trimmedHost):\(port) via UDP 3283..."
        errorMessage = ""

        Task { @MainActor [weak self] in
            guard let self else { return }
            var displayName = trimmedHost
            var initialInv: ANAInventoryReport?
            var statusLabel = "Available"
            var locked = false

            if let beacon = await PlatformBridge.pollANAUDPStatus(host: trimmedHost, port: port, timeout: .seconds(2)) {
                if !beacon.computerName.isEmpty { displayName = beacon.computerName }
                statusLabel = beacon.activity.description
                locked = beacon.isScreenLocked
                let ep = ANAClientEndpoint(name: displayName, host: trimmedHost, port: port)
                initialInv = ANAInventoryReport(status: beacon, endpoint: ep)
            }

            let ep = ANAClientEndpoint(name: displayName, host: trimmedHost, port: port)
            if let existing = self.machines.first(where: { $0.id == ep.id }) {
                existing.isManuallyAdded = true
                if let initialInv { existing.inventory = initialInv }
                existing.statusText = statusLabel
                existing.isScreenLocked = locked
                self.selectedMachineID = existing.id
            } else {
                let machine = ANALabMachine(
                    endpoint: ep,
                    inventory: initialInv,
                    statusText: statusLabel,
                    isScreenLocked: locked,
                    desktopTheme: self.machines.count % 4,
                    isManuallyAdded: true
                )
                self.machines.append(machine)
                self.selectedMachineID = machine.id
            }
            self.statusFeedback = "Added \(displayName) (\(trimmedHost):\(port))."
        }
    }

    func stopAll() {
        audioController.stop()
        discoveryTask?.cancel()
        discoveryTask = nil
        isDiscovering = false
        for win in chatWindows {
            win.eventTask?.cancel()
            win.eventTask = nil
            if let chat = win.chatSession {
                win.chatSession = nil
                Task { await chat.close() }
            }
            win.isActive = false
            win.isOpen = false
        }
        chatWindows.removeAll()
        for machine in machines {
            machine.observeTask?.cancel()
            machine.observeTask = nil
            machine.releaseTask?.cancel()
            machine.releaseTask = nil
            if let session = machine.activeSession {
                machine.activeSession = nil
                Task { await session.disconnect() }
            }
        }
        let ios = activeIOs.values
        activeIOs.removeAll()
        stopShareScreen()
        for io in ios {
            Task { await io.close() }
        }
    }

    // MARK: - Open Observe / Control Remote Screen Window

    /// Opens a Control window, after a login if needed, and types the clipboard once the first picture is there.
    func openRemoteScreenTypingClipboard(for machine: ANALabMachine, useHelper: Bool) {
        let text = PlatformBridge.readClipboardText() ?? ""
        openRemoteScreen(for: machine, controlMode: true, useHelper: useHelper)
        guard let window = remoteWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) else {
            pendingTyping = (machine.id, text)
            return
        }
        if isDemoMode || window.pictures == .running(control: true) {
            type(text, to: window)
        } else {
            window.clipboardStatusText = "Waiting for Control mode..."
            window.textToTypeWhenReady = text
        }
    }

    func openRemoteScreen(for machine: ANALabMachine, controlMode: Bool, useHelper: Bool) {
        let open = remoteWindows.first { $0.machineID == machine.id && $0.isOpen }
        // A window left over from a lost connection gets no more pictures, so a new one replaces it.
        if let open, !isDemoMode, machine.activeSession == nil {
            disconnectRemoteWindow(open)
        } else if let existing = open {
            setControlMode(controlMode, of: existing)
            SetWindowFocus.now(existing.windowID)
            return
        }

        if isDemoMode {
            let win = ANARemoteScreenWindow(machine: machine, controlMode: controlMode)
            if let fb = renderSyntheticFramebuffer(for: machine, width: 640, height: 480) {
                win.uploadFramebuffer(fb)
                win.frameCount = 1
            }
            remoteWindows.append(win)
            SetWindowFocus.now(win.windowID)
            return
        }

        if machine.activeSession != nil {
            startLiveRemoteScreen(for: machine, controlMode: controlMode)
        } else {
            promptPassword(for: machine, action: .observe(controlMode: controlMode))
        }
    }

    /// Switches a window between Observe and Control.
    ///
    /// The Mac learns the mode only when it starts to send pictures (byte `+16` of `0x23 sub=1`,
    /// `ANAScreenShareControl.controlMode`) and ignores clicks and keys if that was Observe. So
    /// Control starts the pictures again, unless they were started for it. Observe just stops
    /// sending clicks and keys.
    func setControlMode(_ controlMode: Bool, of window: ANARemoteScreenWindow) {
        window.isControlMode = controlMode
        switch window.pictures {
        case .demo, .starting(control: true), .running(control: true):
            break
        case .starting(control: false), .running(control: false):
            if controlMode { startPictures(in: window) }
        case .ended:
            startPictures(in: window)
        }
        window.updateStatusText()
    }

    func handleClosedRemoteWindows(_ closed: [ANARemoteScreenWindow]) {
        // Windows closed by a command were disconnected then, and may have a successor by now.
        for win in closed where !win.isDisconnected {
            disconnectRemoteWindow(win)
        }
    }

    // MARK: - Lost and Unused Sessions

    /// Shows why a request failed. If the Mac no longer answers at all, its session is dropped, so that
    /// the next action asks to log in again instead of failing for ever.
    func requestFailed(_ error: any Error, session: ANASession, machine: ANALabMachine) {
        errorMessage = PlatinumForm.friendlyError(error)
        Task { @MainActor [weak self] in
            if case ANAClientError.timeout = error {
                // One lost answer proves nothing. A status poll (0x14) is answered without a login too, so it can't
                // tell that the Mac has restarted and forgotten the session.
                guard !(await session.checkLogin()) else { return }
            } else if await session.connected {
                return
            }
            self?.dropSession(session, of: machine)
        }
    }

    /// Forgets a session that is over, with everything that depends on it.
    func dropSession(_ session: ANASession, of machine: ANALabMachine, status: String = "Available") {
        guard machine.activeSession === session else { return }
        if shareScreen.activeTargetMachineID == machine.id {
            stopShareScreen()
        }
        for win in remoteWindows where win.machineID == machine.id {
            win.pictures = .ended
            win.updateStatusText()
        }
        releaseSession(of: machine)
        machine.statusText = status
    }

    private func releaseSession(of machine: ANALabMachine) {
        machine.observeTask?.cancel()
        machine.observeTask = nil
        machine.releaseTask?.cancel()
        machine.releaseTask = nil
        let io = activeIOs.removeValue(forKey: machine.id)
        let session = machine.activeSession
        machine.activeSession = nil
        Task {
            await session?.disconnect()
            await io?.close()
        }
        if !isDemoMode {
            machine.statusText = "Available"
        }
    }

    /// Whether something without a window of its own is using the session: a copy, a shared screen or audio.
    func hasBackgroundWork(for machineID: String) -> Bool {
        copyingMachineIDs.contains(machineID)
            || (shareScreen.isSharing && shareScreen.activeTargetMachineID == machineID)
            || (audioController.isStreaming && audioController.targetMachineID == machineID)
    }

    // MARK: - Admin Actions

    func requestInventory(
        for machine: ANALabMachine,
        useHelper: Bool,
        targetWindow: ANARemoteScreenWindow? = nil
    ) {
        if isDemoMode, let inv = machine.inventory {
            inventoryModalMachineName = machine.endpoint.name
            inventoryModalReport = inv
            if let targetWindow {
                targetWindow.showInventoryModal = true
            } else {
                showInventoryModal = true
            }
            return
        }
        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let report = try await session.fetchInventory()
                    machine.inventory = report
                    machine.isScreenLocked = report.isScreenLocked
                    machine.curtainMessage = report.curtainMessage
                    self.inventoryModalMachineName = machine.endpoint.name
                    self.inventoryModalReport = report
                    if let targetWindow {
                        targetWindow.showInventoryModal = true
                    } else {
                        self.showInventoryModal = true
                    }
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .fetchInventory)
        }
    }

    func sendMessage(to machine: ANALabMachine, body: String, useHelper: Bool) {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoMode {
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            state.activeAlert = ANAMessageRequest(senderComputerName: computerName(), body: trimmed)
            machine.syntheticState = state
            machine.statusText = "Message Sent"
            refreshSyntheticVisuals(for: machine)
            statusFeedback = "Sent message to \(machine.endpoint.name)."
            return
        }

        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.sendMessage(trimmed, from: computerName())
                    self.statusFeedback = "Sent message to \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .sendMessage(body: trimmed))
        }
    }

    func setScreenLocked(for machine: ANALabMachine, locked: Bool, message: String, useHelper: Bool) {
        if isDemoMode {
            machine.isScreenLocked = locked
            machine.curtainMessage = locked ? message : ""
            machine.statusText = locked ? "Screen Locked" : "Observing"
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            state.isScreenLocked = locked
            if !message.isEmpty { state.curtainMessage = message }
            machine.syntheticState = state
            if let inv = machine.inventory {
                machine.inventory = ANAInventoryReport(
                    computerName: inv.computerName,
                    machineModel: inv.machineModel,
                    cpuDescription: inv.cpuDescription,
                    ramMegabytes: inv.ramMegabytes,
                    osVersion: inv.osVersion,
                    networkAssistantVersion: inv.networkAssistantVersion,
                    appleTalkAddress: inv.appleTalkAddress,
                    ipAddress: inv.ipAddress,
                    macAddress: inv.macAddress,
                    screenWidth: inv.screenWidth,
                    screenHeight: inv.screenHeight,
                    colorDepthBits: inv.colorDepthBits,
                    frontmostApplication: inv.frontmostApplication,
                    mountedVolumes: inv.mountedVolumes,
                    isScreenLocked: locked,
                    curtainMessage: locked ? message : "",
                    currentUser: inv.currentUser
                )
            }
            refreshSyntheticVisuals(for: machine)
            statusFeedback = locked
                ? "Locked screen on \(machine.endpoint.name)."
                : "Unlocked screen on \(machine.endpoint.name)."
            return
        }

        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.setScreenLocked(locked, message: message)
                    machine.isScreenLocked = locked
                    machine.curtainMessage = locked ? message : ""
                    machine.statusText = locked ? "Screen Locked" : "Connected"
                    for win in self.remoteWindows where win.machineID == machine.id {
                        win.isScreenLocked = locked
                        win.curtainMessage = message
                        win.updateStatusText()
                    }
                    self.statusFeedback = locked
                        ? "Locked screen on \(machine.endpoint.name)."
                        : "Unlocked screen on \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .setScreenLock(locked: locked, message: message))
        }
    }

    func openApplication(_ appName: String, on machine: ANALabMachine, useHelper: Bool) {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isDemoMode {
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            state.frontmostApplication = trimmed
            machine.syntheticState = state
            refreshSyntheticVisuals(for: machine)
            statusFeedback = "Opened \(trimmed) on \(machine.endpoint.name)."
            return
        }

        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.openApplication(trimmed)
                    self.statusFeedback = "Opened \(trimmed) on \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .openApp(trimmed))
        }
    }

    func emptyTrash(on machine: ANALabMachine, useHelper: Bool) {
        if isDemoMode {
            statusFeedback = "Emptied Trash on \(machine.endpoint.name)."
            return
        }
        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.emptyTrash()
                    self.statusFeedback = "Emptied Trash on \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .emptyTrash)
        }
    }

    func logoutUser(on machine: ANALabMachine, useHelper: Bool) {
        if isDemoMode {
            statusFeedback = "Logged out user on \(machine.endpoint.name)."
            return
        }
        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.logoutUser()
                    self.statusFeedback = "Logged out user on \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .logoutUser)
        }
    }

    func performPowerAction(_ action: ANAPowerAction, on machine: ANALabMachine, useHelper: Bool) {
        if isDemoMode {
            machine.statusText = "\(action.description) sent"
            statusFeedback = "Sent \(action.description) command to \(machine.endpoint.name)."
            return
        }

        if let session = machine.activeSession {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await session.performPowerAction(action)
                    switch action {
                    case .restart, .forceRestart, .shutDown, .forceShutDown:
                        self.dropSession(session, of: machine, status: "\(action.description) sent")
                    default:
                        machine.statusText = "\(action.description) sent"
                    }
                    self.statusFeedback = "Sent \(action.description) command to \(machine.endpoint.name)."
                } catch {
                    self.requestFailed(error, session: session, machine: machine)
                }
            }
        } else {
            promptPassword(for: machine, action: .powerAction(action))
        }
    }

    // MARK: - Remote Input Forwarding (`0x20` Control Mode)

    func forwardMouseEvent(_ event: ANAMouseEvent, to window: ANARemoteScreenWindow) {
        guard window.isControlMode, !window.isScreenLocked else { return }
        guard let machine = machines.first(where: { $0.id == window.machineID }) else { return }

        if isDemoMode {
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            state.cursorX = Int(event.x)
            state.cursorY = Int(event.y)
            if event.action == .buttonDown && state.activeAlert != nil {
                state.activeAlert = nil
            }
            machine.syntheticState = state
            refreshSyntheticVisuals(for: machine)
            return
        }

        if let session = machine.activeSession {
            window.input.add { try? await session.sendMouseEvent(event) }
        }
    }

    func forwardKeyEvent(_ event: ANAKeyEvent, to window: ANARemoteScreenWindow) {
        guard window.isControlMode, !window.isScreenLocked else { return }
        guard let machine = machines.first(where: { $0.id == window.machineID }) else { return }

        if isDemoMode {
            var state = machine.syntheticState ?? ANASyntheticDesktop.State(
                computerName: machine.endpoint.name,
                desktopTheme: machine.desktopTheme
            )
            if event.virtualKeyCode == ANAKeyEvent.ADBKeyCode.returnKey {
                state.documentLines.append("")
            } else if event.virtualKeyCode == ANAKeyEvent.ADBKeyCode.delete {
                if var last = state.documentLines.popLast() {
                    if !last.isEmpty { last.removeLast(); state.documentLines.append(last) }
                }
            } else if event.macRomanChar >= 0x20, let ch = String(bytes: [event.macRomanChar], encoding: .ascii) {
                if state.documentLines.isEmpty { state.documentLines.append(ch) }
                else { state.documentLines[state.documentLines.count - 1].append(ch) }
            }
            machine.syntheticState = state
            refreshSyntheticVisuals(for: machine)
            return
        }

        if let session = machine.activeSession {
            let pt = ANAQuickDrawPoint(
                x: Int16(clamping: max(0, window.lastPointerX)),
                y: Int16(clamping: max(0, window.lastPointerY))
            )
            window.input.add { try? await session.sendKeyEvent(event, at: pt) }
        }
    }

    /// Sends a curated Classic Mac special key combination (e.g. `Cmd+Shift+3`,
    /// `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `F1`–`F15`, `Help`, `Clear`, `Del`)
    /// with strict modifier down/up ordering over the active ANA/ARD Control session.
    func sendSpecialKeyCombo(_ combo: ClassicMacSpecialKeyCombo, to window: ANARemoteScreenWindow) {
        guard window.isControlMode && !window.isScreenLocked else {
            window.capture.statusText = window.isScreenLocked
                ? "Unlock screen to send keys"
                : "Switch to Control mode to send keys"
            return
        }
        window.capture.statusText = "Sent \(combo.displayName)"
        if isDemoMode { return }
        guard let machine = machines.first(where: { $0.id == window.machineID }),
              let session = machine.activeSession else { return }
        let pt = ANAQuickDrawPoint(
            x: Int16(clamping: max(0, window.lastPointerX)),
            y: Int16(clamping: max(0, window.lastPointerY))
        )
        window.input.add {
            try? await session.sendSpecialKeyCombo(combo, location: pt)
        }
    }

    /// Types the host text clipboard into the active ANA Remote Control session as US-ANSI ADB
    /// keystrokes (opcode `0x20`), providing a universal clipboard push fallback for Classic Macs
    /// without Program Linking or Timbuktu Service 4.
    func typeClipboard(to window: ANARemoteScreenWindow) {
        type(PlatformBridge.readClipboardText() ?? "", to: window)
    }

    private func type(_ text: String, to window: ANARemoteScreenWindow) {
        guard window.isControlMode && !window.isScreenLocked else {
            window.clipboardStatusText = window.isScreenLocked
                ? "Unlock screen to type clipboard"
                : "Switch to Control mode to type clipboard"
            return
        }
        guard !text.isEmpty else {
            window.clipboardStatusText = "Host clipboard has no text"
            return
        }
        guard let machine = machines.first(where: { $0.id == window.machineID }) else { return }
        if isDemoMode {
            let plan = ANAAdbKeyMapper.planClipboardKeystrokes(text)
            window.clipboardStatusText = "Typed \(plan.keystrokes.count) keystrokes"
            return
        }
        guard let session = machine.activeSession else {
            window.clipboardStatusText = "Not connected"
            return
        }
        guard !window.isClipboardBusy else { return }
        window.isClipboardBusy = true
        window.clipboardStatusText = "Typing \(text.count) chars..."
        let pt = ANAQuickDrawPoint(
            x: Int16(clamping: max(0, window.lastPointerX)),
            y: Int16(clamping: max(0, window.lastPointerY))
        )
        Task { @MainActor in
            do {
                let result = try await session.typeClipboardText(
                    text,
                    interKeyDelay: .milliseconds(20),
                    location: pt
                )
                window.isClipboardBusy = false
                if result.skippedCount > 0 {
                    window.clipboardStatusText = "Typed \(result.keystrokesSent) keys (\(result.skippedCount) skipped)"
                } else {
                    window.clipboardStatusText = "Typed \(result.keystrokesSent) keystrokes"
                }
            } catch {
                window.isClipboardBusy = false
                window.clipboardStatusText = "Type failed: \(error.localizedDescription)"
            }
        }
    }

    func requestFullFrameRefresh(for window: ANARemoteScreenWindow) {
        guard let machine = machines.first(where: { $0.id == window.machineID }) else { return }
        if isDemoMode {
            refreshSyntheticVisuals(for: machine)
            return
        }
        if let session = machine.activeSession {
            Task { try? await session.requestDirtyRect() }
        }
    }

    func disconnectRemoteWindow(_ window: ANARemoteScreenWindow) {
        window.capture.cancelRecording()
        window.isOpen = false
        window.isDisconnected = true
        guard let machine = machines.first(where: { $0.id == window.machineID }) else { return }
        machine.observeTask?.cancel()
        machine.observeTask = nil
        if let session = machine.activeSession {
            Task { try? await session.stopObserving() }
        }
        cleanupUnusedSessionIfNeeded(forMachineID: machine.id)
    }

    // MARK: - Real-Time Two-Way Text Chat (`0x0035` / `0x0036`)

    func openTextChat(for machine: ANALabMachine, useHelper: Bool) {
        if let existing = chatWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) {
            SetWindowFocus.now(existing.windowID)
            return
        }
        if isDemoMode {
            openDemoTextChat(for: machine)
            return
        }
        if machine.activeSession != nil {
            startLiveTextChat(for: machine)
        } else {
            promptPassword(for: machine, action: .textChat)
        }
    }

    func openDemoTextChat(for machine: ANALabMachine) {
        if let existing = chatWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) {
            SetWindowFocus.now(existing.windowID)
            return
        }
        let win = ANAChatWindow(machine: machine, adminName: "AfterTalk")
        let now = Date()
        win.messages = [
            ANAChatMessage(
                sequence: 1,
                sender: .local,
                text: "Hi \(machine.endpoint.name)! Ready for today's lab demo?",
                timestamp: now.addingTimeInterval(-90)
            ),
            ANAChatMessage(
                sequence: 2,
                sender: .remote,
                text: "Yes! AppleTalk + ANA 4.0 looks awesome!",
                timestamp: now.addingTimeInterval(-45)
            ),
            ANAChatMessage(
                sequence: 3,
                sender: .local,
                text: "Great — let me know if you need any help with SimpleText.",
                timestamp: now.addingTimeInterval(-15)
            ),
        ]
        win.nextDemoSequence = 4
        win.peerLiveText = "All set here, thanks!"
        win.statusText = "Connected (Demo Text Chat)"
        win.scrollToBottom = true
        chatWindows.append(win)
        SetWindowFocus.now(win.windowID)
    }

    /// This computer's name, as workstations show it to their users.
    var computerName: () -> String = { ComputerName.system }

    private func startLiveTextChat(for machine: ANALabMachine) {
        guard let session = machine.activeSession else { return }
        let effectiveAdmin = computerName()
        let win = ANAChatWindow(machine: machine, adminName: effectiveAdmin)
        win.statusText = "Opening Text Chat..."
        chatWindows.append(win)
        SetWindowFocus.now(win.windowID)

        win.eventTask = Task { @MainActor [weak self, weak machine, weak win] in
            do {
                let chat = try await session.startTextChat(
                    adminName: effectiveAdmin,
                    adminUserName: machine?.sessionUsername ?? ""
                )
                guard !Task.isCancelled, let win, win.isOpen else {
                    await chat.close()
                    return
                }
                win.chatSession = chat
                win.isActive = true
                win.statusText = "Connected (0x0035 / 0x0036)"
                machine?.statusText = "Text Chat"

                for await event in chat.events {
                    guard !Task.isCancelled else { break }
                    switch event {
                    case .opened:
                        win.statusText = "Connected (0x0035 / 0x0036)"
                    case .peerTyping(let draft):
                        win.peerLiveText = draft
                        win.scrollToBottom = true
                    case .message(let msg):
                        win.messages.append(msg)
                        win.scrollToBottom = true
                    case .keepaliveReceived:
                        break
                    case .closed(let reason):
                        win.isActive = false
                        win.peerLiveText = ""
                        switch reason {
                        case .localClosed:
                            win.statusText = "Chat ended."
                        case .remoteClosed:
                            win.statusText = "Chat ended by \(win.computerName)."
                        case .peerTimedOut:
                            win.statusText = "Connection to \(win.computerName) timed out."
                        case .sessionDisconnected:
                            win.statusText = "Disconnected from \(win.computerName)."
                        }
                        win.messages.append(
                            ANAChatMessage(sequence: UInt64(win.messages.count + 10000), sender: .system, text: win.statusText)
                        )
                        win.scrollToBottom = true
                    }
                }
            } catch {
                guard !Task.isCancelled, let win else { return }
                win.isActive = false
                win.statusText = PlatinumForm.friendlyError(error)
                if let machine {
                    self?.requestFailed(error, session: session, machine: machine)
                }
            }
        }
    }

    func sendChatMessage(in window: ANAChatWindow) {
        let trimmed = window.inputDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard window.isActive, !trimmed.isEmpty else { return }
        let textToSend = window.inputDraft
        window.inputDraft = ""

        if isDemoMode {
            let seq = window.nextDemoSequence
            window.nextDemoSequence += 1
            window.messages.append(ANAChatMessage(sequence: seq, sender: .local, text: textToSend))
            window.scrollToBottom = true
            return
        }

        guard let chat = window.chatSession else { return }
        Task { @MainActor [weak window] in
            do {
                let sent = try await chat.sendMessage(textToSend)
                guard let window else { return }
                window.messages.append(contentsOf: sent)
                window.scrollToBottom = true
            } catch {
                window?.statusText = PlatinumForm.friendlyError(error)
                window?.isActive = false
            }
        }
    }

    func closeChatWindow(_ window: ANAChatWindow) {
        let wasActive = window.isActive
        window.isActive = false
        window.isOpen = false
        window.eventTask?.cancel()
        window.eventTask = nil
        let chat = window.chatSession
        window.chatSession = nil
        if let chat, wasActive {
            Task { await chat.close() }
        }
        cleanupUnusedSessionIfNeeded(forMachineID: window.machineID)
    }

    func handleClosedChatWindows(_ closed: [ANAChatWindow]) {
        for win in closed {
            closeChatWindow(win)
        }
    }

    /// Logs out of a Mac without open windows, at once or as soon as its copy, shared screen or audio ends.
    private func cleanupUnusedSessionIfNeeded(forMachineID machineID: String) {
        guard let machine = machines.first(where: { $0.id == machineID }) else { return }
        machine.releaseTask?.cancel()
        machine.releaseTask = nil
        guard !hasWindow(for: machineID) else { return }
        guard hasBackgroundWork(for: machineID) else {
            releaseSession(of: machine)
            return
        }
        machine.releaseTask = Task { @MainActor [weak self, weak machine] in
            while let self, let machine, !self.hasWindow(for: machineID) {
                guard self.hasBackgroundWork(for: machineID) else {
                    machine.releaseTask = nil
                    self.releaseSession(of: machine)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func hasWindow(for machineID: String) -> Bool {
        remoteWindows.contains { $0.machineID == machineID && $0.isOpen }
            || chatWindows.contains { $0.machineID == machineID && $0.isOpen && $0.isActive }
    }

    // MARK: - Password Auth Prompt & Live Session Establishment

    func requestAudioAuthentication(for machine: ANALabMachine) {
        promptPassword(for: machine, action: .openAudioDialog)
    }

    /// Use `url` as the item to copy, dropping the temporary copy made for an earlier drop.
    func setCopySource(_ url: URL, isStaged: Bool = false) {
        discardStagedCopyItem()
        copyItemsSourcePathDraft = url.path
        if isStaged { stagedCopyItem = url }
    }

    /// Remove the temporary copy, if there is one, and any reference to it in the Copy Items dialog.
    func discardStagedCopyItem() {
        guard let staged = stagedCopyItem else { return }
        stagedCopyItem = nil
        if copyItemsSourcePathDraft == staged.path { copyItemsSourcePathDraft = "" }
        StagedItem.remove(at: staged)
    }

    /// Hand the temporary copy over to the caller, which removes it, when it is the item at `path`.
    /// Any other temporary copy is no longer wanted and is removed here.
    func takeStagedCopyItem(at path: String) -> URL? {
        guard let staged = stagedCopyItem, staged.path == path else {
            discardStagedCopyItem()
            return nil
        }
        stagedCopyItem = nil
        return staged
    }

    /// The Connect dialog was closed without connecting, so its action will not happen.
    func cancelPasswordPrompt() {
        showPasswordModal = false
        passwordPromptError = ""
        if case .copyItems = pendingAuthAction { discardStagedCopyItem() }
        pendingAuthAction = nil
        pendingAuthMachine = nil
    }

    /// Lists a computer again that a scan missed, or listed anew, while the user logged in to it.
    private func putInList(_ machine: ANALabMachine) {
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[index] = machine
        } else {
            machines.append(machine)
        }
    }

    func promptPassword(for machine: ANALabMachine, action: PendingAuthAction) {
        pendingTyping = nil
        pendingAuthMachine = machine
        pendingAuthAction = action
        loginPromptCount += 1
        usernameDraft = machine.sessionUsername
        passwordDraft = machine.sessionPassword.isEmpty ? ANAConstants.defaultClassicPassword : machine.sessionPassword
        passwordPromptError = ""
        showPasswordModal = true
    }

    func submitPasswordPrompt(useHelperForInterface: @escaping @MainActor (String) -> Bool) {
        guard let machine = pendingAuthMachine,
              let action = pendingAuthAction else {
            cancelPasswordPrompt()
            return
        }
        let user = usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = passwordDraft
        let useHelper = useHelperForInterface(machine.endpoint.interface)
        let promptCount = loginPromptCount
        passwordPromptError = ""
        showPasswordModal = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let session: ANASession
                switch machine.endpoint.transportAddress {
                case .udp(let host, let port):
                    session = try await PlatformBridge.connectANAUDP(
                        host: host,
                        port: port,
                        name: machine.endpoint.name,
                        username: user,
                        password: pwd,
                        adminName: "Administrator",
                        requestTimeout: .seconds(8)
                    )
                case .appleTalk:
                    let localSocket = ANAConstants.ddpSocket
                    let (io, openSpec, _) = try Self.makeDatagramIO(
                        interface: machine.endpoint.interface,
                        useHelper: useHelper,
                        localSocket: localSocket
                    )
                    let client = try await AppleTalkClient.open(
                        io,
                        interface: machine.endpoint.interface,
                        openSpec: openSpec,
                        replySocket: localSocket
                    )
                    do {
                        session = try await ANAClient.connect(
                            to: machine.endpoint,
                            over: io,
                            localAddress: client.address,
                            username: user,
                            password: pwd,
                            adminName: "Administrator",
                            requestTimeout: .seconds(8),
                            closeIOOnTeardown: false
                        )
                    } catch {
                        await io.close()
                        throw error
                    }
                    if let prevIO = self.activeIOs.removeValue(forKey: machine.id) {
                        await prevIO.close()
                    }
                    self.activeIOs[machine.id] = io
                }

                if let earlier = machine.activeSession {
                    Task { await earlier.disconnect() }
                }
                machine.activeSession = session
                self.putInList(machine)
                machine.sessionUsername = user
                machine.sessionPassword = pwd
                machine.statusText = "Connected"

                if let inv = try? await session.fetchInventory() {
                    machine.inventory = inv
                    machine.isScreenLocked = inv.isScreenLocked
                    machine.curtainMessage = inv.curtainMessage
                }

                switch action {
                case .observe(let controlMode):
                    self.startLiveRemoteScreen(for: machine, controlMode: controlMode)
                case .shareScreen:
                    self.beginLiveShareScreen(for: machine)
                case .textChat:
                    self.startLiveTextChat(for: machine)
                case .fetchInventory:
                    self.requestInventory(for: machine, useHelper: useHelper)
                case .sendMessage(let body):
                    self.sendMessage(to: machine, body: body, useHelper: useHelper)
                case .setScreenLock(let locked, let msg):
                    self.setScreenLocked(for: machine, locked: locked, message: msg, useHelper: useHelper)
                case .openApp(let name):
                    self.openApplication(name, on: machine, useHelper: useHelper)
                case .copyItems(let localPath, let dest, let policy, let copyAndOpen, let unwrap):
                    self.copyItems(
                        localPath: localPath,
                        destination: dest,
                        conflictPolicy: policy,
                        copyAndOpen: copyAndOpen,
                        unwrapArchives: unwrap,
                        on: machine,
                        useHelper: useHelper
                    )
                case .quitApplications:
                    self.quitApplications(on: machine, useHelper: useHelper)
                case .emptyTrash:
                    self.emptyTrash(on: machine, useHelper: useHelper)
                case .logoutUser:
                    self.logoutUser(on: machine, useHelper: useHelper)
                case .powerAction(let power):
                    self.performPowerAction(power, on: machine, useHelper: useHelper)
                case .openAudioDialog:
                    self.audioController.open(for: machine)
                }
            } catch {
                // The user may have asked for a login to another Mac meanwhile. That dialog stays as
                // it is, so that its password does not go to this Mac.
                guard self.loginPromptCount == promptCount else {
                    self.errorMessage = "Could not connect to \(machine.endpoint.name). "
                        + PlatinumForm.friendlyError(error)
                    return
                }
                self.passwordPromptError = PlatinumForm.friendlyError(error)
                self.showPasswordModal = true
            }
        }
    }

    private func startLiveRemoteScreen(for machine: ANALabMachine, controlMode: Bool) {
        guard machine.activeSession != nil else { return }
        let win = ANARemoteScreenWindow(machine: machine, controlMode: controlMode)
        if controlMode, let pendingTyping, pendingTyping.machineID == machine.id {
            win.textToTypeWhenReady = pendingTyping.text
        }
        pendingTyping = nil
        remoteWindows.append(win)
        SetWindowFocus.now(win.windowID)
        startPictures(in: win)
    }

    /// Asks the Mac to send its screen to `window`, in the window's mode. Pictures that it already
    /// sends are stopped first.
    private func startPictures(in win: ANARemoteScreenWindow) {
        guard let machine = machines.first(where: { $0.id == win.machineID }),
              let session = machine.activeSession else { return }
        let controlMode = win.isControlMode
        win.pictures = .starting(control: controlMode)

        let earlier = machine.observeTask
        earlier?.cancel()
        machine.observeTask = Task { @MainActor [weak self, weak machine, weak win] in
            do {
                if let earlier {
                    await earlier.value
                    try await session.stopObserving()
                    try Task.checkCancellation()
                }
                let stream = try await session.startObserving(
                    controlMode: controlMode ? .controlShared : .observe
                )
                for await frame in stream {
                    guard !Task.isCancelled, let machine, let win, win.isOpen else { break }
                    win.pictures = .running(control: controlMode)
                    win.uploadFramebuffer(frame.framebuffer)
                    win.frameCount += 1
                    machine.isScreenLocked = frame.framebuffer.isScreenLocked
                    machine.statusText = frame.framebuffer.isScreenLocked
                        ? "Screen Locked"
                        : (win.isControlMode ? "Controlling" : "Observing")
                    machine.updateThumbnail(from: frame.framebuffer)
                    if let text = win.textToTypeWhenReady {
                        win.textToTypeWhenReady = nil
                        self?.type(text, to: win)
                    }
                }
                // The Mac stopped sending, or the connection to it ended.
                guard !Task.isCancelled, let machine, let win, win.isOpen else { return }
                win.pictures = .ended
                win.updateStatusText()
                machine.statusText = "Connected"
                if await !session.connected {
                    self?.dropSession(session, of: machine)
                }
            } catch {
                guard !Task.isCancelled, let machine else { return }
                win?.pictures = .ended
                win?.updateStatusText()
                self?.requestFailed(error, session: session, machine: machine)
            }
        }
    }

    // MARK: - Synthetic Classic Mac Lab Demo (for Preview & Automated Screenshot QA)

    /// Populate a realistic 4-Mac Classic Mac OS 9 Computer Lab using authentic
    /// `MLS 2.0` / DDP socket `0x27` (39) endpoints for offline preview and screenshot QA.
    func seedDemoLab() {
        stopAll()
        remoteWindows.removeAll()
        isDemoMode = true
        isDiscovering = false
        errorMessage = ""

        let specs: [(name: String, zone: String, addr: AppleTalkAddress, inv: ANAInventoryReport, state: ANASyntheticDesktop.State, status: String)] = [
            (
                name: "Lab PowerMac G3",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 21, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "Lab PowerMac G3",
                    machineModel: "Power Macintosh G3 (Blue & White)",
                    cpuDescription: "PowerPC 750 @ 400 MHz",
                    ramMegabytes: 256,
                    osVersion: "Mac OS 9.2.2",
                    networkAssistantVersion: "Network Assistant Client 4.0.3",
                    appleTalkAddress: "100.21.39",
                    ipAddress: "192.168.10.21",
                    macAddress: "00:0A:95:10:21:01",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "SimpleText",
                    mountedVolumes: ["Macintosh HD", "Lab Server", "Student Work"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "Lab PowerMac G3",
                    frontmostApplication: "SimpleText",
                    documentLines: [
                        "CS 101 - Intro to Macintosh Lab",
                        "Assignment 3: AppleTalk Networking",
                        "",
                        "1. Open Chooser from the Apple menu.",
                        "2. Select AppleShare in Computer Lab.",
                        "3. Save your report to Lab Server.",
                    ],
                    cursorX: 252,
                    cursorY: 184,
                    isScreenLocked: false,
                    desktopTheme: 0,
                    clockText: "2:45 PM"
                ),
                status: "Observing"
            ),
            (
                name: "iMac DV 400",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 34, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "iMac DV 400",
                    machineModel: "iMac (Slot Loading)",
                    cpuDescription: "PowerPC 750 @ 400 MHz",
                    ramMegabytes: 192,
                    osVersion: "Mac OS 9.1",
                    networkAssistantVersion: "Network Assistant Client 4.0.3",
                    appleTalkAddress: "100.34.39",
                    ipAddress: "192.168.10.34",
                    macAddress: "00:0A:95:10:34:02",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "HyperCard",
                    mountedVolumes: ["Macintosh HD", "Lab Server"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "iMac DV 400",
                    frontmostApplication: "HyperCard",
                    documentLines: [
                        "HyperCard Stack: Solar System Tour",
                        "Card 4 of 12 - Mars Overview",
                        "",
                        "Orbit Period: 687 Earth days",
                        "Moons: Phobos and Deimos",
                    ],
                    cursorX: 310,
                    cursorY: 210,
                    isScreenLocked: false,
                    desktopTheme: 1,
                    clockText: "2:45 PM"
                ),
                status: "Available"
            ),
            (
                name: "PowerBook G3 Pismo",
                zone: "Faculty",
                addr: AppleTalkAddress(network: 101, node: 14, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "PowerBook G3 Pismo",
                    machineModel: "PowerBook G3 (FireWire)",
                    cpuDescription: "PowerPC 750 @ 500 MHz",
                    ramMegabytes: 384,
                    osVersion: "Mac OS 9.2.2",
                    networkAssistantVersion: "Remote Desktop Classic 1.2",
                    appleTalkAddress: "101.14.39",
                    ipAddress: "192.168.10.14",
                    macAddress: "00:0A:95:10:14:03",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "ClarisWorks",
                    mountedVolumes: ["Pismo HD", "Faculty Share"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "PowerBook G3 Pismo",
                    frontmostApplication: "ClarisWorks",
                    documentLines: [
                        "Faculty Lecture Notes - Week 7",
                        "Classic AppleTalk Protocols",
                        "",
                        "- NBP: MLS 2.0 on DDP Socket 39",
                        "- NetCommander: DDP 0xAF / UDP 3283",
                        "- AFP: Apple Filing Protocol",
                    ],
                    cursorX: 188,
                    cursorY: 142,
                    isScreenLocked: false,
                    desktopTheme: 2,
                    clockText: "2:45 PM"
                ),
                status: "Available"
            ),
            (
                name: "Performa 6400",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 52, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "Performa 6400",
                    machineModel: "Macintosh Performa 6400/200",
                    cpuDescription: "PowerPC 603e @ 200 MHz",
                    ramMegabytes: 64,
                    osVersion: "Mac OS 8.6",
                    networkAssistantVersion: "Network Assistant Client 3.6.1",
                    appleTalkAddress: "100.52.39",
                    ipAddress: "192.168.10.52",
                    macAddress: "00:0A:95:10:52:04",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 8,
                    frontmostApplication: "Finder",
                    mountedVolumes: ["Macintosh HD"],
                    isScreenLocked: true,
                    curtainMessage: "Eyes on the front of the room."
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "Performa 6400",
                    frontmostApplication: "Finder",
                    isScreenLocked: true,
                    curtainMessage: "Eyes on the front of the room.",
                    desktopTheme: 3,
                    clockText: "2:45 PM"
                ),
                status: "Screen Locked"
            ),
        ]

        machines = specs.map { spec in
            let ep = ANAClientEndpoint(
                name: spec.name,
                nbpType: ANAConstants.primaryNBPType,
                zone: spec.zone,
                address: spec.addr,
                interface: "en0"
            )
            let machine = ANALabMachine(
                endpoint: ep,
                inventory: spec.inv,
                statusText: spec.status,
                isScreenLocked: spec.inv.isScreenLocked,
                curtainMessage: spec.inv.curtainMessage,
                desktopTheme: spec.state.desktopTheme
            )
            machine.syntheticState = spec.state
            if let fb = renderSyntheticFramebuffer(for: machine, width: 640, height: 480) {
                machine.updateThumbnail(from: fb)
            }
            return machine
        }
        selectedMachineID = machines.first?.id
        statusFeedback = "4 Classic Macs discovered (MLS 2.0, DDP socket 39) across 2 AppleTalk zones."
    }

    private func renderSyntheticFramebuffer(for machine: ANALabMachine, width: Int, height: Int) -> ANAFramebuffer? {
        let state = machine.syntheticState ?? ANASyntheticDesktop.State(
            computerName: machine.endpoint.name,
            isScreenLocked: machine.isScreenLocked,
            curtainMessage: machine.curtainMessage.isEmpty ? "Screen locked by Administrator." : machine.curtainMessage,
            desktopTheme: machine.desktopTheme
        )
        let rgba = ANASyntheticDesktop.render(width: width, height: height, state: state)
        guard var fb = try? ANAFramebuffer(width: width, height: height) else { return nil }
        try? fb.replaceRGBA(rgba, width: width, height: height, isScreenLocked: state.isScreenLocked)
        return fb
    }

    func refreshSyntheticVisuals(for machine: ANALabMachine) {
        guard let fb = renderSyntheticFramebuffer(for: machine, width: 640, height: 480) else { return }
        machine.updateThumbnail(from: fb)
        for win in remoteWindows where win.machineID == machine.id && win.isOpen {
            win.uploadFramebuffer(fb)
            win.frameCount += 1
            win.isScreenLocked = machine.isScreenLocked
            win.curtainMessage = machine.curtainMessage
            win.statusText = machine.isScreenLocked
                ? "Screen Locked"
                : (win.isControlMode ? "Controlling" : "Observing")
        }
    }

    // MARK: - Transport Factory

    private static func makeDatagramIO(
        interface: String,
        useHelper: Bool,
        localSocket: UInt8
    ) throws -> (io: any AppleTalkDatagramIO, openSpec: String, displayIface: String) {
        try PlatformBridge.makeANADatagramIO(interface: interface, useHelper: useHelper, localSocket: localSocket)
    }
}
