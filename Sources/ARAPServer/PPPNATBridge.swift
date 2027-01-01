// PPPNATBridge.swift
// ARAPServer
//
// Native macOS & Linux `PPPNetworkBridge` wiring PPP dial-in IPv4 packets
// directly into `MacIPGateway`'s shared `UserspaceNATEngine` (zero duplicated
// NAT code) alongside `PPPIPAddressPool` for per-session IPv4/DNS assignment.
//
// Excluded on WASI (`#if !os(WASI)`) so `PPPFraming`, `PPPWire`, `PPPIPAddressPool`,
// and `PPPSession` remain 100% WASI-safe.

#if !os(WASI)

public import Foundation
import AppleTalkCore
import Logging
public import MacIPGateway

private let pppNATLogger = Logger(label: "com.codebutler.aftertalk.ppp.nat")

/// Bridges one or more active `PPPSession` instances directly to a single shared
/// `MacIPGateway.UserspaceNATEngine`, handling IPv4 pool allocation, peer-to-peer
/// PPP subnet routing, and outbound NAT reply demultiplexing by destination IPv4.
public actor PPPNATBridge: PPPNetworkBridge {
    private var pool: PPPIPAddressPool
    private let maxTCPMSS: UInt16
    private let enableICMPProxy: Bool
    private let hostServices: NATHostServices

    private var natEngine: UserspaceNATEngine?
    /// One queue per client, so a stalled client does not delay replies to the others.
    private var outboundByIP: [IPv4Address: DialInPacketQueue<Data>] = [:]
    private var ipBySessionID: [String: IPv4Address] = [:]
    /// Joins the fragments of each caller's packets (RFC 791 §3.2). One per session, so that a caller who sends only
    /// halves of packets takes no room from the others.
    private var reassemblers: [String: IPv4Reassembler] = [:]
    /// The largest packet a caller takes in one piece (RFC 1661 §6.1).
    private let linkMTU: Int
    private var isStopped = false
    private let firewall = PacketFirewall()
    private var firewallLog = PacketFirewallLog.shared

    public init(
        subnet: IPv4Subnet = PPPIPAddressPool.defaultSubnet,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        primaryDNS: IPv4Address = .cloudflareDNS,
        secondaryDNS: IPv4Address? = IPv4Address(8, 8, 8, 8),
        mru: UInt16 = PPPConstants.defaultMRU,
        enableICMPProxy: Bool = true,
        hostServices: NATHostServices = .standard
    ) {
        self.hostServices = hostServices
        self.pool = PPPIPAddressPool(
            subnet: subnet,
            gatewayIP: gatewayIP,
            poolRange: poolRange,
            primaryDNS: primaryDNS,
            secondaryDNS: secondaryDNS
        )
        // PPP links default to 1500-byte MTU (1460-byte TCP MSS).
        let computedMSS = mru > 40 ? (mru - 40) : MacIPMTU.clampedTCPMSS
        self.maxTCPMSS = max(MacIPMTU.clampedTCPMSS, min(computedMSS, 1460))
        self.enableICMPProxy = enableICMPProxy
        self.linkMTU = max(MacIPMTU.defaultMTU, Int(mru))
    }

    /// Keeps what a test blocks out of the log that every other test shares.
    func setFirewallLog(_ log: PacketFirewallLog) { firewallLog = log }

    /// Lazily start the underlying `UserspaceNATEngine` when the first PPP session starts.
    public func start() async {
        guard !isStopped, natEngine == nil else { return }
        let engine = UserspaceNATEngine(
            gatewayIP: pool.gatewayIP,
            dnsServer: pool.primaryDNS,
            maxTCPMSS: maxTCPMSS,
            enableICMPProxy: enableICMPProxy,
            hostServices: hostServices,
            emitIPv4: { [weak self] packetData in
                await self?.deliverOutboundFromNAT(packetData)
            }
        )
        self.natEngine = engine
        await engine.start()
        pppNATLogger.info(
            "PPP NAT bridge started (subnet=\(pool.subnet), gw=\(pool.gatewayIP), dns=\(pool.primaryDNS), mss=\(maxTCPMSS))"
        )
    }

    /// Stop the shared `UserspaceNATEngine` and clear all active PPP IPv4 registrations.
    public func stop() async {
        isStopped = true
        outboundByIP.removeAll()
        reassemblers.removeAll()
        ipBySessionID.removeAll()
        if let engine = natEngine {
            natEngine = nil
            await engine.stop()
        }
    }

    // MARK: - PPPNetworkBridge

    public func allocateIPv4(
        sessionID: String,
        requestedIP: IPv4Address?,
        deliverOutboundIPv4: @escaping @Sendable (Data) async -> Void
    ) async -> PPPIPAssignment? {
        guard !isStopped else { return nil }
        if natEngine == nil {
            await start()
        }
        guard !isStopped else { return nil }
        guard let assigned = pool.allocate(forSessionID: sessionID, requestedIP: requestedIP) else {
            return nil
        }
        if let old = ipBySessionID[sessionID], old != assigned.clientIP { outboundByIP.removeValue(forKey: old) }
        ipBySessionID[sessionID] = assigned.clientIP
        reassemblers[sessionID] = IPv4Reassembler(maxPending: 8, maxReassembledSize: Int(UInt16.max))
        outboundByIP[assigned.clientIP] = DialInPacketQueue(capacity: 256, deliver: deliverOutboundIPv4)
        return assigned
    }

    public func releaseIPv4(sessionID: String) async {
        if let ip = ipBySessionID.removeValue(forKey: sessionID) {
            outboundByIP.removeValue(forKey: ip)
        }
        reassemblers[sessionID] = nil
        pool.release(sessionID: sessionID)
    }

    public func forwardInboundIPv4(_ packetData: Data, fromSessionID sessionID: String) async {
        guard !isStopped else { return }
        guard let packet = IPv4Packet.parse(packetData, validateChecksum: true) else {
            pppNATLogger.debug("PPP NAT dropped invalid IPv4 packet (\(packetData.count) B)")
            return
        }

        // Enforce source IP matching the session's assigned IPv4 address (anti-spoofing).
        if let expectedIP = ipBySessionID[sessionID], packet.source != expectedIP {
            pppNATLogger.debug("PPP NAT dropped spoofed src \(packet.source) (expected \(expectedIP))")
            return
        }

        pppNATLogger.debug("PPP NAT inbound IPv4 proto=\(packet.protocolNumber) \(packet.source) -> \(packet.destination) (\(packet.payload.count) B)")

        // The NAT answers for the internet, so only another caller's Mac sees this packet as it is. The check
        // for a flood is for that Mac alone: many connections through the NAT do no harm.
        let peerDeliver = outboundByIP[packet.destination]
        let rule = peerDeliver == nil
            ? PacketFirewall.violation(inIPv4: packetData) : firewall.violation(inIPv4: packetData)
        if let rule {
            firewallLog.record(
                rule, origin: "Dial-In", source: packet.source.description, destination: packet.destination.description
            )
            return
        }

        // Direct PPP-to-PPP forwarding if the destination belongs to another connected PPP peer.
        if let peerDeliver {
            peerDeliver.send(packetData)
            return
        }

        // The engine handles only whole packets.
        guard let engine = natEngine else { return }
        let whole = packet.isFragmented ? reassemblers[sessionID]?.process(packet) : packet
        guard let whole else { return }
        await engine.handleInboundPacket(whole)
    }

    // MARK: - Outbound NAT Reply Demultiplexing

    private func deliverOutboundFromNAT(_ packetData: Data) async {
        guard !isStopped, packetData.count >= 20,
              let dstIP = IPv4Address(bigEndianBytes: packetData, at: 16),
              let deliver = outboundByIP[dstIP] else {
            return
        }
        // Such as the answer to a large ping or datagram.
        if packetData.count > linkMTU, let packet = IPv4Packet.parse(packetData, validateChecksum: false) {
            for fragment in packet.fragment(mtu: linkMTU) { deliver.send(fragment) }
        } else {
            deliver.send(packetData)
        }
    }
}

#endif // !os(WASI)
