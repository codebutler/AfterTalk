// ChooserServers.swift
// AfterTalkGUI
//
// The Chooser's server list, merged from every way of finding servers, and the selected row.

import AFPProtocol
import AfterTalkClient
import AppleTalkCore
import Foundation
import Shared
import SwiftImGui

/// The Chooser's list of servers, merged from every way of finding them, and the selected row.
@MainActor
final class ChooserServers {
    private let discovery: ServerDiscovery
    private let saved: SavedServerStore

    @State private var index: Int32 = -1
    /// The selected row's `stableID`, which finds the row again when the list changes.
    private var selectedID: String?

    init(discovery: ServerDiscovery, saved: SavedServerStore) {
        self.discovery = discovery
        self.saved = saved
    }

    // MARK: - Selection

    /// Index into `rows`, or -1. Setting it to a row that cannot be selected clears the selection.
    var selectedIndex: Int32 {
        get { index }
        set {
            let rows = rows
            let isSelectable = rows.indices.contains(Int(newValue)) && rows[Int(newValue)].isSelectable
            index = isSelectable ? newValue : -1
            selectedID = isSelectable ? rows[Int(newValue)].stableID : nil
        }
    }

    var selectedRow: ChooserServerRow? {
        let rows = rows
        guard rows.indices.contains(Int(index)), rows[Int(index)].isSelectable else { return nil }
        return rows[Int(index)]
    }

    func clearSelection() {
        index = -1
        selectedID = nil
    }

    /// Follow the selected server to its new row, or clear the selection when it is gone.
    func reconcileSelection() {
        let row = selectedID.flatMap { id in rows.firstIndex { $0.stableID == id && $0.isSelectable } }
        if let row { index = Int32(row) } else { clearSelection() }
    }

    // MARK: - Rows

    /// Servers on the network, each listed once, then the saved servers that were not found there.
    var rows: [ChooserServerRow] {
        let bonjour = discovery.bonjourServers
        let slp = discovery.slpServers
        let discovered = discovery.nbpServers

        // Deduplicate SLP servers against live Bonjour servers, preferring Bonjour when both
        // advertise the same endpoint, ServerSignature, or server name.
        let survivingSLP = slp.filter { s in
            !bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let sSig = s.serverSignature, !sSig.isEmpty {
                    return bSig == sSig
                }
                if let bHost = b.resolvedHost, !bHost.isEmpty,
                   bHost.caseInsensitiveCompare(s.host) == .orderedSame,
                   b.port == s.port {
                    return true
                }
                if b.displayName.caseInsensitiveCompare(s.displayName) == .orderedSame {
                    return true
                }
                return false
            }
        }

        // Deduplicate NBP AFPServer rows against live Bonjour and SLP servers, preferring TCP/IP.
        // When both report a ServerSignature, compare signatures directly so two distinct servers
        // sharing a name stay separate (and receive transport suffixes); otherwise match by name.
        // A server that the user saved over AppleTalk keeps its row, which has its address of today.
        let savedOverAppleTalk = saved.servers.filter { $0.transportType != "tcp" }
        let survivingNBP = discovered.filter { disc in
            if savedOverAppleTalk.contains(where: { discoveredServer(disc, matchesSaved: $0) }) { return true }
            let matchedBonjour = bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return bSig == dSig
                }
                if b.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if b.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            if matchedBonjour { return false }

            let matchedSLP = survivingSLP.contains { s in
                if let sSig = s.serverSignature, !sSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return sSig == dSig
                }
                if s.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if s.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            return !matchedSLP
        }

        var liveRows: [ChooserServerRow] = []
        liveRows.reserveCapacity(bonjour.count + survivingSLP.count + survivingNBP.count)
        for srv in bonjour {
            liveRows.append(.bonjour(srv))
        }
        for srv in survivingSLP {
            liveRows.append(.slp(srv))
        }
        for srv in survivingNBP {
            liveRows.append(.discovered(srv))
        }
        liveRows.sort { a, b in
            let nameA = a.liveDisplayName ?? ""
            let nameB = b.liveDisplayName ?? ""
            let cmp = nameA.localizedCaseInsensitiveCompare(nameB)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            // Prefer Bonjour -> SLP -> AppleTalk when names match
            func rank(_ row: ChooserServerRow) -> Int {
                switch row {
                case .bonjour: return 0
                case .slp: return 1
                case .discovered: return 2
                default: return 3
                }
            }
            let rA = rank(a)
            let rB = rank(b)
            if rA != rB { return rA < rB }
            return a.stableID < b.stableID
        }

        let savedOnly = saved.servers.filter { saved in
            switch saved.transportType {
            case "ethertalk", "ltoudp", "tashtalk", "aurp":
                return !survivingNBP.contains { discoveredServer($0, matchesSaved: saved) }
            case "tcp":
                return !bonjour.contains { bonjourServer($0, matchesSaved: saved) }
                    && !survivingSLP.contains { slpServer($0, matchesSaved: saved) }
            default:
                return true
            }
        }

        var rows: [ChooserServerRow] = []
        rows.reserveCapacity(liveRows.count + savedOnly.count + 2)
        if !liveRows.isEmpty {
            rows.append(.sectionHeader("On Network"))
            rows.append(contentsOf: liveRows)
        }
        if !savedOnly.isEmpty {
            rows.append(.sectionHeader("Saved Servers"))
            for server in savedOnly {
                rows.append(.saved(server))
            }
        }
        return rows
    }

    /// The saved entry of `server`, if there is one.
    func savedServer(for server: DiscoveredServer) -> SavedServer? {
        saved.servers.first { discoveredServer(server, matchesSaved: $0) }
    }

    /// The address at which the server `saved` was found by its name (*Inside AppleTalk, 2nd Ed.*, Ch. 7), or
    /// `nil` when it was not found. At another address than the saved one, it must be the only server with this
    /// name, and in the saved zone: only the zone chosen in the Chooser is listed, and other zones can have a
    /// server with the same name.
    func address(of saved: SavedServer) -> AppleTalkAddress? {
        let found = discovery.nbp.afpServers.filter { canBe($0, saved) }
        let same = found.first { isAddress(of: $0, savedIn: saved) }
        let moved = found.count == 1 && SavedServer.knownZone(found[0].zone)?.lowercased() == saved.zone?.lowercased()
        guard let server = same ?? (moved ? found[0] : nil) else { return nil }
        return AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
    }

    /// Whether `server` is the one in `saved`, which then needs no row of its own. It may have another
    /// address than the saved one, since a Mac can get another node number after each start.
    private func discoveredServer(_ server: DiscoveredServer, matchesSaved saved: SavedServer) -> Bool {
        canBe(server, saved) && (
            isAddress(of: server, savedIn: saved)
                || address(of: saved)
                == AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
        )
    }

    /// Whether `server` has the name of `saved`, and was found on its network and in its zone.
    private func canBe(_ server: DiscoveredServer, _ saved: SavedServer) -> Bool {
        isName(of: server, savedIn: saved) && isInterface(of: server, savedIn: saved) && saved.canBe(inZone: server.zone)
    }

    private func isName(of server: DiscoveredServer, savedIn saved: SavedServer) -> Bool {
        server.displayName.caseInsensitiveCompare(saved.name) == .orderedSame
    }

    private func isAddress(of server: DiscoveredServer, savedIn saved: SavedServer) -> Bool {
        saved.transportType != "tcp" && saved.host == "\(server.network).\(server.node).\(server.socket)"
    }

    /// Whether the server was found on the link that `saved` connects over.
    private func isInterface(of server: DiscoveredServer, savedIn saved: SavedServer) -> Bool {
        let interface = server.interface.lowercased()
        switch saved.transportType {
        case "tcp":
            return false
        case "ltoudp":
            guard interface.hasPrefix(LToUDPConstants.interfacePrefix) else { return false }
            let link = LToUDPConstants.parseSpec(server.interface)
            return (saved.interface ?? LToUDPConstants.defaultMulticastGroup)
                == (link?.group ?? LToUDPConstants.defaultMulticastGroup)
                && saved.port == (link?.port ?? LToUDPConstants.defaultPort)
        case "tashtalk":
            guard TashTalkConstants.isTashTalkInterface(server.interface),
                  let device = TashTalkConstants.parseSpec(server.interface) else { return false }
            return saved.interface.flatMap(TashTalkConstants.parseSpec) == device
        case "aurp":
            guard interface.hasPrefix(AURPConstants.interfacePrefix),
                  let link = AURPConstants.parseSpec(server.interface) else { return false }
            return saved.interface?.caseInsensitiveCompare(link.peerHost) == .orderedSame
                && saved.port == link.peerPort
        default:
            break
        }
        guard !interface.contains("://") || PeerAppleTalkNode.isPeerInterface(server.interface) else { return false }
        return saved.interface == server.interface
            || !PeerAppleTalkNode.isPeerInterface(server.interface)
            && (saved.interface == nil || server.interface.isEmpty)
    }

    private func slpServer(_ slp: SLPAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if saved.host.caseInsensitiveCompare(slp.host) == .orderedSame && saved.port == slp.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.serviceName) == .orderedSame {
            return true
        }
        return false
    }

    private func bonjourServer(_ bonjour: BonjourAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if let bn = saved.bonjourName, !bn.isEmpty,
           bn.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        if let host = bonjour.resolvedHost, !host.isEmpty,
           saved.host.caseInsensitiveCompare(host) == .orderedSame,
           saved.port == bonjour.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        return false
    }
}
