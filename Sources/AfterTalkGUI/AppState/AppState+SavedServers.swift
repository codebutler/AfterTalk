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
        let (host, port) = switch selection.transport.network {
        case .tcp(let host, let port): (host, port)
        case .appleTalk: (selection.transport.addressLabel, UInt16(0))
        }

        let existingSaved = savedServerStore.servers.first(where: { matchesSavedServer($0, selection: selection) })
        let shouldSaveSecrets = savePassword && !isGuest
        let saved = SavedServer(
            name: serverName,
            transportType: selection.transport.network.typeName,
            host: host,
            port: port,
            interface: selection.transport.network.appleTalkInterface,
            bonjourName: selection.bonjourName ?? existingSaved?.bonjourName,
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
        guard let interface = selection.transport.network.appleTalkInterface, let address = selection.transport.address else {
            guard case .tcp(let host, let port) = selection.transport.network,
                  saved.transportType == NetworkTransport.tcpTypeName else { return false }
            if saved.host == host && saved.port == port { return true }
            guard let name = selection.bonjourName, !name.isEmpty, let savedName = saved.bonjourName else { return false }
            return savedName.caseInsensitiveCompare(name) == .orderedSame
        }
        // The interface of a peer says which peer. Another one at the same address must not get its password.
        guard saved.isOn(interface),
              saved.name.caseInsensitiveCompare(selection.name) == .orderedSame,
              saved.canBe(inZone: selection.zone) else { return false }
        return saved.host == address.description || chooserServers.address(of: saved) == address
    }

    /// Restore fields from a saved server and initiate connection
    func connectSavedServer(_ saved: SavedServer) {
        let transport: ServerSelection.Transport
        if saved.transportType == NetworkTransport.tcpTypeName {
            transport = .tcp(host: saved.host, port: saved.port)
        } else {
            guard let address = try? PlatinumForm.parseAppleTalkAddress(saved.host) else {
                showError(title: "Invalid Server Address", message: "Invalid saved AppleTalk address: \(saved.host)")
                return
            }
            do {
                var link = try links.link(typeName: saved.transportType, interface: saved.interface)
                if link is EtherTalkLink, !links.interfaces.contains(link.interface) {
                    // An Ethernet interface can be gone, and the server on another one now.
                    link = try links.link(typeName: saved.transportType, interface: nil)
                }
                transport = .appleTalk(link, address)
            } catch {
                showError(title: "No Network Interface", message: PlatinumForm.friendlyError(error))
                return
            }
        }

        // The Mac may have another number now.
        let current = chooserServers.address(of: saved).map(transport.to) ?? transport
        login.begin(
            for: ServerSelection(
                name: saved.name, transport: current, bonjourName: saved.bonjourName, zone: saved.zone
            ),
            with: savedLogin(of: saved)
        )
    }
}
