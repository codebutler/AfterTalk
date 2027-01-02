// AppState+SavedServers.swift
// AfterTalkGUI
//
// Saved server Keychain helpers, matching, persistence, and one-click reconnect.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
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
        var aurpLocalPort: UInt16?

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
            iface = i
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
        case .aurp(let peerHost, let peerPort, let localPort, let addr):
            transportType = "aurp"
            aurpLocalPort = localPort == AURPConstants.defaultPort ? nil : localPort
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
            aurpLocalPort: aurpLocalPort,
            // The saved entry keeps its zone, and with it its key.
            zone: existingSaved.map(\.zone) ?? selection.zone,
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

    /// Whether `saved` is the server in `selection`. An AppleTalk server must have the saved name as well:
    /// node numbers are given out again, and another Mac must not get its password. At another address it is
    /// the same server when it is the only one that was found with that name in the saved zone.
    func matchesSavedServer(_ saved: SavedServer, selection: ServerSelection) -> Bool {
        let isSameLink: Bool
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
        case .etherTalk(let iface, _):
            // The interface of a peer says which peer. Another one at the same address must not get its password.
            isSameLink = saved.transportType == "ethertalk"
                && (saved.interface == iface || saved.interface == nil && !PeerAppleTalkNode.isPeerInterface(iface))
        case .ltoUDP(let group, let p, _):
            isSameLink = saved.transportType == "ltoudp" && saved.port == p
                && (saved.interface == nil || saved.interface == group)
        case .tashTalk(let device, _):
            isSameLink = saved.transportType == "tashtalk" && (saved.interface == nil || saved.interface == device)
        case .aurp(let peerHost, let peerPort, _, _):
            isSameLink = saved.transportType == "aurp" && saved.port == peerPort
                && (saved.interface == nil || saved.interface == peerHost)
        }
        guard isSameLink, let address = selection.transport.address,
              saved.name.caseInsensitiveCompare(selection.name) == .orderedSame,
              saved.canBe(inZone: selection.zone) else { return false }
        return saved.host == "\(address.network).\(address.node).\(address.socket)"
            || chooserServers.address(of: saved) == address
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
            if let savedIface = saved.interface, PeerAppleTalkNode.isPeerInterface(savedIface) {
                // Never another interface: the address means nothing outside the links to peers.
                iface = savedIface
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
                showError(title: "No Serial Device", message: "Configure a TashTalk USB serial device in Settings > Network.")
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
                showError(title: "Invalid Remote Router", message: "The address of the remote router is missing for \(saved.name).")
                return
            }
            let peerPort = saved.port > 0 ? saved.port : AURPConstants.defaultPort
            selection = ServerSelection(
                name: saved.name,
                transport: .aurp(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: saved.aurpLocalPort ?? AURPConstants.defaultPort,
                    address: addr
                )
            )
        default:
            return
        }

        // The Mac may have another number now.
        let transport = chooserServers.address(of: saved).map(selection.transport.to) ?? selection.transport
        login.begin(
            for: ServerSelection(
                name: selection.name, transport: transport, bonjourName: selection.bonjourName, zone: saved.zone
            ),
            with: savedLogin(of: saved)
        )
    }
}
