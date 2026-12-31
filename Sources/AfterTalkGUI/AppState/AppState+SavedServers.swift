// AppState+SavedServers.swift
// AfterTalkGUI
//
// Saved server Keychain helpers, matching, persistence, and one-click reconnect.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    // MARK: - Saved Server Helpers

    /// The name and passwords saved for `saved`.
    func savedLogin(of saved: SavedServer) -> SavedLogin {
        let hasPassword = saved.hasSavedPassword && !saved.isGuest
        return SavedLogin(
            isGuest: saved.isGuest,
            username: saved.username,
            password: hasPassword ? PasswordSlots.login.password(for: saved) ?? "" : nil,
            volumePassword: hasPassword ? GUIKeychain.loadVolumePassword(account: saved.key) ?? "" : ""
        )
    }

    func saveServer(
        selection: ServerSelection,
        serverName: String,
        volumeName: String,
        volumePassword: String,
        isGuest: Bool,
        username: String,
        password: String,
        savePassword: Bool,
        preferredReadOnly: Bool,
        preferredOpenInFinder: Bool
    ) {
        let transportType: String
        let host: String
        let port: UInt16
        let iface: String?

        switch selection.transport {
        case .tcp(let h, let p):
            transportType = "tcp"
            host = h
            port = p
            iface = nil
        case .etherTalk(let i, let addr):
            transportType = "ethertalk"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = 0
            // Without a known owner, the entry cannot be connected again.
            iface = PeerAppleTalkNode.isPeerInterface(i)
                ? p2pService.manager?.peerID(at: addr).map(PeerAppleTalkNode.savedInterface(ofPeer:)) ?? i : i
        case .ltoUDP(let group, let p, let addr):
            transportType = "ltoudp"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = p
            iface = group
        case .tashTalk(let device, let addr):
            transportType = "tashtalk"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = 0
            iface = device
        case .aurp(let peerHost, let peerPort, _, let addr):
            transportType = "aurp"
            host = "\(addr.network).\(addr.node).\(addr.socket)"
            port = peerPort
            iface = peerHost
        }

        let existingSaved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) })
        let shouldSaveSecrets = savePassword && !isGuest
        let saved = SavedServer(
            name: serverName,
            transportType: transportType,
            host: host,
            port: port,
            interface: iface,
            bonjourName: selection.bonjourName ?? existingSaved?.bonjourName,
            isGuest: isGuest,
            username: username,
            lastVolume: volumeName,
            hasSavedPassword: shouldSaveSecrets,
            preferredReadOnly: preferredReadOnly,
            preferredOpenInFinder: preferredOpenInFinder,
            lastConnected: Date()
        )
        savedServerStore.save(
            server: saved,
            password: shouldSaveSecrets ? password : nil,
            volumePassword: shouldSaveSecrets ? volumePassword : nil
        )
        chooserServers.reconcileSelection()
    }

    func matchesSavedServer(_ saved: SavedServer, selection: ServerSelection) -> Bool {
        switch selection.transport {
        case .tcp(let h, let p):
            guard saved.transportType == "tcp" else { return false }
            if saved.host == h && saved.port == p { return true }
            if let bn = selection.bonjourName, !bn.isEmpty,
               let sbn = saved.bonjourName, !sbn.isEmpty,
               sbn.caseInsensitiveCompare(bn) == .orderedSame {
                return true
            }
            return false
        case .etherTalk(let iface, let addr):
            let addrMatches = saved.transportType == "ethertalk"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
            if !addrMatches { return false }
            if PeerAppleTalkNode.isPeerInterface(iface) {
                // Another peer at the same address must not get this one's password.
                guard let savedInterface = saved.interface,
                      let peer = PeerAppleTalkNode.peerID(inSavedInterface: savedInterface) else { return false }
                return p2pService.manager?.peerID(at: addr) == peer
            }
            return saved.interface == nil || saved.interface == iface
        case .ltoUDP(let group, let p, let addr):
            let baseMatches = saved.transportType == "ltoudp"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
                && saved.port == p
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == group
        case .tashTalk(let device, let addr):
            let baseMatches = saved.transportType == "tashtalk"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == device
        case .aurp(let peerHost, let peerPort, _, let addr):
            let baseMatches = saved.transportType == "aurp"
                && saved.host == "\(addr.network).\(addr.node).\(addr.socket)"
                && saved.port == peerPort
            if !baseMatches { return false }
            return saved.interface == nil || saved.interface == peerHost
        }
    }

    /// Restore fields from a saved server and initiate connection
    func connectSavedServer(_ saved: SavedServer) {
        let selection: ServerSelection
        switch saved.transportType {
        case "tcp":
            selection = ServerSelection(
                name: saved.name,
                transport: .tcp(host: saved.host, port: saved.port),
                bonjourName: saved.bonjourName
            )
        case "ethertalk":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved AppleTalk address: \(saved.host)")
                return
            }
            let iface: String
            if let savedIface = saved.interface, let peer = PeerAppleTalkNode.peerID(inSavedInterface: savedIface) {
                // Never another interface: the address means nothing outside the links to peers. And never
                // another peer, who would get the saved password.
                guard p2pService.manager?.peerID(at: addr) == peer else {
                    showError(
                        title: "Peer Not Connected",
                        message: "\"\(saved.name)\" belongs to a peer that is not connected. Check Settings, Peers, and try again."
                    )
                    return
                }
                iface = PeerAppleTalkNode.interface
            } else if let savedIface = saved.interface, !savedIface.isEmpty, links.interfaces.contains(savedIface) {
                iface = savedIface
            } else if !links.defaultInterface.isEmpty && links.defaultInterface != "(none)" {
                iface = links.defaultInterface
            } else {
                showError(title: "No Network Interface", message: "No Ethernet interface is available for this AppleTalk server.")
                return
            }
            selection = ServerSelection(
                name: saved.name,
                transport: .etherTalk(interface: iface, address: addr)
            )
        case "ltoudp":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved LToUDP AppleTalk address: \(saved.host)")
                return
            }
            let group = (saved.interface?.isEmpty == false) ? saved.interface! : LToUDPConstants.defaultMulticastGroup
            let port = saved.port > 0 ? saved.port : LToUDPConstants.defaultPort
            selection = ServerSelection(
                name: saved.name,
                transport: .ltoUDP(group: group, port: port, address: addr)
            )
        case "tashtalk":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved TashTalk AppleTalk address: \(saved.host)")
                return
            }
            let device = (saved.interface?.isEmpty == false) ? saved.interface! : links.tashTalkDevice
            guard !device.isEmpty else {
                showError(title: "No Serial Device", message: "Configure a TashTalk USB serial device in Settings > AppleTalk.")
                return
            }
            selection = ServerSelection(
                name: saved.name,
                transport: .tashTalk(device: device, address: addr)
            )
        case "aurp":
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved AURP AppleTalk address: \(saved.host)")
                return
            }
            guard let peerHost = saved.interface, !peerHost.isEmpty else {
                showError(title: "Invalid AURP Peer", message: "Missing AURP peer host for \(saved.name).")
                return
            }
            let peerPort = saved.port > 0 ? saved.port : AURPConstants.defaultPort
            selection = ServerSelection(
                name: saved.name,
                transport: .aurp(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: AURPConstants.defaultPort,
                    address: addr
                )
            )
        default:
            return
        }

        login.begin(for: selection, with: savedLogin(of: saved))
    }
}
