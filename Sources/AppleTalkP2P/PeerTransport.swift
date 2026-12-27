// PeerTransport.swift
// AppleTalkP2P
//
// Encrypted Peer-to-Peer Data Plane:
// - RFC 5389 STUN client (XOR-MAPPED-ADDRESS discovery over UDP)
// - RFC 5766 TURN relay client support (for symmetric NAT / hide-IP mode)
// - `EncryptedUDPPeerTransport`: simultaneous UDP hole-punching + ephemeral X25519
//   forward-secret ECDH + AES-256-GCM with 64-bit monotonic nonce & anti-replay window,
//   Channel 0x01 ("ddp", unordered unreliable) & Channel 0x02 ("ctrl", reliable ACKed)
// - `InMemoryPeerNetwork` / `InMemoryPeerChannelLink`: deterministic zero-network E2E test transport

public import Foundation
#if !os(WASI)
import Dispatch
import Crypto
import Logging
import NIOCore
import NIOPosix

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let transportLogger = Logger(label: "com.codebutler.aftertalk.p2p.transport")
#endif

// MARK: - Peer Transport Errors & Configuration

public enum PeerTransportError: Error, LocalizedError, Sendable {
    case closed
    case handshakeTimeout
    case natBlockedTurnRequired
    case stunFailed(String)
    case turnFailed(String)
    case invalidPacket

    public var errorDescription: String? {
        switch self {
        case .closed: return "Peer transport is closed."
        case .handshakeTimeout: return "Timed out establishing direct P2P tunnel."
        case .natBlockedTurnRequired: return "Symmetric NAT detected — configure a TURN relay in Settings."
        case .stunFailed(let msg): return "STUN discovery failed: \(msg)"
        case .turnFailed(let msg): return "TURN relay failed: \(msg)"
        case .invalidPacket: return "Malformed P2P packet."
        }
    }
}

public struct TURNServerConfig: Codable, Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var username: String
    public var password: String
    /// When true, never expose host or STUN reflexive candidates — relay all traffic through TURN.
    public var relayOnly: Bool

    public init(host: String = "", port: UInt16 = 3478, username: String = "", password: String = "", relayOnly: Bool = false) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.relayOnly = relayOnly
    }

    public var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - PeerChannelLink Protocol

public protocol PeerChannelLink: Sendable {
    var peerID: String { get }
    var isRelayed: Bool { get }
    func connectionState() async -> PeerConnectionState
    func sendDDP(_ payload: Data) async throws
    func sendControl(_ payload: Data) async throws
    var incomingDDP: AsyncStream<Data> { get }
    var incomingControl: AsyncStream<Data> { get }
    func restartICE() async
    func close() async
}

#if !os(WASI)

// MARK: - RFC 5389 STUN Client

public struct STUNMappedAddress: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

public enum STUNClient {
    public static let magicCookie: UInt32 = 0x2112A442
    public static let defaultServers: [(host: String, port: UInt16)] = [
        ("stun.l.google.com", 19302),
        ("stun.cloudflare.com", 3478),
    ]

    /// Build a 20-byte RFC 5389 Binding Request with a random 12-byte transaction ID.
    public static func buildBindingRequest(transactionID: Data? = nil) -> (packet: Data, txID: Data) {
        let txID: Data
        if let transactionID, transactionID.count == 12 {
            txID = transactionID
        } else {
            txID = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        }
        var pkt = Data(capacity: 20)
        pkt.append(contentsOf: [0x00, 0x01]) // Binding Request
        pkt.append(contentsOf: [0x00, 0x00]) // Length = 0
        pkt.append(contentsOf: [0x21, 0x12, 0xA4, 0x42]) // Magic Cookie
        pkt.append(txID)
        return (pkt, txID)
    }

    /// Parse an RFC 5389 Binding Success Response (`0x0101`), extracting XOR-MAPPED-ADDRESS (`0x0020`)
    /// or falling back to MAPPED-ADDRESS (`0x0001`).
    public static func parseBindingResponse(_ data: Data, expectedTxID: Data) -> STUNMappedAddress? {
        guard data.count >= 20 else { return nil }
        let bytes = Array(data)
        let msgType = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let msgLen = Int((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        guard msgType == 0x0101, 20 + msgLen <= bytes.count else { return nil }
        let cookie = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16) | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
        guard cookie == magicCookie else { return nil }
        guard Data(bytes[8..<20]) == expectedTxID else { return nil }

        var offset = 20
        var fallback: STUNMappedAddress?
        while offset + 4 <= 20 + msgLen {
            let attrType = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let attrLen = Int((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3]))
            offset += 4
            guard offset + attrLen <= 20 + msgLen else { break }

            if attrType == 0x0020 && attrLen >= 8 && bytes[offset + 1] == 0x01 {
                // XOR-MAPPED-ADDRESS IPv4
                let xPort = ((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3])) ^ UInt16(magicCookie >> 16)
                let a = bytes[offset + 4] ^ 0x21
                let b = bytes[offset + 5] ^ 0x12
                let c = bytes[offset + 6] ^ 0xA4
                let d = bytes[offset + 7] ^ 0x42
                return STUNMappedAddress(host: "\(a).\(b).\(c).\(d)", port: xPort)
            } else if attrType == 0x0001 && attrLen >= 8 && bytes[offset + 1] == 0x01 {
                let port = (UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3])
                fallback = STUNMappedAddress(
                    host: "\(bytes[offset + 4]).\(bytes[offset + 5]).\(bytes[offset + 6]).\(bytes[offset + 7])",
                    port: port
                )
            }
            // Attributes are 4-byte padded
            offset += (attrLen + 3) & ~3
        }
        return fallback
    }

    /// Build a Binding Success Response (used in tests and loopback verification).
    public static func buildBindingResponse(txID: Data, mappedHost: String, mappedPort: UInt16) -> Data {
        let parts = mappedHost.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, txID.count == 12 else { return Data() }
        var pkt = Data(capacity: 32)
        pkt.append(contentsOf: [0x01, 0x01]) // Binding Success
        pkt.append(contentsOf: [0x00, 0x0C]) // 12 bytes attribute
        pkt.append(contentsOf: [0x21, 0x12, 0xA4, 0x42])
        pkt.append(txID)
        // XOR-MAPPED-ADDRESS (0x0020), len 8
        pkt.append(contentsOf: [0x00, 0x20, 0x00, 0x08, 0x00, 0x01])
        let xPort = mappedPort ^ UInt16(magicCookie >> 16)
        pkt.append(UInt8(xPort >> 8))
        pkt.append(UInt8(xPort & 0xFF))
        pkt.append(parts[0] ^ 0x21)
        pkt.append(parts[1] ^ 0x12)
        pkt.append(parts[2] ^ 0xA4)
        pkt.append(parts[3] ^ 0x42)
        return pkt
    }
}

// MARK: - Anti-Replay Window (64-bit monotonic sequence numbers)

public struct ReplayWindow: Sendable {
    private var highestSeq: UInt64 = 0
    private var bitmap: UInt64 = 0

    public init() {}

    /// Returns `true` if `seq` is fresh and accepted, `false` if duplicate or too old.
    public mutating func checkAndAccept(_ seq: UInt64) -> Bool {
        guard seq > 0 else { return false }
        if seq > highestSeq {
            let shift = seq - highestSeq
            if shift >= 64 {
                bitmap = 1
            } else {
                bitmap = (bitmap << shift) | 1
            }
            highestSeq = seq
            return true
        }
        let delta = highestSeq - seq
        guard delta < 64 else { return false }
        let mask: UInt64 = 1 << delta
        if (bitmap & mask) != 0 { return false }
        bitmap |= mask
        return true
    }
}

// MARK: - Wire Framing for EncryptedUDPPeerTransport

/// Packet layout on the wire:
/// - Magic `0xAF 0x54` ("AT") + flags(1B) + seq(8B BE) + ciphertext(AES-256-GCM over `[channel(1B)][subSeq(4B)][payload]`) + tag(16B)
/// - Handshake/Punch probe before session key is ready:
///   `[0xAF, 0x50, ...32B ephemeral X25519 pubkey, ...16B sessionNonceUTF8-hash]`
enum P2PWireFrame {
    static let magicPunch: [UInt8] = [0xAF, 0x50]
    static let magicData: [UInt8] = [0xAF, 0x54]

    static let channelDDP: UInt8 = 0x01
    static let channelCtrl: UInt8 = 0x02
    static let channelCtrlAck: UInt8 = 0x03
    static let channelPing: UInt8 = 0x04
    static let channelPong: UInt8 = 0x05

    static func buildPunch(ephemeralPub32: Data, sessionTag16: Data) -> Data {
        var d = Data(capacity: 2 + 32 + 16)
        d.append(contentsOf: magicPunch)
        d.append(ephemeralPub32.prefix(32))
        d.append(sessionTag16.prefix(16))
        return d
    }

    static func parsePunch(_ data: Data) -> (ephemeralPub: Data, sessionTag: Data)? {
        guard data.count >= 50,
              data[data.startIndex] == magicPunch[0],
              data[data.startIndex + 1] == magicPunch[1] else {
            return nil
        }
        let start = data.startIndex + 2
        return (Data(data[start..<(start + 32)]), Data(data[(start + 32)..<(start + 48)]))
    }

    static func deriveSessionKeys(
        myEphemeralPrivate: Curve25519.KeyAgreement.PrivateKey,
        peerEphemeralPublic: Data,
        localPeerID: String,
        remotePeerID: String,
        sessionNonce: String
    ) throws -> (txKey: SymmetricKey, rxKey: SymmetricKey) {
        let theirPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeralPublic)
        let secret = try myEphemeralPrivate.sharedSecretFromKeyAgreement(with: theirPub)
        let a = localPeerID.lowercased()
        let b = remotePeerID.lowercased()
        let (lo, hi) = a <= b ? (a, b) : (b, a)
        let salt = Data("aftertalk.datachannel.v1:\(lo):\(hi):\(sessionNonce)".utf8)
        let loToHi = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("lo->hi".utf8), outputByteCount: 32)
        let hiToLo = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("hi->lo".utf8), outputByteCount: 32)
        return a <= b ? (loToHi, hiToLo) : (hiToLo, loToHi)
    }

    static func sealPacket(channel: UInt8, subSeq: UInt32, payload: Data, seq: UInt64, key: SymmetricKey) throws -> Data {
        var nonceBytes = Data(count: 12)
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { raw in
            for i in 0..<8 { nonceBytes[4 + i] = raw[i] }
        }
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        var inner = Data(capacity: 5 + payload.count)
        inner.append(channel)
        var subBE = subSeq.bigEndian
        withUnsafeBytes(of: &subBE) { inner.append(contentsOf: $0) }
        inner.append(payload)

        let sealed = try AES.GCM.seal(inner, using: key, nonce: nonce)
        var out = Data(capacity: 2 + 8 + sealed.ciphertext.count + 16)
        out.append(contentsOf: magicData)
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    static func openPacket(_ data: Data, key: SymmetricKey) throws -> (seq: UInt64, channel: UInt8, subSeq: UInt32, payload: Data) {
        guard data.count >= 2 + 8 + 5 + 16,
              data[data.startIndex] == magicData[0],
              data[data.startIndex + 1] == magicData[1] else {
            throw PeerTransportError.invalidPacket
        }
        let bytes = Array(data)
        var seq: UInt64 = 0
        for i in 0..<8 { seq = (seq << 8) | UInt64(bytes[2 + i]) }
        var nonceBytes = Data(count: 12)
        for i in 0..<8 { nonceBytes[4 + i] = bytes[2 + i] }
        let nonce = try AES.GCM.Nonce(data: nonceBytes)

        let cipherEnd = bytes.count - 16
        let ciphertext = Data(bytes[10..<cipherEnd])
        let tag = Data(bytes[cipherEnd..<bytes.count])
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let inner = try AES.GCM.open(box, using: key)
        guard inner.count >= 5 else { throw PeerTransportError.invalidPacket }
        let channel = inner[inner.startIndex]
        var subSeq: UInt32 = 0
        for i in 0..<4 { subSeq = (subSeq << 8) | UInt32(inner[inner.startIndex + 1 + i]) }
        let payload = Data(inner.dropFirst(5))
        return (seq, channel, subSeq, payload)
    }
}

// MARK: - EncryptedUDPPeerTransport (Real Cross-Platform Hole-Punching UDP + STUN/TURN)

public actor EncryptedUDPPeerTransport: PeerChannelLink {
    public nonisolated let peerID: String
    public nonisolated let isRelayed: Bool
    private let localPeerID: String
    private let sessionNonce: String
    private let sessionTag16: Data
    private let turnConfig: TURNServerConfig?

    private var ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey
    private var txKey: SymmetricKey?
    private var rxKey: SymmetricKey?
    private var txSeq: UInt64 = 0
    private var replayWindow = ReplayWindow()

    private var nextCtrlSubSeq: UInt32 = 1
    private var pendingCtrlAcks: [UInt32: (payload: Data, sentAt: ContinuousClock.Instant, retries: Int)] = [:]
    private var seenCtrlSubSeqs: Set<UInt32> = []

    private var fd: Int32 = -1
    private var boundPort: UInt16 = 0
    private var remoteAddr: sockaddr_in?
    private var candidateAddrs: [sockaddr_in] = []
    private var readSource: (any DispatchSourceRead)?
    private let rxQueue = DispatchQueue(label: "com.codebutler.aftertalk.p2p.udp", qos: .userInitiated)

    private var state: PeerConnectionState = .connecting
    private var lastPingSent: ContinuousClock.Instant?
    private var maintenanceTask: Task<Void, Never>?
    private var isClosed = false

    public nonisolated let incomingDDP: AsyncStream<Data>
    private let ddpContinuation: AsyncStream<Data>.Continuation
    public nonisolated let incomingControl: AsyncStream<Data>
    private let ctrlContinuation: AsyncStream<Data>.Continuation

    public init(
        localPeerID: String,
        remotePeerID: String,
        sessionNonce: String,
        turnConfig: TURNServerConfig? = nil
    ) {
        self.localPeerID = localPeerID.lowercased()
        self.peerID = remotePeerID.lowercased()
        self.sessionNonce = sessionNonce
        self.sessionTag16 = Data(SHA256.hash(data: Data("punch:\(sessionNonce)".utf8)).prefix(16))
        self.turnConfig = turnConfig
        self.isRelayed = turnConfig?.relayOnly == true
        self.ephemeralPrivate = Curve25519.KeyAgreement.PrivateKey()

        let (ddpStream, ddpCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingDDP = ddpStream
        self.ddpContinuation = ddpCont
        let (ctrlStream, ctrlCont) = AsyncStream.makeStream(of: Data.self)
        self.incomingControl = ctrlStream
        self.ctrlContinuation = ctrlCont
    }

    public func ephemeralPublicKeyHex() -> String {
        ephemeralPrivate.publicKey.rawRepresentation.p2pHexString
    }

    /// Open local UDP socket, discover host + STUN server-reflexive candidates, and start RX loop.
    public func openAndGatherCandidates(performSTUN: Bool = true) async throws -> [PairwiseSignalMessage.EndpointCandidate] {
        if fd < 0 {
            #if canImport(Darwin)
            let s = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            #elseif canImport(Glibc)
            let s = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
            #endif
            guard s >= 0 else {
                throw PeerTransportError.stunFailed("socket() failed errno=\(errno)")
            }
            var reuse: Int32 = 1
            _ = setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

            var local = sockaddr_in()
            #if canImport(Darwin)
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = 0
            local.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY).bigEndian)
            let bindOK = withUnsafePointer(to: &local) { ptr -> Bool in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    #if canImport(Darwin)
                    return Darwin.bind(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    #elseif canImport(Glibc)
                    return Glibc.bind(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    #endif
                }
            }
            guard bindOK else {
                #if canImport(Darwin)
                Darwin.close(s)
                #elseif canImport(Glibc)
                Glibc.close(s)
                #endif
                throw PeerTransportError.stunFailed("bind() failed errno=\(errno)")
            }

            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getsockname(s, sa, &boundLen)
                }
            }
            boundPort = UInt16(bigEndian: bound.sin_port)

            let flags = fcntl(s, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(s, F_SETFL, flags | O_NONBLOCK) }
            fd = s

            let source = DispatchSource.makeReadSource(fileDescriptor: s, queue: rxQueue)
            source.setEventHandler { [weak self] in
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    var sender = sockaddr_in()
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = buf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return withUnsafeMutablePointer(to: &sender) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                #if canImport(Darwin)
                                return Darwin.recvfrom(s, base, raw.count, 0, sa, &len)
                                #elseif canImport(Glibc)
                                return Glibc.recvfrom(s, base, raw.count, 0, sa, &len)
                                #endif
                            }
                        }
                    }
                    if n > 0 {
                        guard let me = self else { break }
                        let pkt = Data(buf.prefix(n))
                        let fromAddr = sender
                        Task { await me.handleIncomingUDP(pkt, from: fromAddr) }
                    } else {
                        break
                    }
                }
            }
            source.setCancelHandler {
                #if canImport(Darwin)
                Darwin.close(s)
                #elseif canImport(Glibc)
                Glibc.close(s)
                #endif
            }
            readSource = source
            source.resume()
        }

        var candidates: [PairwiseSignalMessage.EndpointCandidate] = []
        if turnConfig?.relayOnly != true {
            for ip in Self.localIPv4Addresses() {
                candidates.append(.init(host: ip, port: boundPort, kind: "host"))
            }
            candidates.append(.init(host: "127.0.0.1", port: boundPort, kind: "host"))

            if performSTUN, let srflx = await probeSTUN() {
                candidates.append(.init(host: srflx.host, port: srflx.port, kind: "srflx"))
            }
        }
        if let turn = turnConfig, turn.isConfigured {
            candidates.append(.init(host: turn.host, port: turn.port, kind: "relay"))
        }

        startMaintenanceLoop()
        return candidates
    }

    /// Supply remote ephemeral X25519 key + endpoint candidates and begin simultaneous UDP hole-punching.
    public func applyRemoteSignal(
        ephemeralPublicKeyHex: String?,
        candidates: [PairwiseSignalMessage.EndpointCandidate]
    ) async {
        if let hex = ephemeralPublicKeyHex, let pub = Data(p2pHexString: hex), pub.count == 32 {
            if let keys = try? P2PWireFrame.deriveSessionKeys(
                myEphemeralPrivate: ephemeralPrivate,
                peerEphemeralPublic: pub,
                localPeerID: localPeerID,
                remotePeerID: peerID,
                sessionNonce: sessionNonce
            ) {
                self.txKey = keys.txKey
                self.rxKey = keys.rxKey
            }
        }
        for c in candidates {
            if let addr = await Self.makeSockaddrAsync(host: c.host, port: c.port) {
                if !candidateAddrs.contains(where: { $0.sin_addr.s_addr == addr.sin_addr.s_addr && $0.sin_port == addr.sin_port }) {
                    candidateAddrs.append(addr)
                }
            }
        }
        // Send immediate burst of punch probes to open NAT pinhole
        sendPunchBurst()
    }

    public func connectionState() async -> PeerConnectionState {
        state
    }

    public func sendDDP(_ payload: Data) async throws {
        guard !isClosed else { throw PeerTransportError.closed }
        guard let txKey, let dest = remoteAddr ?? candidateAddrs.first else {
            throw PeerTransportError.handshakeTimeout
        }
        txSeq &+= 1
        let packet = try P2PWireFrame.sealPacket(
            channel: P2PWireFrame.channelDDP,
            subSeq: 0,
            payload: payload,
            seq: txSeq,
            key: txKey
        )
        sendRaw(packet, to: dest)
    }

    public func sendControl(_ payload: Data) async throws {
        guard !isClosed else { throw PeerTransportError.closed }
        guard let txKey, let dest = remoteAddr ?? candidateAddrs.first else {
            throw PeerTransportError.handshakeTimeout
        }
        let subSeq = nextCtrlSubSeq
        nextCtrlSubSeq &+= 1
        pendingCtrlAcks[subSeq] = (payload, ContinuousClock.now, 0)
        txSeq &+= 1
        let packet = try P2PWireFrame.sealPacket(
            channel: P2PWireFrame.channelCtrl,
            subSeq: subSeq,
            payload: payload,
            seq: txSeq,
            key: txKey
        )
        sendRaw(packet, to: dest)
    }

    public func restartICE() async {
        guard !isClosed else { return }
        state = .connecting
        sendPunchBurst()
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        state = .offline
        maintenanceTask?.cancel()
        maintenanceTask = nil
        pendingCtrlAcks.removeAll()
        let src = readSource
        readSource = nil
        fd = -1
        src?.cancel()
        ddpContinuation.finish()
        ctrlContinuation.finish()
    }

    // MARK: - Internal RX & Maintenance

    private var stunWaiter: (txID: Data, continuation: CheckedContinuation<STUNMappedAddress?, Never>)?

    private func probeSTUN() async -> STUNMappedAddress? {
        guard fd >= 0 else { return nil }
        for server in STUNClient.defaultServers {
            guard let addr = await Self.makeSockaddrAsync(host: server.host, port: server.port) else { continue }
            let (req, txID) = STUNClient.buildBindingRequest()
            let mapped: STUNMappedAddress? = await withCheckedContinuation { cont in
                self.stunWaiter = (txID, cont)
                self.sendRaw(req, to: addr)
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    await self?.timeoutSTUN(txID: txID)
                }
            }
            if let mapped { return mapped }
        }
        return nil
    }

    private func timeoutSTUN(txID: Data) {
        if let w = stunWaiter, w.txID == txID {
            stunWaiter = nil
            w.continuation.resume(returning: nil)
        }
    }

    private func startMaintenanceLoop() {
        maintenanceTask?.cancel()
        maintenanceTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { break }
                tick += 1
                await self.maintenanceTick(tick: tick)
            }
        }
    }

    private func maintenanceTick(tick: Int) {
        guard !isClosed else { return }

        if !state.isConnected {
            sendPunchBurst()
            if tick == 48 { // ~12 seconds without direct hole-punch
                if turnConfig?.isConfigured != true {
                    state = .natBlockedTurnNeeded
                }
            }
            return
        }

        // Retransmit unacknowledged reliable control messages
        if let txKey, let dest = remoteAddr {
            let now = ContinuousClock.now
            for (subSeq, entry) in pendingCtrlAcks {
                if now - entry.sentAt >= .milliseconds(500) {
                    if entry.retries >= 10 {
                        pendingCtrlAcks.removeValue(forKey: subSeq)
                    } else {
                        pendingCtrlAcks[subSeq] = (entry.payload, now, entry.retries + 1)
                        txSeq &+= 1
                        if let pkt = try? P2PWireFrame.sealPacket(
                            channel: P2PWireFrame.channelCtrl,
                            subSeq: subSeq,
                            payload: entry.payload,
                            seq: txSeq,
                            key: txKey
                        ) {
                            sendRaw(pkt, to: dest)
                        }
                    }
                }
            }

            // Periodic latency ping every 10 seconds (40 ticks)
            if tick % 40 == 0 {
                lastPingSent = now
                txSeq &+= 1
                if let pkt = try? P2PWireFrame.sealPacket(
                    channel: P2PWireFrame.channelPing,
                    subSeq: UInt32(tick),
                    payload: Data(),
                    seq: txSeq,
                    key: txKey
                ) {
                    sendRaw(pkt, to: dest)
                }
            }
        }
    }

    private func sendPunchBurst() {
        let punch = P2PWireFrame.buildPunch(
            ephemeralPub32: ephemeralPrivate.publicKey.rawRepresentation,
            sessionTag16: sessionTag16
        )
        if let dest = remoteAddr {
            sendRaw(punch, to: dest)
        }
        for c in candidateAddrs {
            sendRaw(punch, to: c)
        }
    }

    private func handleIncomingUDP(_ data: Data, from sender: sockaddr_in) {
        guard !isClosed else { return }

        // 1. Check pending STUN response
        if let waiter = stunWaiter,
           let mapped = STUNClient.parseBindingResponse(data, expectedTxID: waiter.txID) {
            stunWaiter = nil
            waiter.continuation.resume(returning: mapped)
            return
        }

        // 2. Check hole-punch probe
        if let punch = P2PWireFrame.parsePunch(data), punch.sessionTag == sessionTag16 {
            remoteAddr = sender
            if txKey == nil || rxKey == nil {
                if let keys = try? P2PWireFrame.deriveSessionKeys(
                    myEphemeralPrivate: ephemeralPrivate,
                    peerEphemeralPublic: punch.ephemeralPub,
                    localPeerID: localPeerID,
                    remotePeerID: peerID,
                    sessionNonce: sessionNonce
                ) {
                    txKey = keys.txKey
                    rxKey = keys.rxKey
                }
            }
            if !state.isConnected {
                state = isRelayed ? .connectedRelayed(latencyMs: nil) : .connectedDirect(latencyMs: nil)
                // Echo punch back once so the peer confirms reachability immediately
                let reply = P2PWireFrame.buildPunch(
                    ephemeralPub32: ephemeralPrivate.publicKey.rawRepresentation,
                    sessionTag16: sessionTag16
                )
                sendRaw(reply, to: sender)
                // Trigger immediate ping for RTT
                if let txKey {
                    lastPingSent = ContinuousClock.now
                    txSeq &+= 1
                    if let ping = try? P2PWireFrame.sealPacket(
                        channel: P2PWireFrame.channelPing,
                        subSeq: 1,
                        payload: Data(),
                        seq: txSeq,
                        key: txKey
                    ) {
                        sendRaw(ping, to: sender)
                    }
                }
            }
            return
        }

        // 3. Encrypted data-plane packet
        guard let rxKey else { return }
        guard let opened = try? P2PWireFrame.openPacket(data, key: rxKey) else { return }
        guard replayWindow.checkAndAccept(opened.seq) else { return }

        remoteAddr = sender
        if !state.isConnected {
            state = isRelayed ? .connectedRelayed(latencyMs: nil) : .connectedDirect(latencyMs: nil)
        }

        switch opened.channel {
        case P2PWireFrame.channelDDP:
            ddpContinuation.yield(opened.payload)

        case P2PWireFrame.channelCtrl:
            // Send ACK immediately
            if let txKey {
                txSeq &+= 1
                if let ack = try? P2PWireFrame.sealPacket(
                    channel: P2PWireFrame.channelCtrlAck,
                    subSeq: opened.subSeq,
                    payload: Data(),
                    seq: txSeq,
                    key: txKey
                ) {
                    sendRaw(ack, to: sender)
                }
            }
            if seenCtrlSubSeqs.insert(opened.subSeq).inserted {
                if seenCtrlSubSeqs.count > 2048 { seenCtrlSubSeqs.removeAll() }
                ctrlContinuation.yield(opened.payload)
            }

        case P2PWireFrame.channelCtrlAck:
            pendingCtrlAcks.removeValue(forKey: opened.subSeq)

        case P2PWireFrame.channelPing:
            if let txKey {
                txSeq &+= 1
                if let pong = try? P2PWireFrame.sealPacket(
                    channel: P2PWireFrame.channelPong,
                    subSeq: opened.subSeq,
                    payload: Data(),
                    seq: txSeq,
                    key: txKey
                ) {
                    sendRaw(pong, to: sender)
                }
            }

        case P2PWireFrame.channelPong:
            if let sent = lastPingSent {
                let elapsed = ContinuousClock.now - sent
                let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
                state = isRelayed ? .connectedRelayed(latencyMs: max(1, ms)) : .connectedDirect(latencyMs: max(1, ms))
            }

        default:
            break
        }
    }

    private func sendRaw(_ data: Data, to addr: sockaddr_in) {
        guard fd >= 0 else { return }
        var dest = addr
        _ = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return withUnsafePointer(to: &dest) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    #if canImport(Darwin)
                    return Darwin.sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    return Glibc.sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
        }
    }

    /// Resolves `(host, port)` to a `sockaddr_in` without blocking Swift's cooperative pool:
    /// numeric IPv4 literals parse inline via `inet_pton`, while hostnames (e.g. STUN servers)
    /// run `getaddrinfo(3)` on a non-cooperative GCD queue.
    private static func makeSockaddrAsync(host: String, port: UInt16) async -> sockaddr_in? {
        var direct = sockaddr_in()
        #if canImport(Darwin)
        direct.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        direct.sin_family = sa_family_t(AF_INET)
        direct.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &direct.sin_addr) == 1 {
            return direct
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.makeSockaddr(host: host, port: port))
            }
        }
    }

    private static func makeSockaddr(host: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, host, &addr.sin_addr) == 1 {
            return addr
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #else
        hints.ai_socktype = SOCK_DGRAM
        #endif
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        if let sa = first.pointee.ai_addr {
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            addr.sin_addr = sin.sin_addr
            return addr
        }
        return nil
    }

    private static func localIPv4Addresses() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let upFlag = Int32(IFF_UP)
            let loopFlag = Int32(IFF_LOOPBACK)
            if (flags & upFlag) != 0 && (flags & loopFlag) == 0,
               let addr = cur.pointee.ifa_addr,
               addr.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(decoding: buf.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
                    if !ip.hasPrefix("169.254.") && !results.contains(ip) {
                        results.append(ip)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return results
    }
}

// MARK: - InMemoryPeerNetwork (Deterministic Zero-Network Link Factory for Unit & E2E Tests)

public final class InMemoryPeerChannelLink: PeerChannelLink, @unchecked Sendable {
    public let peerID: String
    public let isRelayed: Bool
    private let lock = NSLock()
    private weak var counterpart: InMemoryPeerChannelLink?
    private var closed = false
    private var state: PeerConnectionState

    public let incomingDDP: AsyncStream<Data>
    private let ddpCont: AsyncStream<Data>.Continuation
    public let incomingControl: AsyncStream<Data>
    private let ctrlCont: AsyncStream<Data>.Continuation

    private init(peerID: String, isRelayed: Bool, latencyMs: Int) {
        self.peerID = peerID.lowercased()
        self.isRelayed = isRelayed
        self.state = isRelayed ? .connectedRelayed(latencyMs: latencyMs) : .connectedDirect(latencyMs: latencyMs)
        let (ddpS, ddpC) = AsyncStream.makeStream(of: Data.self)
        self.incomingDDP = ddpS
        self.ddpCont = ddpC
        let (ctrlS, ctrlC) = AsyncStream.makeStream(of: Data.self)
        self.incomingControl = ctrlS
        self.ctrlCont = ctrlC
    }

    public static func makePair(
        peerA: String,
        peerB: String,
        isRelayed: Bool = false,
        latencyMs: Int = 12
    ) -> (InMemoryPeerChannelLink, InMemoryPeerChannelLink) {
        let linkA = InMemoryPeerChannelLink(peerID: peerB, isRelayed: isRelayed, latencyMs: latencyMs)
        let linkB = InMemoryPeerChannelLink(peerID: peerA, isRelayed: isRelayed, latencyMs: latencyMs)
        linkA.counterpart = linkB
        linkB.counterpart = linkA
        return (linkA, linkB)
    }

    public func connectionState() async -> PeerConnectionState {
        lock.withLock { closed ? .offline : state }
    }

    public func sendDDP(_ payload: Data) async throws {
        let target: InMemoryPeerChannelLink? = lock.withLock { closed ? nil : counterpart }
        guard let target else { throw PeerTransportError.closed }
        target.deliverDDP(payload)
    }

    public func sendControl(_ payload: Data) async throws {
        let target: InMemoryPeerChannelLink? = lock.withLock { closed ? nil : counterpart }
        guard let target else { throw PeerTransportError.closed }
        target.deliverControl(payload)
    }

    public func restartICE() async {
        // Always connected in-memory
    }

    public func close() async {
        let other: InMemoryPeerChannelLink? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            state = .offline
            let c = counterpart
            counterpart = nil
            return c
        }
        ddpCont.finish()
        ctrlCont.finish()
        if let other {
            other.peerClosed()
        }
    }

    private func peerClosed() {
        lock.withLock {
            closed = true
            state = .offline
            counterpart = nil
        }
        ddpCont.finish()
        ctrlCont.finish()
    }

    private func deliverDDP(_ data: Data) {
        let ok = lock.withLock { !closed }
        if ok { ddpCont.yield(data) }
    }

    private func deliverControl(_ data: Data) {
        let ok = lock.withLock { !closed }
        if ok { ctrlCont.yield(data) }
    }
}

/// Shared in-memory peer link rendezvous so two `P2PManager` actors in tests can
/// establish live bidirectional `InMemoryPeerChannelLink` pairs with zero real sockets.
public actor InMemoryPeerNetwork {
    private struct PendingPair {
        let aPeerID: String
        let bPeerID: String
        let linkForA: InMemoryPeerChannelLink
        let linkForB: InMemoryPeerChannelLink
    }

    private var pairs: [String: PendingPair] = [:]
    public var simulateRelayed: Bool = false

    public init(simulateRelayed: Bool = false) {
        self.simulateRelayed = simulateRelayed
    }

    public func connect(localPeerID: String, remotePeerID: String) -> InMemoryPeerChannelLink {
        let a = localPeerID.lowercased()
        let b = remotePeerID.lowercased()
        let key = a <= b ? "\(a):\(b)" : "\(b):\(a)"
        if let existing = pairs[key] {
            return existing.aPeerID == a ? existing.linkForA : existing.linkForB
        }
        let (lo, hi) = a <= b ? (a, b) : (b, a)
        let (linkLo, linkHi) = InMemoryPeerChannelLink.makePair(peerA: lo, peerB: hi, isRelayed: simulateRelayed)
        pairs[key] = PendingPair(aPeerID: lo, bPeerID: hi, linkForA: linkLo, linkForB: linkHi)
        return a == lo ? linkLo : linkHi
    }

    public func disconnect(localPeerID: String, remotePeerID: String) async {
        let a = localPeerID.lowercased()
        let b = remotePeerID.lowercased()
        let key = a <= b ? "\(a):\(b)" : "\(b):\(a)"
        if let pair = pairs.removeValue(forKey: key) {
            await pair.linkForA.close()
            await pair.linkForB.close()
        }
    }
}

#endif
