// AppState+Clipboard.swift
// AfterTalkGUI
//
// Reusable bidirectional Classic Mac clipboard helpers on AppState, designed so
// Remote Control windows (Timbuktu Pro & ANA), Program Linking, the Edit menu bar,
// MCP GUI dispatch, and future Network Map context menus share a single clean API
// without duplicating transport or clipboard logic.

import Foundation
import AppleNetworkAssistant
import AppleTalkCore
import PPCToolbox
import TimbuktuProtocol
import ClassicMacFormats

/// Target Classic Mac endpoint for bidirectional clipboard synchronization.
enum RemoteClipboardTarget {
    /// Program Linking over AppleTalk ADSP (`'Jons'`/`'gClp'` & `'pClp'` with Core `'pcli'` fallback).
    case ppcAppleTalk(host: PPCHostEntry, portName: String = "Finder", auth: PPCAuth = .guest)
    /// Program Linking over Mac OS 9 `eppc://` TCP 3031.
    case ppcEPPC(host: String, port: UInt16 = PPCConstants.defaultEPPCPort, portName: String = "Finder", auth: PPCAuth)
    /// Timbuktu Pro Service 4 (`clipboard`, version 2) over AppleTalk or TCP/IP.
    case timbuktu(entry: TimbuktuHostEntry, credentials: TimbuktuCredentials? = nil)
    /// ANA Remote Control keystroke typing fallback (push-only).
    case anaKeystrokes(window: ANARemoteScreenWindow)
}

/// Focused-window clipboard action availability used by native macOS / WASI Edit menus.
struct FocusedClipboardCapability {
    let canPull: Bool
    let canPush: Bool
    let canType: Bool
    let targetLabel: String
}

extension AppState {
    // MARK: - Reusable Target Clipboard API (Ready for Remote Control, Program Linking & Network Map)

    /// The Program Linking host of the Mac in a Remote Control window, for its clipboard.
    ///
    /// It has the same name, network and node as the Mac under control, and is reached over the same interface.
    /// A name alone says little, since every computer chooses its own (Inside AppleTalk, 2nd Ed., chapter 7).
    /// `nil` if no such host was found, or the Mac is controlled over TCP/IP.
    func matchingPPCHost(for window: ANARemoteScreenWindow) -> PPCHostEntry? {
        guard let address = window.endpoint.appleTalkAddress else { return nil }
        return matchingPPCHost(named: window.endpoint.name, network: address.network, node: address.node, interface: window.endpoint.interface)
    }

    /// The Program Linking host with this name and address, reached over `interface`.
    func matchingPPCHost(named name: String, network: UInt16, node: UInt8, interface: String) -> PPCHostEntry? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let matches = ppcService.hosts.filter {
            $0.name.lowercased() == needle && $0.address.network == network && $0.address.node == node
        }
        if let match = matches.first(where: { $0.interface == interface }) { return match }
        // Found over another interface only. The same numbers can belong to another Mac there.
        return matches.first.map { PPCHostEntry(host: $0.host, interface: interface.isEmpty ? links.defaultInterface : interface) }
    }

    /// Pulls the clipboard from `target` into the host OS/browser clipboard (`PlatformBridge`).
    ///
    /// - Parameters:
    ///   - target: Target Classic Mac (Program Linking AppleTalk/EPPC or Timbuktu Pro Service 4).
    ///   - onStatus: Optional callback receiving compact human-readable status updates.
    func pullClipboard(
        from target: RemoteClipboardTarget,
        onStatus: (@MainActor (String) -> Void)? = nil
    ) {
        switch target {
        case .timbuktu(let entry, let creds):
            let matchingWin = timbuktuService.remoteWindows.first { $0.hostID == entry.id }
            timbuktuService.pullClipboard(from: entry, window: matchingWin, credentials: creds)
            onStatus?("Pulling clipboard from \(entry.endpoint.name)...")

        case .ppcAppleTalk(let host, let portName, let auth):
            if ppcService.isDemoMode {
                let demoText = "Copied from \(host.name) via Program Linking"
                let content = MacClipboardContent(text: demoText)
                PlatformBridge.copyToClipboard(demoText)
                onStatus?("Pulled \(content.summaryDescription)")
                return
            }
            let useXPC = shouldUseHelper(forInterface: host.interface)
            onStatus?("Pulling clipboard from \(host.name)...")
            Task { @MainActor in
                do {
                    let content = try await PPCService.pullAppleTalkClipboard(
                        host: host,
                        portName: portName,
                        auth: auth,
                        useXPC: useXPC
                    )
                    if content.isEmpty {
                        onStatus?("Remote clipboard is empty")
                    } else {
                        onStatus?(await PlatformBridge.writeClipboardContent(content))
                    }
                } catch {
                    onStatus?("Pull failed: \(error.localizedDescription)")
                }
            }

        case .ppcEPPC(let host, let port, let portName, let auth):
            onStatus?("Pulling clipboard from eppc://\(host)...")
            Task { @MainActor in
                do {
                    let ports = (try? await PlatformBridge.listEPPCPorts(host: host, port: port)) ?? []
                    let resolved = PPCClient.matchPort(named: portName, from: ports)
                    let content = try await PlatformBridge.pullEPPCClipboard(
                        host: host,
                        port: port,
                        targetPort: resolved,
                        auth: auth
                    )
                    if content.isEmpty {
                        onStatus?("Remote clipboard is empty")
                    } else {
                        onStatus?(await PlatformBridge.writeClipboardContent(content))
                    }
                } catch {
                    onStatus?("Pull failed: \(error.localizedDescription)")
                }
            }

        case .anaKeystrokes(let window):
            if let ppcHost = matchingPPCHost(for: window) {
                pullClipboard(from: .ppcAppleTalk(host: ppcHost, auth: ppcService.currentAuth)) { status in
                    window.clipboardStatusText = status
                    window.lastLocalClipboardGen = PlatformBridge.clipboardChangeGeneration()
                    onStatus?(status)
                }
            } else {
                let msg = "Pull requires Program Linking or Timbuktu"
                window.clipboardStatusText = msg
                onStatus?(msg)
            }
        }
    }

    /// Pushes the host OS/browser clipboard (or explicit `content`) to `target`.
    func pushClipboard(
        to target: RemoteClipboardTarget,
        content overrideContent: MacClipboardContent? = nil,
        onStatus: (@MainActor (String) -> Void)? = nil
    ) {
        switch target {
        case .timbuktu(let entry, let creds):
            let matchingWin = timbuktuService.remoteWindows.first { $0.hostID == entry.id }
            timbuktuService.pushClipboard(
                to: entry,
                window: matchingWin,
                credentials: creds,
                overrideContent: overrideContent
            )
            onStatus?("Pushing clipboard to \(entry.endpoint.name)...")

        case .ppcAppleTalk(let host, let portName, let auth):
            guard let content = overrideContent ?? PlatformBridge.readClipboardContent(), !content.isEmpty else {
                onStatus?("Host clipboard is empty")
                return
            }
            if ppcService.isDemoMode {
                onStatus?("Pushed \(content.summaryDescription)")
                return
            }
            let useXPC = shouldUseHelper(forInterface: host.interface)
            onStatus?("Pushing clipboard to \(host.name)...")
            Task { @MainActor in
                do {
                    try await PPCService.pushAppleTalkClipboard(
                        content,
                        to: host,
                        portName: portName,
                        auth: auth,
                        useXPC: useXPC
                    )
                    onStatus?("Pushed \(content.summaryDescription)")
                } catch {
                    onStatus?("Push failed: \(error.localizedDescription)")
                }
            }

        case .ppcEPPC(let host, let port, let portName, let auth):
            guard let content = overrideContent ?? PlatformBridge.readClipboardContent(), !content.isEmpty else {
                onStatus?("Host clipboard is empty")
                return
            }
            onStatus?("Pushing clipboard to eppc://\(host)...")
            Task { @MainActor in
                do {
                    let ports = (try? await PlatformBridge.listEPPCPorts(host: host, port: port)) ?? []
                    let resolved = PPCClient.matchPort(named: portName, from: ports)
                    try await PlatformBridge.pushEPPCClipboard(
                        host: host,
                        port: port,
                        targetPort: resolved,
                        auth: auth,
                        content: content
                    )
                    onStatus?("Pushed \(content.summaryDescription)")
                } catch {
                    onStatus?("Push failed: \(error.localizedDescription)")
                }
            }

        case .anaKeystrokes(let window):
            if let ppcHost = matchingPPCHost(for: window) {
                // Read before the content, so that Auto-Sync also sends what is copied during the push.
                let clipboardGen = PlatformBridge.clipboardChangeGeneration()
                pushClipboard(to: .ppcAppleTalk(host: ppcHost, auth: ppcService.currentAuth), content: overrideContent) { status in
                    window.clipboardStatusText = status
                    window.lastLocalClipboardGen = clipboardGen
                    onStatus?(status)
                }
            } else {
                anaService.typeClipboard(to: window)
                onStatus?(window.clipboardStatusText)
            }
        }
    }

    /// Lightweight per-frame Auto-Sync poller for an ANA Remote Screen window (pushes host
    /// clipboard changes automatically when a companion Program Linking host is available).
    func pollANAAutoSyncClipboard(for window: ANARemoteScreenWindow) {
        guard window.autoSyncClipboard, !window.isClipboardBusy else { return }
        let now = Date()
        guard now.timeIntervalSince(window.lastAutoSyncCheck) >= 0.75 else { return }
        window.lastAutoSyncCheck = now
        let gen = PlatformBridge.clipboardChangeGeneration()
        guard gen != window.lastLocalClipboardGen else { return }
        window.lastLocalClipboardGen = gen
        guard let ppcHost = matchingPPCHost(for: window) else { return }
        pushClipboard(to: .ppcAppleTalk(host: ppcHost, auth: ppcService.currentAuth)) { status in
            window.clipboardStatusText = status
        }
    }

    // MARK: - Focused Window Clipboard Menu Bar Helpers

    /// Whether the focused window is the screen of another computer, which then gets the keys.
    var controlsOtherComputer: Bool {
        switch _focusedWindow {
        case .timbuktuRemoteScreen(let window): window.isControlMode
        case .anaRemoteScreen(let window): window.isControlMode && !window.isScreenLocked
        default: false
        }
    }

    /// Describes which Classic Mac clipboard sync actions apply to the currently focused window.
    func focusedClipboardCapability() -> FocusedClipboardCapability {
        switch _focusedWindow {
        case .timbuktuRemoteScreen(let win):
            return FocusedClipboardCapability(
                canPull: true,
                canPush: true,
                canType: win.isControlMode,
                targetLabel: win.computerName
            )
        case .anaRemoteScreen(let win):
            let hasPPC = matchingPPCHost(for: win) != nil
            return FocusedClipboardCapability(
                canPull: hasPPC,
                canPush: hasPPC,
                canType: win.isControlMode && !win.isScreenLocked,
                targetLabel: win.computerName
            )
        case .programLinking:
            let hasTarget = ppcService.activeTransportMode == .eppcTCP
                ? !ppcService.eppcHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                : ppcService.selectedHost != nil
            return FocusedClipboardCapability(
                canPull: hasTarget,
                canPush: hasTarget,
                canType: false,
                targetLabel: ppcService.selectedHost?.name ?? ppcService.eppcHost
            )
        default:
            return FocusedClipboardCapability(canPull: false, canPush: false, canType: false, targetLabel: "")
        }
    }

    /// Pulls clipboard from whichever Remote Control or Program Linking window is currently focused.
    func pullFocusedClipboard() {
        switch _focusedWindow {
        case .timbuktuRemoteScreen(let win):
            if let entry = timbuktuService.hosts.first(where: { $0.id == win.hostID }) {
                timbuktuService.pullClipboard(from: entry, window: win)
            }
        case .anaRemoteScreen(let win):
            pullClipboard(from: .anaKeystrokes(window: win))
        case .programLinking:
            ppcService.pullClipboard { self.shouldUseHelper(forInterface: $0) }
        default:
            break
        }
    }

    /// Pushes host clipboard to whichever Remote Control or Program Linking window is currently focused.
    func pushFocusedClipboard() {
        switch _focusedWindow {
        case .timbuktuRemoteScreen(let win):
            if let entry = timbuktuService.hosts.first(where: { $0.id == win.hostID }) {
                timbuktuService.pushClipboard(to: entry, window: win)
            }
        case .anaRemoteScreen(let win):
            pushClipboard(to: .anaKeystrokes(window: win))
        case .programLinking:
            ppcService.pushClipboard { self.shouldUseHelper(forInterface: $0) }
        default:
            break
        }
    }

    /// Types host text clipboard as Classic Mac ADB keystrokes into the focused Remote Control window.
    func typeFocusedClipboard() {
        switch _focusedWindow {
        case .timbuktuRemoteScreen(let win):
            timbuktuService.typeClipboard(to: win)
        case .anaRemoteScreen(let win):
            anaService.typeClipboard(to: win)
        default:
            break
        }
    }
}
