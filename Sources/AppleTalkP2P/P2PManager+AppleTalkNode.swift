// P2PManager+AppleTalkNode.swift
// AppleTalkP2P
//
// This computer's own AppleTalk node on the links to peers, and the file server on it. It needs no local
// network interface and no LAN bridge: a peer sees this node's services at its key-derived address.
//
// - docs/P2P_PROTOCOL.md §7.2 (standalone peers), §7.3 (isolation)
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol

public import AppleTalkCore
import AFPServer
import Logging
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension P2PManager {
    /// The socket that the file server listens on for peers. Fixed, so that a saved server's address
    /// stays the same.
    public static let afpSocket: UInt8 = 250

    /// Starts the node, unless it runs, and offers the attached file server on it. From then on the node
    /// is the only reader of ``datagramService``, and services take sockets from it. ``stop()`` ends it.
    ///
    /// The browser build does not call this. There, `WASIVirtualEnvironment` reads ``datagramService``
    /// and passes the datagrams on to its own node.
    @discardableResult
    public func startAppleTalkNode() async throws -> AppleTalkSocketHost {
        let node = appleTalkNode ?? AppleTalkSocketHost(
            io: datagramService, interface: PeerAppleTalkNode.interface, options: .init(ownsTransport: false)
        )
        appleTalkNode = node
        await datagramService.setPrinterSocketCheck { [weak node] socket in
            node?.hasName(on: socket, withType: P2PPacketPolicyFilter.isClassicPrinterNBPEntityType) ?? false
        }
        try await node.start()
        // The file server may still be starting, and the node does not wait for it.
        Task { await updatePeerAFPListener() }
        return node
    }

    /// Ends the peers' file sessions and closes all sockets of the node.
    func stopAppleTalkNode() async {
        guard let node = appleTalkNode else { return }
        appleTalkNode = nil
        await updatePeerAFPListener()
        await node.stop()
    }

    /// Lets the attached file server listen on the node, and one that is no longer attached stop.
    func updatePeerAFPListener() async {
        let wanted = appleTalkNode != nil && offersAFPServer ? attachedAFPServer : nil
        if let listener = peerAFPListener, listener.server !== wanted {
            peerAFPListener = nil
            await listener.server.removeListener(listener.id)
        }
        // Returns false when the server could not start. Another one is attached then, or none.
        guard let wanted, await wanted.waitUntilListening() else { return }
        // A call that came meanwhile may have changed any of this.
        guard let node = appleTalkNode, offersAFPServer, attachedAFPServer === wanted,
              peerAFPListener?.server !== wanted, !isOfferingAFPServer else { return }
        isOfferingAFPServer = true
        do {
            peerAFPListener = (wanted, try await wanted.addListener(on: node.openSocket(Self.afpSocket)))
        } catch {
            p2pLogger.warning("The file server cannot listen for peers: \(error)")
        }
        isOfferingAFPServer = false
        if appleTalkNode !== node || attachedAFPServer !== wanted || !offersAFPServer {
            await updatePeerAFPListener()
        }
    }
}
