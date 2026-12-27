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
    var isControlMode: Bool

    @State var isOpen: Bool = true
    @State var statusText: String = "Connecting..."
    @State var frameCount: Int = 0
    @State var pixelDepth: Int = 8
    @State var showFlashNoteModal: Bool = false
    @State var flashNoteDraft: String = ""

    var screenTextureID: ImTextureID = ImTextureID_Invalid
    var screenWidth: Int = 640
    var screenHeight: Int = 480
    var lastPointerX: Int = -1
    var lastPointerY: Int = -1
    var wasLeftMouseDown: Bool = false

    fileprivate var session: TimbuktuScreenSession?
    fileprivate var pumpTask: Task<Void, Never>?
    fileprivate var transportCleanup: (@Sendable () async -> Void)?

    init(entry: TimbuktuHostEntry, controlMode: Bool) {
        self.hostID = entry.id
        self.computerName = entry.endpoint.name
        self.addressString = entry.endpoint.address.displayString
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

    var windowTitle: String {
        let mode = isControlMode ? "Control" : "Observe"
        return "\(computerName) — Timbuktu \(mode)"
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
    }
}

/// Manages Timbuktu Pro host discovery, authentication prompts, live remote screen windows,
/// and FlashNotes for `AfterTalkGUI`.
@MainActor
final class TimbuktuService {
    var hosts: [TimbuktuHostEntry] = []
    var remoteWindows: [TimbuktuRemoteScreenWindow] = []
    var isDiscovering: Bool = false
    var isDemoMode: Bool = false
    var lastError: String = ""

    // Auth / FlashNote modal state (hosted inside Chooser when a Timbuktu host is selected)
    @State var showAuthModal: Bool = false
    @State var authHostID: String?
    @State var authPendingControlMode: Bool = false
    @State var authPendingFlashNote: Bool = false
    @State var authUseGuest: Bool = true
    @State var authUsernameDraft: String = ""
    @State var authPasswordDraft: String = ""
    @State var authErrorText: String = ""

    @State var showFlashNoteModal: Bool = false
    @State var flashNoteHostID: String?
    @State var flashNoteDraft: String = ""

    private var savedCredentialsByHostID: [String: TimbuktuCredentials] = [:]
    private var discoveryTask: Task<Void, Never>?

    // MARK: - Discovery & Manual IP

    func discover(interfaces: [String], zone: String, appleTalkActive: Bool) {
        guard !isDemoMode else { return }
        discoveryTask?.cancel()
        guard appleTalkActive, !interfaces.isEmpty else {
            isDiscovering = false
            return
        }
        isDiscovering = true
        lastError = ""
        let targetInterfaces = interfaces
        let targetZone = zone.isEmpty ? "*" : zone

        discoveryTask = Task { [weak self] in
            var found: [TimbuktuEndpoint] = []
            for iface in targetInterfaces {
                guard !Task.isCancelled else { break }
                do {
                    let device = try PlatformFactory.createRawEthernetDevice(
                        interface: iface,
                        promiscuous: true,
                        enableSNAPFilter: true
                    )
                    let mac = try PlatformFactory.macAddress(for: iface)
                    let node = AppleTalkNode(device: device, mac: mac)
                    defer {
                        node.close()
                        device.close()
                    }
                    _ = try await node.start()
                    let discovered = try await TimbuktuClient.discoverHosts(
                        on: node,
                        zone: targetZone,
                        interface: iface,
                        timeout: .seconds(2)
                    )
                    found.append(contentsOf: discovered)
                } catch {
                    // Continue scanning remaining interfaces
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.mergeDiscoveredAppleTalk(found)
                self.isDiscovering = false
            }
        }
    }

    private func mergeDiscoveredAppleTalk(_ discovered: [TimbuktuEndpoint]) {
        // Keep manually added IP hosts and update/add discovered AppleTalk hosts.
        var byID: [String: TimbuktuHostEntry] = [:]
        for existing in hosts {
            if case .ip = existing.endpoint.address {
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

    func promptAndOpenRemoteScreen(for entry: TimbuktuHostEntry, controlMode: Bool) {
        if isDemoMode {
            openDemoRemoteScreen(for: entry, controlMode: controlMode)
            return
        }
        if let saved = savedCredentialsByHostID[entry.id] {
            openRemoteScreen(for: entry, controlMode: controlMode, credentials: saved)
            return
        }
        authHostID = entry.id
        authPendingControlMode = controlMode
        authPendingFlashNote = false
        authErrorText = ""
        showAuthModal = true
    }

    func submitAuthModal() {
        guard let hostID = authHostID, let entry = hosts.first(where: { $0.id == hostID }) else {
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
            flashNoteHostID = entry.id
            showFlashNoteModal = true
        } else {
            openRemoteScreen(for: entry, controlMode: authPendingControlMode, credentials: creds)
        }
    }

    func openRemoteScreen(for entry: TimbuktuHostEntry, controlMode: Bool, credentials: TimbuktuCredentials) {
        if let existing = remoteWindows.first(where: { $0.hostID == entry.id && $0.isOpen }) {
            SetWindowFocus.now(existing.windowID)
            return
        }

        let win = TimbuktuRemoteScreenWindow(entry: entry, controlMode: controlMode)
        remoteWindows.append(win)
        entry.statusText = controlMode ? "Controlling" : "Observing"

        let endpoint = entry.endpoint
        win.pumpTask = Task { [weak self, weak win] in
            do {
                let (provider, cleanup) = try await Self.makeProvider(for: endpoint)
                await MainActor.run { win?.transportCleanup = cleanup }

                let session = try await TimbuktuClient.openScreenSession(
                    provider: provider,
                    mode: controlMode ? .control : .observe,
                    credentials: credentials,
                    timeout: .seconds(8)
                )
                await MainActor.run {
                    win?.session = session
                    win?.statusText = controlMode ? "Controlling" : "Observing"
                }

                let stream = await session.frames()
                for await frame in stream {
                    guard !Task.isCancelled else { break }
                    await MainActor.run {
                        win?.uploadFrame(frame)
                    }
                }
                await session.close()
                await cleanup()
                await MainActor.run {
                    if let win, win.isOpen {
                        win.statusText = "Disconnected"
                    }
                    entry.statusText = "Available"
                }
            } catch {
                await MainActor.run { [weak self] in
                    win?.statusText = "Error: \(error.localizedDescription)"
                    entry.statusText = "Available"
                    self?.lastError = error.localizedDescription
                    if case TimbuktuError.authenticationFailed = error {
                        self?.savedCredentialsByHostID.removeValue(forKey: entry.id)
                    }
                }
            }
        }
    }

    func forwardInput(_ event: TimbuktuInputEvent, to window: TimbuktuRemoteScreenWindow) {
        guard window.isControlMode, let session = window.session else { return }
        Task {
            try? await session.sendInput(event)
        }
    }

    func forwardDoubleClick(x: Int16, y: Int16, modifiers: TimbuktuModifiers, to window: TimbuktuRemoteScreenWindow) {
        guard window.isControlMode, let session = window.session else { return }
        Task {
            try? await session.doubleClick(x: x, y: y, modifiers: modifiers)
        }
    }

    func disconnectRemoteWindow(_ window: TimbuktuRemoteScreenWindow) {
        window.isOpen = false
        handleClosedRemoteWindows([window])
    }

    func handleClosedRemoteWindows(_ closed: [TimbuktuRemoteScreenWindow]) {
        for win in closed {
            win.pumpTask?.cancel()
            win.pumpTask = nil
            let session = win.session
            let cleanup = win.transportCleanup
            win.session = nil
            win.transportCleanup = nil
            Task {
                await session?.close()
                await cleanup?()
            }
            if let entry = hosts.first(where: { $0.id == win.hostID }) {
                entry.statusText = "Available"
            }
        }
    }

    // MARK: - FlashNotes

    func sendFlashNote(to entry: TimbuktuHostEntry, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            entry.statusText = "FlashNote Sent"
            return
        }
        let creds = savedCredentialsByHostID[entry.id] ?? .guest
        let endpoint = entry.endpoint
        Task { [weak self] in
            do {
                let (provider, cleanup) = try await Self.makeProvider(for: endpoint)
                defer { Task { await cleanup() } }
                try await TimbuktuClient.sendFlashNote(
                    provider: provider,
                    note: TimbuktuFlashNote(message: trimmed),
                    credentials: creds,
                    timeout: .seconds(10)
                )
                await MainActor.run {
                    entry.statusText = "FlashNote Sent"
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.lastError = error.localizedDescription
                }
            }
        }
    }

    func stopAll() {
        discoveryTask?.cancel()
        discoveryTask = nil
        let open = remoteWindows
        remoteWindows.removeAll()
        handleClosedRemoteWindows(open)
        isDiscovering = false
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

    func openDemoRemoteScreen(for entry: TimbuktuHostEntry, controlMode: Bool) {
        let win = TimbuktuRemoteScreenWindow(entry: entry, controlMode: controlMode)
        win.statusText = controlMode ? "Controlling" : "Observing"
        // Paint a crisp classic System 7.5.5 teal 8x8 desktop preview for screenshot QA.
        let w = 640
        let h = 480
        var rgba = Data(count: w * h * 4)
        rgba.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            func setPx(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
                guard x >= 0, x < w, y >= 0, y < h else { return }
                let o = (y * w + x) * 4
                p[o] = r; p[o + 1] = g; p[o + 2] = b; p[o + 3] = 0xFF
            }
            func fillRect(_ rx: Int, _ ry: Int, _ rw: Int, _ rh: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
                for y in max(0, ry)..<min(h, ry + rh) {
                    for x in max(0, rx)..<min(w, rx + rw) {
                        setPx(x, y, r, g, b)
                    }
                }
            }
            func strokeRect(_ rx: Int, _ ry: Int, _ rw: Int, _ rh: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
                fillRect(rx, ry, rw, 1, r, g, b)
                fillRect(rx, ry + rh - 1, rw, 1, r, g, b)
                fillRect(rx, ry, 1, rh, r, g, b)
                fillRect(rx + rw - 1, ry, 1, rh, r, g, b)
            }

            // 1. System 7.5.5 teal 8x8 desktop pattern
            for y in 20..<h {
                for x in 0..<w {
                    let grid = ((x & 7) == 0 || (y & 7) == 0)
                    setPx(x, y, grid ? 0x22 : 0x33, grid ? 0x77 : 0x99, grid ? 0x88 : 0xAA)
                }
            }
            // 2. Classic white menu bar with rainbow Apple mark & divider
            fillRect(0, 0, w, 19, 0xFF, 0xFF, 0xFF)
            fillRect(0, 19, w, 1, 0x00, 0x00, 0x00)
            let appleColors: [(UInt8, UInt8, UInt8)] = [
                (0x61, 0xBB, 0x46), (0xFD, 0xB8, 0x27), (0xF5, 0x82, 0x1F),
                (0xE0, 0x3A, 0x3E), (0x96, 0x3D, 0x97), (0x00, 0x9D, 0xDC)
            ]
            for (idx, col) in appleColors.enumerated() {
                fillRect(14, 4 + idx * 2, 10, 2, col.0, col.1, col.2)
            }
            // Menu bar placeholder bars (File, Edit, View, Label, Special)
            for bx in [40, 74, 108, 146, 190] {
                fillRect(bx, 7, 22, 6, 0x22, 0x22, 0x22)
            }

            // 3. System 7 Finder window ("MacHD") with drop shadow, pinstripe titlebar, close box & scrollbars
            fillRect(72, 62, 412, 272, 0x11, 0x22, 0x26) // drop shadow
            fillRect(70, 60, 412, 272, 0xFF, 0xFF, 0xFF)
            strokeRect(70, 60, 412, 272, 0x00, 0x00, 0x00)
            fillRect(71, 61, 410, 19, 0xEE, 0xEE, 0xEE)
            for sy in stride(from: 64, through: 76, by: 2) {
                fillRect(76, sy, 400, 1, 0x77, 0x77, 0x77)
            }
            // Close box
            fillRect(80, 65, 11, 11, 0xFF, 0xFF, 0xFF)
            strokeRect(80, 65, 11, 11, 0x00, 0x00, 0x00)
            // Centered title plaque
            fillRect(238, 63, 76, 15, 0xEE, 0xEE, 0xEE)
            fillRect(256, 68, 40, 5, 0x11, 0x11, 0x11)
            fillRect(71, 80, 410, 1, 0x00, 0x00, 0x00)
            // Header bar (items / MB in disk / MB available)
            fillRect(71, 81, 410, 18, 0xF8, 0xF8, 0xF8)
            fillRect(71, 99, 410, 1, 0x00, 0x00, 0x00)
            fillRect(71, 101, 410, 1, 0x00, 0x00, 0x00)
            // Right scrollbar & bottom scrollbar
            fillRect(466, 102, 15, 229, 0xDD, 0xDD, 0xDD)
            fillRect(465, 102, 1, 229, 0x00, 0x00, 0x00)
            fillRect(71, 316, 410, 15, 0xDD, 0xDD, 0xDD)
            fillRect(71, 315, 410, 1, 0x00, 0x00, 0x00)
            // Classic folder icons inside MacHD window
            for (fx, fy) in [(106, 126), (206, 126), (306, 126), (106, 212), (206, 212)] {
                fillRect(fx, fy, 16, 5, 0x99, 0xBB, 0xEE)
                fillRect(fx, fy + 4, 38, 26, 0x99, 0xBB, 0xEE)
                strokeRect(fx, fy + 4, 38, 26, 0x00, 0x00, 0x00)
                fillRect(fx - 4, fy + 34, 46, 10, 0xFF, 0xFF, 0xFF)
                fillRect(fx + 2, fy + 37, 34, 4, 0x22, 0x22, 0x22)
            }

            // 4. Desktop MacHD icon (top-right) & Trash icon (bottom-right)
            fillRect(558, 42, 42, 24, 0xDD, 0xDD, 0xDD)
            strokeRect(558, 42, 42, 24, 0x00, 0x00, 0x00)
            fillRect(564, 56, 6, 3, 0x22, 0xAA, 0x44)
            fillRect(552, 70, 54, 12, 0xFF, 0xFF, 0xFF)
            fillRect(560, 74, 38, 4, 0x11, 0x11, 0x11)

            fillRect(564, 410, 28, 32, 0xCC, 0xCC, 0xCC)
            strokeRect(564, 410, 28, 32, 0x00, 0x00, 0x00)
            fillRect(560, 406, 36, 4, 0xCC, 0xCC, 0xCC)
            strokeRect(560, 406, 36, 4, 0x00, 0x00, 0x00)
            fillRect(558, 446, 40, 12, 0xFF, 0xFF, 0xFF)
            fillRect(566, 450, 24, 4, 0x11, 0x11, 0x11)
        }
        win.uploadFrame(TimbuktuFrame(width: w, height: h, pixelDepth: 32, rgba: rgba, sequenceNumber: 1))
        remoteWindows.append(win)
        SetWindowFocus.now(win.windowID)
        entry.statusText = controlMode ? "Controlling" : "Observing"
    }

    // MARK: - Transport Factory

    private static func makeProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip(let host, let port):
            return (TimbuktuTCPIPTransportProvider(host: host, udpPort: port), {})
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? PlatformFactory.defaultEthernetInterface() ?? "en0" : endpoint.interface
            let device = try PlatformFactory.createRawEthernetDevice(
                interface: iface,
                promiscuous: true,
                enableSNAPFilter: true
            )
            let mac = try PlatformFactory.macAddress(for: iface)
            let node = AppleTalkNode(device: device, mac: mac)
            do {
                _ = try await node.start()
                let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: addr)
                return (provider, {
                    node.close()
                    device.close()
                })
            } catch {
                node.close()
                device.close()
                throw error
            }
        }
    }
}
